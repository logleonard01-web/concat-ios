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

    /// The engine's own read of a file's duration, when it can give
    /// one: the Rust engine answers {"cmd":"probe"} with concat-media's
    /// summary when it was built with media in (see engine/ in the
    /// repo); the stand-in and engine builds without media decline,
    /// and nil sends the caller to AVFoundation, which remains the
    /// fallback rather than a dead end.
    private func engineProbeDuration(_ url: URL) -> Double? {
        let request: [String: Any] = ["cmd": "probe", "path": url.path]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let reply = engine.call(text)
        guard let replyData = reply.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              let probe = obj["probe"] as? [String: Any],
              let seconds = probe["duration"] as? Double else { return nil }
        return seconds
    }

    /// Adds an already-copied file (inside the project media folder) to
    /// the end of the timeline.
    func addMedia(fileURL: URL) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                // The engine's own probe first: when the Rust engine
                // was built with concat-media in, it reads the file
                // itself. When it declines (the stand-in, or an engine
                // build without media), AVFoundation answers instead.
                let duration: Double
                if let probed = engineProbeDuration(fileURL), probed.isFinite, probed > 0 {
                    duration = probed
                } else {
                    let asset = AVURLAsset(url: fileURL)
                    duration = try await asset.load(.duration).seconds
                }
                guard duration.isFinite, duration > 0 else {
                    errorMessage = "That file has no readable duration."
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                let name = fileURL.deletingPathExtension().lastPathComponent
                let clip = EditClip(
                    id: UUID(),
                    fileName: fileURL.lastPathComponent,
                    displayName: name.isEmpty ? "Clip" : name,
                    sourceDuration: duration,
                    trimStart: 0,
                    trimEnd: duration)
                send(addClipRequest(clip))
                if selectedClipID == nil { selectedClipID = clip.id }
                loadThumbnail(for: clip)
                schedulePreviewRebuild()
            } catch {
                errorMessage = "Could not import that video: \(error.localizedDescription)"
            }
        }
    }

    /// Imports from the Files app: copy first, then the same path as Photos.
    /// A photo file becomes a still-video clip, same as a Photos pick.
    func importFromFiles(_ url: URL) {
        guard let copied = MediaFiles.copyFromScoped(url) else {
            errorMessage = "Could not copy that file into the project."
            return
        }
        if let type = UTType(filenameExtension: copied.pathExtension),
           type.conforms(to: .image),
           let image = UIImage(contentsOfFile: copied.path) {
            isImporting = true
            StillVideo.makeVideo(from: image) { [weak self] videoURL in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isImporting = false
                    try? FileManager.default.removeItem(at: copied)
                    if let videoURL {
                        self.addMedia(fileURL: videoURL)
                    } else {
                        self.errorMessage = "Could not turn that photo into a clip."
                    }
                }
            }
            return
        }
        addMedia(fileURL: copied)
    }

    // MARK: - Edits (all through the engine bridge)

    func select(_ clip: EditClip, seek: Bool = true) {
        selectedClipID = clip.id
        if seek { seekTo(startOffset(of: clip)) }
    }

    func deleteSelected() {
        guard let clip = selectedClip else { return }
        send(#"{"cmd":"removeClip","id":"\#(clip.id.uuidString)"}"#)
        try? FileManager.default.removeItem(at: ProjectStore.mediaURL(clip.fileName))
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

    func seekTo(_ seconds: Double) {
        let clamped = max(0, min(seconds, max(0, totalDuration - 0.01)))
        playhead = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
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
                if let first = clips.first {
                    item.videoComposition = await Exporter.makeVideoComposition(
                        for: composition, firstClip: first)
                }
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

    private func addClipRequest(_ clip: EditClip) -> String {
        guard let data = try? JSONEncoder().encode(clip),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let reqData = try? JSONSerialization.data(
                withJSONObject: ["cmd": "addClip", "clip": obj]),
              let string = String(data: reqData, encoding: .utf8) else {
            return #"{"cmd":"state"}"#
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
