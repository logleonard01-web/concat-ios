// ContentView.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The phone editor's layout, per upstream's mobile design notes:
// preview on top, timeline below, tools along the bottom.

import SwiftUI
import UniformTypeIdentifiers

/// One active sheet at a time. Two `.sheet` modifiers on the same view
/// silently swallow each other in SwiftUI — the photo picker never
/// presented while the share sheet was also attached here — so both
/// sheets are routed through this single enum-driven presentation.
enum ActiveSheet: Identifiable {
    case photos
    case share(URL)

    var id: String {
        switch self {
        case .photos: return "photos"
        case .share(let url): return "share-\(url.path)"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = EditorViewModel()
    @State private var activeSheet: ActiveSheet?
    @State private var showingFilePicker = false
    /// True while the transport slider is being dragged, so seeks
    /// during the drag can be approximate (responsive) and only the
    /// final landing seek is exact.
    @State private var scrubbing = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                preview
                transport
                Divider().background(Theme.hairline)
                timeline
                inspector
                Spacer(minLength: 0)
                toolbar
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .photos:
                PhotoVideoPicker {
                    model.beginImport()
                } onPick: { url, name in
                    model.addMedia(fileURL: url, displayName: name, importAlreadyStarted: true)
                } onFailure: { message in
                    model.finishImportFailure(message)
                }
            case .share(let url):
                ShareSheet(items: [url])
            }
        }
        .fileImporter(isPresented: $showingFilePicker,
                      allowedContentTypes: [
                          .movie, .video, .mpeg4Movie, .quickTimeMovie,
                          .image, .jpeg, .png, .heic, .heif, .gif, .tiff, .bmp,
                          UTType(filenameExtension: "webp") ?? .image,
                          UTType(filenameExtension: "dng") ?? .image,
                      ],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                for url in urls { model.importFromFiles(url) }
            case .failure(let error):
                model.errorMessage = "Couldn't open the file picker result: \(error.localizedDescription)"
            }
        }
        .onChange(of: model.exportedURL) { url in
            if let url { activeSheet = .share(url) }
        }
        .alert("Something went wrong", isPresented: errorBinding) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .overlay { if model.isExporting { exportOverlay } }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } })
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Text("Concat")
                .font(.headline)
                .foregroundColor(Theme.text)
            Text(model.engineIsNative ? "Rust engine" : "Local engine")
                .font(.caption2)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Theme.surfaceRaised)
                .foregroundColor(Theme.muted)
                .clipShape(Capsule())
            Spacer()
            Text(TimeFmt.string(model.totalDuration))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(Theme.muted)
            Button {
                model.export()
            } label: {
                Text("Export")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(model.project.clips.isEmpty ? Theme.surfaceRaised : Theme.accent)
                    .foregroundColor(model.project.clips.isEmpty ? Theme.muted : .black)
                    .clipShape(Capsule())
            }
            .disabled(model.project.clips.isEmpty || model.isExporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Preview + transport

    private var preview: some View {
        ZStack {
            Color.black
            if model.project.clips.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 40))
                        .foregroundColor(Theme.muted)
                    Text("Import a video or photo to start editing")
                        .foregroundColor(Theme.muted)
                }
            } else {
                PlayerView(player: model.player)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }

    private var transport: some View {
        HStack(spacing: 16) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22))
                    .foregroundColor(Theme.text)
                    .frame(width: 44, height: 44)
            }
            .disabled(model.project.clips.isEmpty)
            Text(TimeFmt.string(model.playhead))
                .font(.callout.monospacedDigit())
                .foregroundColor(Theme.text)
            Slider(
                value: Binding(
                    get: { model.playhead },
                    set: { model.seekTo($0, exact: !scrubbing) }),
                in: 0...max(model.totalDuration, 0.01),
                onEditingChanged: { editing in
                    scrubbing = editing
                    if !editing { model.seekTo(model.playhead) }
                }
            )
            .tint(Theme.accent)
            .disabled(model.project.clips.isEmpty)
            Text(TimeFmt.string(model.totalDuration))
                .font(.callout.monospacedDigit())
                .foregroundColor(Theme.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    // MARK: - Timeline

    private var timeline: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.project.clips) { clip in
                    clipCard(clip)
                }
                if model.project.clips.isEmpty {
                    Text("The timeline is empty. Use Photos or Files below — imported clips and photos land here, in order.")
                        .font(.footnote)
                        .foregroundColor(Theme.muted)
                        .padding(.vertical, 24)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(height: 118)
        .background(Theme.surface)
    }

    private func clipCard(_ clip: EditClip) -> some View {
        let selected = model.selectedClipID == clip.id
        let width = min(200, max(76, clip.duration * 16))
        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottomLeading) {
                if let thumb = model.thumbnails[clip.id] {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: 62)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Theme.surfaceRaised)
                        .frame(width: width, height: 62)
                        .overlay(Image(systemName: "film").foregroundColor(Theme.muted))
                }
                Text(TimeFmt.string(clip.duration))
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .padding(4)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? Theme.accent : Theme.hairline, lineWidth: selected ? 2.5 : 1))
            Text(clip.displayName)
                .font(.caption2)
                .foregroundColor(selected ? Theme.text : Theme.muted)
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
        }
        .onTapGesture { model.select(clip) }
    }

    // MARK: - Selected clip inspector

    /// Position of the selected clip on the timeline (0 when there is
    /// no selection — the inspector is hidden then anyway).
    private var clipIndex: Int {
        guard let clip = model.selectedClip else { return 0 }
        return model.project.clips.firstIndex(where: { $0.id == clip.id }) ?? 0
    }

    /// Mirrors splitAtPlayhead's own guard, so the Split button can
    /// show the state instead of silently doing nothing on tap.
    private func canSplit(_ clip: EditClip) -> Bool {
        let local = model.playhead - model.startOffset(of: clip)
        return local > 0.05 && local < clip.duration - 0.05
    }

    @ViewBuilder
    private var inspector: some View {
        if let clip = model.selectedClip {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(clip.displayName)
                        .font(.subheadline.bold())
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Spacer()
                    Text("\(TimeFmt.string(clip.trimStart)) – \(TimeFmt.string(clip.trimEnd))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(Theme.muted)
                }
                TrimRow(title: "In", value: clip.trimStart, range: 0...(clip.trimEnd - 0.1)) { v in
                    model.trimSelected(start: v, end: clip.trimEnd)
                }
                TrimRow(title: "Out", value: clip.trimEnd, range: (clip.trimStart + 0.1)...clip.sourceDuration) { v in
                    model.trimSelected(start: clip.trimStart, end: v)
                }
                HStack(spacing: 10) {
                    // Disabled states mirror the model's own guards:
                    // Back/Fwd do nothing at the ends of the timeline,
                    // and Split does nothing unless the playhead is
                    // inside this clip — a greyed button says so,
                    // where a live-looking one just ate the tap.
                    inspectorButton("chevron.left", "Back",
                                    disabled: clipIndex == 0) { model.moveSelected(by: -1) }
                    inspectorButton("chevron.right", "Fwd",
                                    disabled: clipIndex >= model.project.clips.count - 1) { model.moveSelected(by: 1) }
                    inspectorButton("scissors", "Split",
                                    disabled: !canSplit(clip)) { model.splitAtPlayhead() }
                    Spacer()
                    Button(role: .destructive) { model.deleteSelected() } label: {
                        Label("Delete", systemImage: "trash")
                            .font(.caption.bold())
                    }
                    .foregroundColor(Theme.danger)
                }
            }
            .padding(14)
            .background(Theme.bg)
            // Fresh view state per clip: the trim sliders' drafts
            // belong to the clip they were dragged on.
            .id(clip.id)
        }
    }

    private func inspectorButton(_ icon: String, _ label: String, disabled: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.surfaceRaised)
                .foregroundColor(Theme.text)
                .clipShape(Capsule())
        }
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: - Bottom toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            toolbarButton("photo.on.rectangle.angled", "Photos") { activeSheet = .photos }
            toolbarButton("folder", "Files") { showingFilePicker = true }
            if model.isImporting {
                ProgressView().tint(Theme.accent)
                Text(model.activeImportCount > 1
                     ? "Importing \(model.activeImportCount)…"
                     : "Importing…")
                    .font(.caption)
                    .foregroundColor(Theme.muted)
            }
            Spacer()
            Text(model.project.clips.count == 1 ? "1 clip" : "\(model.project.clips.count) clips")
                .font(.caption)
                .foregroundColor(Theme.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.surface)
    }

    private func toolbarButton(_ icon: String, _ label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.subheadline.bold())
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surfaceRaised)
                .foregroundColor(Theme.text)
                .clipShape(Capsule())
        }
    }

    private var exportOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView(value: model.exportProgress)
                    .tint(Theme.accent)
                    .frame(width: 200)
                Text("Exporting… \(Int(model.exportProgress * 100))%")
                    .font(.callout)
                    .foregroundColor(Theme.text)
            }
            .padding(24)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// One trim slider (In or Out) in the clip inspector.
///
/// Dragging used to commit on every tick: each intermediate value
/// was an engine round-trip (JSON encode, FFI call, project decode)
/// plus a queued preview rebuild, for the whole length of the drag.
/// The slider now holds a local draft while it is dragged and
/// commits once, when the drag ends — the end state is identical,
/// the storm of intermediate edits is gone. The inspector view is
/// keyed by clip id, so a draft can never leak onto another clip.
private struct TrimRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let onCommit: (Double) -> Void

    @State private var draft: Double?

    var body: some View {
        let shown = draft ?? value
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.bold())
                .foregroundColor(Theme.muted)
                .frame(width: 26, alignment: .leading)
            Slider(
                value: Binding(get: { shown }, set: { draft = $0 }),
                in: range, step: 0.05,
                onEditingChanged: { editing in
                    if !editing, let draft {
                        onCommit(min(max(draft, range.lowerBound), range.upperBound))
                        self.draft = nil
                    }
                })
                .tint(Theme.accent)
            Text(TimeFmt.string(shown))
                .font(.caption.monospacedDigit())
                .foregroundColor(Theme.muted)
                .frame(width: 46, alignment: .trailing)
        }
    }
}
