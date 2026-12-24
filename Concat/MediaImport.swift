// MediaImport.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Getting footage in: the photo library (PHPicker, no permission prompt
// needed) and the Files app (.fileImporter in the view). Either way the
// file is COPIED into the project media folder first — the edit must
// never depend on a file the user can delete somewhere else.

import AVFoundation
import SwiftUI
import PhotosUI
import UIKit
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

/// Turns a still photo into a short video clip (3 seconds, H.264) so a
/// photo can sit on the timeline like any other clip.
enum StillVideo {
    static func makeVideo(from image: UIImage, completion: @escaping (URL?) -> Void) {
        // Flatten orientation and cap the long edge at 1920, even dims.
        let maxEdge: CGFloat = 1920
        var w = image.size.width
        var h = image.size.height
        let longEdge = max(w, h)
        if longEdge > maxEdge {
            let scale = maxEdge / longEdge
            w *= scale
            h *= scale
        }
        let width = max(2, Int(w) - Int(w) % 2)
        let height = max(2, Int(h) - Int(h) % 2)
        let target = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: target)
        let flat = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let cgImage = flat.cgImage else { completion(nil); return }

        ProjectStore.ensureDirs()
        let out = ProjectStore.mediaURL("\(UUID().uuidString).mp4")
        guard let writer = try? AVAssetWriter(outputURL: out, fileType: .mp4) else {
            completion(nil)
            return
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.canAdd(input) else { completion(nil); return }
        writer.add(input)

        guard let pool = adaptor.pixelBufferPool else { completion(nil); return }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { completion(nil); return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let context = CGContext(
                data: base, width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.translateBy(x: 0, y: CGFloat(height))
            context?.scaleBy(x: 1, y: -1)
            context?.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        guard writer.startWriting() else { completion(nil); return }
        writer.startSession(atSourceTime: .zero)
        let fps: Int32 = 30
        let totalFrames = 90 // 3 seconds
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "concat.stillvideo")) {
            var frame = 0
            while input.isReadyForMoreMediaData, frame < totalFrames {
                let time = CMTime(value: CMTimeValue(frame), timescale: fps)
                if !adaptor.append(buffer, withPresentationTime: time) { break }
                frame += 1
            }
            if frame >= totalFrames {
                input.markAsFinished()
                writer.finishWriting {
                    completion(writer.status == .completed ? out : nil)
                }
            }
        }
    }
}

/// PHPicker for videos AND photos, any number at once. Photos are
/// converted to still-video clips before they reach the timeline.
struct PhotoVideoPicker: UIViewControllerRepresentable {
    /// Called once per picked item, with the URL of its copy inside the
    /// project media folder.
    var onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .any(of: [.images, .videos])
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
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                   !provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    // Photo: load it, then turn it into a still-video clip.
                    provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                        if let url, let image = UIImage(contentsOfFile: url.path) {
                            StillVideo.makeVideo(from: image) { videoURL in
                                if let videoURL {
                                    DispatchQueue.main.async { self.parent.onPick(videoURL) }
                                }
                            }
                            return
                        }
                        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                            guard let data, let image = UIImage(data: data) else { return }
                            StillVideo.makeVideo(from: image) { videoURL in
                                if let videoURL {
                                    DispatchQueue.main.async { self.parent.onPick(videoURL) }
                                }
                            }
                        }
                    }
                    continue
                }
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
