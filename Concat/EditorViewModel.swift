// EditorViewModel.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The editor's state and behaviour. All edits go through the engine
// bridge as JSON calls (see EngineBridge); everything media-shaped —
// probing, thumbnails, the preview composition, export — is the shell's
// own work, done with AVFoundation, exactly as the Android shell keeps
// its filmstrips and preview outside the engine's edit model.

import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class EditorViewModel: ObservableObject {
    @Published private(set) var project: Project
    @Published var selectedClipID: UUID?
    @Published var thumbnails: [UUID: UIImage] = [:]
    @Published private(set) var isPlaying = false
    @Published private(set) var playhead: Double = 0
    @Published private(set) var isImporting = false
    /// How many imports are in flight right now. A single Bool lies
    /// when several picks land at once — the first to finish would
    /// switch the spinner off while the rest are still loading — so
    /// every import path counts: begin once, end once.
    @Published private(set) var activeImportCount = 0
    @Published private(set) var isExporting = false
    @Published private(set) var exportProgress: Double = 0
    @Published var exportedURL: URL?
    @Published var errorMessage: String?

    let player = AVPlayer()
    private let engine: EngineBridge
    var engineIsNative: Bool { engine.isNativeEngine }

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var rebuildTask: Task<Void, Never>?

    init(engine: EngineBridge = EngineFactory.make()) {
        self.engine = engine
        self.project = Project()
        applyEngineReply(engine.call(#"{"cmd":"state"}"#))
        selectedClipID = project.clips.first?.id
        setUpPlayerObservers()
        for clip in project.clips { loadThumbnail(for: clip) }
        schedulePreviewRebuild()
    }

    // MARK: - Derived timeline facts

    var totalDuration: Double { project.clips.reduce(0) { $0 + $1.duration } }

    var selectedClip: EditClip? { project.clips.first { $0.id == selectedClipID } }

    func startOffset(of clip: EditClip) -> Double {
        var acc = 0.0
        for other in project.clips {
            if other.id == clip.id { break }
            acc += other.duration
        }
        return acc
    }

    var clipAtPlayhead: EditClip? {
        var acc = 0.0
        for clip in project.clips {
            if playhead < acc + clip.duration { return clip }
            acc += clip.duration
        }
        return project.clips.last
    }

    // MARK: - Import

    /// Marks one import as started. Picker and Files paths call this
    /// when work begins; whichever path ends the import balances it.
    func beginImport() {
        activeImportCount += 1
        isImporting = true
    }

    private func endImport() {
        activeImportCount = max(0, activeImportCount - 1)
        isImporting = activeImportCount > 0
    }

    /// Ends one begun import with a visible error. No import in this
    /// app fails silently: if a pick cannot become a clip, the user
    /// is told why.
    func finishImportFailure(_ message: String) {
        presentImportError(message)
        endImport()
    }

    private func presentImportError(_ message: String) {
        if let existing = errorMessage, !existing.isEmpty, existing != message {
            errorMessage = "More than one item couldn't be imported. Most recently: \(message)"
        } else {
            errorMessage = message
        }
    }

    /// The engine's own read of a file's duration, when it can give
    /// one: the Rust engine answers {"cmd":"probe"} with concat-media's
    /// summary when it was built with media in (see engine/ in the
    /// repo); the stand-in and engine builds without media decline,
    /// and nil sends the caller to AVFoundation, which remains the
    /// fallback rather than a dead end.
    ///
    /// The call is synchronous FFI, so it runs off the main actor with
    /// a hard 3-second timeout: a probe that hangs or never answers
    /// must not be able to swallow the import — AVFoundation takes
    /// over instead. (The stand-in is not asked at all; it declines
    /// by definition, and it is not built for off-main use.)
    private func engineProbeDuration(_ url: URL) async -> Double? {
        guard engine.isNativeEngine else { return nil }
        let request: [String: Any] = ["cmd": "probe", "path": url.path]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let engine = self.engine
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
            let gate = OneShotGate()
            func resume(_ value: Double?) {
                guard gate.claim() else { return }
                continuation.resume(returning: value)
            }
            DispatchQueue.global(qos: .utility).async {
                let reply = engine.call(text)
                var seconds: Double?
                if let replyData = reply.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any],
                   (obj["ok"] as? Bool) == true,
                   let probe = obj["probe"] as? [String: Any],
                   let duration = probe["duration"] as? Double {
                    seconds = duration
                }
                resume(seconds)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                resume(nil)
            }
        }
    }

    /// Adds an already-copied file (inside the project media folder) to
    /// the end of the timeline.
    ///
    /// `importAlreadyStarted` means a picker path already counted this
    /// import with `beginImport()`; either way this method ends the
    /// count exactly once, on every exit. Success is verified, not
    /// assumed: the clip must be on the timeline afterwards, or the
    /// import is reported as failed.
    func addMedia(fileURL: URL, displayName: String? = nil, importAlreadyStarted: Bool = false) {
        if !importAlreadyStarted { beginImport() }
        Task {
            defer { endImport() }
            do {
                // The engine's own probe first: when the Rust engine
                // was built with concat-media in, it reads the file
                // itself. When it declines (the stand-in, or an engine
                // build without media) — or does not answer in time —
                // AVFoundation answers instead.
                let duration: Double
                if let probed = await engineProbeDuration(fileURL), probed.isFinite, probed > 0 {
                    duration = probed
                } else {
                    let asset = AVURLAsset(url: fileURL)
                    duration = try await asset.load(.duration).seconds
                }
                guard duration.isFinite, duration > 0 else {
                    presentImportError("That file has no readable length, so it couldn't be imported.")
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                let fallbackName = fileURL.deletingPathExtension().lastPathComponent
                let trimmedName = displayName?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = trimmedName.isEmpty
                    ? fallbackName
                    : (trimmedName as NSString).deletingPathExtension
                let clip = EditClip(
                    id: UUID(),
                    fileName: fileURL.lastPathComponent,
                    displayName: name.isEmpty ? "Clip" : name,
                    sourceDuration: duration,
                    trimStart: 0,
                    trimEnd: duration)
                guard let request = addClipRequest(clip) else {
                    presentImportError("That clip couldn't be prepared for the timeline.")
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                send(request)
                guard project.clips.contains(where: { $0.id == clip.id }) else {
                    // The engine answered without adding the clip (its
                    // own error, if it sent one, is already on screen).
                    if errorMessage == nil {
                        presentImportError("The editing engine couldn't add that clip to the timeline.")
                    }
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                if selectedClipID == nil { selectedClipID = clip.id }
                loadThumbnail(for: clip)
                schedulePreviewRebuild()
            } catch {
                presentImportError("Could not import that file: \(error.localizedDescription)")
            }
        }
    }

    /// Whether a file is a still image, by extension (checked against
    /// an explicit list — extension-based UTType lookup misses some
    /// formats, .webp and .heif among them) or by UTType conformance.
    private func isImageFile(_ url: URL) -> Bool {
        let imageExtensions: Set<String> = [
            "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff",
            "webp", "bmp", "dng", "avif",
        ]
        if imageExtensions.contains(url.pathExtension.lowercased()) { return true }
        if let type = UTType(filenameExtension: url.pathExtension),
           type.conforms(to: .image) {
            return true
        }
        return false
    }

    /// Imports from the Files app: copy first, then the same path as
    /// Photos. A photo file becomes a still-video clip, same as a
    /// Photos pick.
    func importFromFiles(_ url: URL) {
        beginImport()
        guard let copied = MediaFiles.copyFromScoped(url) else {
            finishImportFailure("Could not copy that file into the project.")
            return
        }
        let displayName = url.deletingPathExtension().lastPathComponent
        if let image = ImportImage.load(from: copied) {
            // Strong capture on purpose: StillVideo always completes
            // (it has a timeout), and this import must land an outcome
            // — a weak self that had gone away would strand the count.
            StillVideo.makeVideo(from: image) { [self] result in
                DispatchQueue.main.async {
                    try? FileManager.default.removeItem(at: copied)
                    switch result {
                    case .success(let videoURL):
                        self.addMedia(fileURL: videoURL, displayName: displayName,
                                      importAlreadyStarted: true)
                    case .failure(let error):
                        self.finishImportFailure(
                            "Could not turn that photo into a clip: \(error.localizedDescription)")
                    }
                }
            }
            return
        }
        if isImageFile(copied) || isImageFile(url) {
            try? FileManager.default.removeItem(at: copied)
            finishImportFailure("That photo's format could not be read on this phone.")
            return
        }
        addMedia(fileURL: copied, displayName: displayName, importAlreadyStarted: true)
    }

    // MARK: - Edits (all through the engine bridge)

    func select(_ clip: EditClip, seek: Bool = true) {
        selectedClipID = clip.id
        if seek { seekTo(startOffset(of: clip)) }
    }

    func deleteSelected() {
        guard let clip = selectedClip else { return }
        send(#"{"cmd":"removeClip","id":"\#(clip.id.uuidString)"}"#)
        // Split clips share one media file (a split references the
        // same fileName twice). Delete the file only once no clip
        // left on the timeline points at it — removing it while a
        // split sibling still references it would break that clip's
        // thumbnail, preview and export. (send() has already applied
        // the engine's reply, so project.clips is post-delete here.)
        if !project.clips.contains(where: { $0.fileName == clip.fileName }) {
            try? FileManager.default.removeItem(at: ProjectStore.mediaURL(clip.fileName))
        }
        thumbnails[clip.id] = nil
        if selectedClipID == clip.id { selectedClipID = project.clips.first?.id }
        schedulePreviewRebuild()
    }

    func moveSelected(by delta: Int) {
        guard let clip = selectedClip,
              let index = project.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        let target = index + delta
        guard project.clips.indices.contains(target) else { return }
        send(#"{"cmd":"moveClip","id":"\#(clip.id.uuidString)","to":\#(target)}"#)
        schedulePreviewRebuild()
    }

    func trimSelected(start: Double, end: Double) {
        guard let clip = selectedClip else { return }
        send(#"{"cmd":"trimClip","id":"\#(clip.id.uuidString)","start":\#(start),"end":\#(end)}"#)
        schedulePreviewRebuild()
    }

    /// Splits the selected clip where the playhead crosses it.
    func splitAtPlayhead() {
        guard let clip = selectedClip else { return }
        let offset = startOffset(of: clip)
        let local = playhead - offset
        guard local > 0.05, local < clip.duration - 0.05 else { return }
        let at = clip.trimStart + local
        send(#"{"cmd":"splitClip","id":"\#(clip.id.uuidString)","at":\#(at),"newId":"\#(UUID().uuidString)"}"#)
        for newClip in project.clips where thumbnails[newClip.id] == nil {
            loadThumbnail(for: newClip)
        }
        schedulePreviewRebuild()
    }

    // MARK: - Playback

    func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if playhead >= totalDuration - 0.05 { seekTo(0) }
            player.play()
            isPlaying = true
        }
    }

    /// Seeks the preview. An exact seek lands on the precise frame —
    /// what a tap or a finished scrub wants. A non-exact seek lets
    /// the player land within a small window around the target,
    /// which is what keeps a slider drag responsive: demanding the
    /// exact frame on every tick of a scrub makes the player decode
    /// its way to each intermediate position and the preview stutters.
    func seekTo(_ seconds: Double, exact: Bool = true) {
        let clamped = max(0, min(seconds, max(0, totalDuration - 0.01)))
        playhead = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        if exact {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
    }

    private func setUpPlayerObservers() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            self.playhead = time.seconds.isFinite ? time.seconds : 0
            self.isPlaying = self.player.timeControlStatus == .playing
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            self?.isPlaying = false
        }
    }

    /// Rebuilds the preview composition from the current edit, keeping
    /// the playhead roughly where it was. Debounced: trims fire often.
    private func schedulePreviewRebuild() {
        rebuildTask?.cancel()
        let clips = project.clips
        let wasPlaying = isPlaying
        let position = playhead
        rebuildTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            do {
                guard !clips.isEmpty else {
                    player.replaceCurrentItem(with: nil)
                    return
                }
                let composition = try await Exporter.makeComposition(clips: clips)
                if Task.isCancelled { return }
                let item = AVPlayerItem(asset: composition)
                // The preview has its own video composition (per-clip
                // fit transforms); the export builder's single
                // first-clip transform misplaces later clips here.
                // Export keeps its own builder — see Exporter.
                item.videoComposition = await Exporter.makePreviewVideoComposition(
                    for: composition, clips: clips)
                player.replaceCurrentItem(with: item)
                let target = min(position, max(0, totalDuration - 0.01))
                _ = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
                if wasPlaying { player.play() }
            } catch {
                errorMessage = "Preview failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Export

    func export() {
        guard !project.clips.isEmpty, !isExporting else { return }
        isExporting = true
        exportProgress = 0
        let clips = project.clips
        Task {
            defer { isExporting = false }
            do {
                exportedURL = try await Exporter.export(clips: clips) { [weak self] progress in
                    self?.exportProgress = progress
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Thumbnails

    private func loadThumbnail(for clip: EditClip) {
        Task {
            let asset = AVURLAsset(url: ProjectStore.mediaURL(clip.fileName))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            let at = clip.trimStart + min(0.5, clip.duration / 2)
            if let image = try? await generator.image(
                at: CMTime(seconds: at, preferredTimescale: 600)).image {
                thumbnails[clip.id] = UIImage(cgImage: image)
            }
        }
    }

    // MARK: - Engine plumbing

    /// Builds the addClip request, or nil if the clip cannot be
    /// encoded — the caller reports that as a failed import. (This
    /// used to fall back to a state request, which made a failed
    /// import look exactly like nothing happening.)
    private func addClipRequest(_ clip: EditClip) -> String? {
        guard let data = try? JSONEncoder().encode(clip),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let reqData = try? JSONSerialization.data(
                withJSONObject: ["cmd": "addClip", "clip": obj]),
              let string = String(data: reqData, encoding: .utf8) else {
            return nil
        }
        return string
    }

    private func send(_ requestJSON: String) {
        applyEngineReply(engine.call(requestJSON))
    }

    private func applyEngineReply(_ replyJSON: String) {
        guard let data = replyJSON.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if dict["ok"] as? Bool == false, let message = dict["error"] as? String {
            errorMessage = message
        }
        if let projectObj = dict["project"],
           let projectData = try? JSONSerialization.data(withJSONObject: projectObj),
           let decoded = try? JSONDecoder().decode(Project.self, from: projectData) {
            project = decoded
        }
    }
}

/// Lets exactly one of several racing completions through — used to
/// give the engine probe a timeout without ever resuming a
/// continuation twice.
private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
