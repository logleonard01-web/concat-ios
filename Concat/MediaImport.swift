// MediaImport.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Getting footage in: the photo library (PHPicker, no permission prompt
// needed) and the Files app (.fileImporter in the view). Either way the
// file is COPIED into the project media folder first — the edit must
// never depend on a file the user can delete somewhere else.

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum MediaFiles {
    /// Copies a file into the project media folder under a fresh name.
    /// Returns the destination URL, or nil if the copy failed.
    static func copyIntoProject(from source: URL) -> URL? {
        ProjectStore.ensureDirs()
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let dest = ProjectStore.mediaURL("\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: source, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    /// copyIntoProject for security-scoped URLs from the Files picker.
    static func copyFromScoped(_ source: URL) -> URL? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        return copyIntoProject(from: source)
    }
}

/// PHPicker limited to videos, any number at once.
struct PhotoVideoPicker: UIViewControllerRepresentable {
    /// Called once per picked video, with the URL of its copy inside the
    /// project media folder.
    var onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .videos
        config.selectionLimit = 0
        let controller = PHPickerViewController(configuration: config)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoVideoPicker
        init(parent: PhotoVideoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            for result in results {
                let provider = result.itemProvider
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    // The temporary file exists only inside this callback:
                    // copy it into the project before doing anything else.
                    if let url, let copied = MediaFiles.copyIntoProject(from: url) {
                        DispatchQueue.main.async { self.parent.onPick(copied) }
                        return
                    }
                    // Fallback for items with no file representation
                    // (e.g. iCloud-only videos): pull the data and stage
                    // it in a temp file, then copy that in.
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.movie.identifier) { data, _ in
                        guard let data else { return }
                        let ext = provider.registeredTypeIdentifiers
                            .compactMap { UTType($0)?.preferredFilenameExtension }.first ?? "mov"
                        let tmp = FileManager.default.temporaryDirectory
                            .appendingPathComponent("\(UUID().uuidString).\(ext)")
                        guard (try? data.write(to: tmp)) != nil,
                              let copied = MediaFiles.copyIntoProject(from: tmp) else { return }
                        try? FileManager.default.removeItem(at: tmp)
                        DispatchQueue.main.async { self.parent.onPick(copied) }
                    }
                }
            }
        }
    }
}

/// The system share sheet, for handing a finished export onward.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
