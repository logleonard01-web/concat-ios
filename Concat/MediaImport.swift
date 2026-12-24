// MediaImport.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Getting footage in: the photo library (PHPicker, no permission prompt
// needed) and the Files app (.fileImporter in the view). Either way the
// file is COPIED into the project media folder first — the edit must
// never depend on a file the user can delete somewhere else.
//
// Every picker result is accounted for: it either reaches the editor
// as an imported file or reports a plain-language failure. There are
// no code paths here that simply stop answering.

import AVFoundation
import ImageIO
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

/// Decodes still images, including formats UIImage(contentsOfFile:)
/// does not always handle directly. ImageIO understands the common
/// camera and web formats (JPEG, PNG, HEIC/HEIF, GIF, TIFF, WebP where
/// the OS ships a decoder, and more).
enum ImportImage {
    static func load(from url: URL) -> UIImage? {
        if let image = UIImage(contentsOfFile: url.path) { return image }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(from: source)
    }

    static func load(data: Data) -> UIImage? {
        if let image = UIImage(data: data) { return image }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source)
    }

    private static func thumbnail(from source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Turns a still photo into a short video clip (3 seconds, H.264) so a
/// photo can sit on the timeline like any other clip.
///
/// The completion is called exactly once, with a Result: every failure
/// — bad image, writer that will not start, a frame the writer refuses,
/// a write that never finishes — is reported instead of dropped.
enum StillVideo {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// One-shot gate so the several asynchronous exits below can never
    /// complete twice (or, worse, race a timeout).
    private final class CompletionGate: @unchecked Sendable {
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

    static func makeVideo(from image: UIImage,
                          completion: @escaping (Result<URL, Error>) -> Void) {
        let gate = CompletionGate()
        func complete(_ result: Result<URL, Error>) {
            guard gate.claim() else { return }
            completion(result)
        }
        func fail(_ message: String) {
            complete(.failure(Failure(message: message)))
        }

        // Flatten orientation and cap the long edge at 1920, even dims.
        let maxEdge: CGFloat = 1920
        var w = image.size.width
        var h = image.size.height
        guard w > 0, h > 0 else {
            fail("That photo has no readable size.")
            return
        }
        let longEdge = max(w, h)
        if longEdge > maxEdge {
            let scale = maxEdge / longEdge
            w *= scale
            h *= scale
        }
        let width = max(2, Int(w) - Int(w) % 2)
        let height = max(2, Int(h) - Int(h) % 2)
        let target = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let flat = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let cgImage = flat.cgImage else {
            fail("That photo could not be prepared as a clip.")
            return
        }

        ProjectStore.ensureDirs()
        let out = ProjectStore.mediaURL("\(UUID().uuidString).mp4")
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        } catch {
            complete(.failure(error))
            return
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        // The frame buffers are 32BGRA on purpose: the CGContext below
        // draws with premultipliedFirst | byteOrder32Little, which
        // lays out bytes as B,G,R,A. Declaring 32ARGB here instead
        // made the encoder swap red and blue — every photo clip came
        // out blue (fixed in v0.3.2 after Logan's v0.3.1 test).
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.canAdd(input) else {
            fail("The video writer would not accept a photo clip.")
            return
        }
        writer.add(input)

        // The writer must be started BEFORE its pixel buffer pool is
        // touched: the adaptor's pool does not exist until writing is
        // under way. Reading it earlier was the original still-photo
        // bug — the pool came back nil and the conversion stopped
        // without telling anyone. If the pool is still unavailable we
        // fall back to a pixel buffer created by hand.
        guard writer.startWriting() else {
            complete(.failure(writer.error
                ?? Failure(message: "The video writer would not start.")))
            return
        }
        writer.startSession(atSourceTime: .zero)

        func manualPixelBuffer() -> CVPixelBuffer? {
            let attributes: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
            var created: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created)
            return status == kCVReturnSuccess ? created : nil
        }

        let pixelBuffer: CVPixelBuffer
        if let pool = adaptor.pixelBufferPool {
            var pooled: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled) == kCVReturnSuccess,
               let pooled {
                pixelBuffer = pooled
            } else if let manual = manualPixelBuffer() {
                pixelBuffer = manual
            } else {
                writer.cancelWriting()
                fail("Could not allocate a frame for the photo clip.")
                return
            }
        } else if let manual = manualPixelBuffer() {
            pixelBuffer = manual
        } else {
            writer.cancelWriting()
            fail("Could not allocate a frame for the photo clip.")
            return
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: base, width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            writer.cancelWriting()
            fail("Could not draw the photo into its clip.")
            return
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let fps: Int32 = 30
        let totalFrames = 90 // 3 seconds
        var nextFrame = 0
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "concat.stillvideo.frames")) {
            while nextFrame < totalFrames {
                guard input.isReadyForMoreMediaData else { return }
                let time = CMTime(value: CMTimeValue(nextFrame), timescale: fps)
                guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                    let error = writer.error
                        ?? Failure(message: "The video writer stopped accepting frames.")
                    input.markAsFinished()
                    writer.cancelWriting()
                    complete(.failure(error))
                    return
                }
                nextFrame += 1
            }
            input.markAsFinished()
            writer.finishWriting {
                if writer.status == .completed {
                    complete(.success(out))
                } else {
                    complete(.failure(writer.error
                        ?? Failure(message: "The photo clip could not be finished.")))
                }
            }
        }
        // A writer that never asks for data must not hang the import
        // forever: after 30 seconds the attempt is a failure, said out
        // loud, and the writer is torn down.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
            if gate.claim() {
                writer.cancelWriting()
                completion(.failure(Failure(
                    message: "Turning that photo into a clip took too long and was stopped.")))
            }
        }
    }
}

/// PHPicker for videos AND photos, any number at once. Photos are
/// converted to still-video clips before they reach the timeline.
///
/// Callback contract, per picked item: `onBegin` fires once when its
/// loading starts, then exactly one of `onPick` / `onFailure` fires.
/// The editor counts begun imports, so a pick can never vanish: it
/// ends as a clip or as a visible error.
struct PhotoVideoPicker: UIViewControllerRepresentable {
    var onBegin: () -> Void
    /// Called once per imported item, with the URL of its copy inside
    /// the project media folder and the picker's suggested file name.
    var onPick: (URL, String?) -> Void
    /// Called once per item that could not be imported, with the reason.
    var onFailure: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .any(of: [.images, .videos, .livePhotos])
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
            for result in results {
                parent.onBegin()
                handle(result)
            }
            parent.dismiss()
        }

        // MARK: Outcome helpers (always on the main queue)

        private func succeed(_ url: URL, suggestedName: String?) {
            DispatchQueue.main.async { self.parent.onPick(url, suggestedName) }
        }

        private func fail(_ message: String) {
            DispatchQueue.main.async { self.parent.onFailure(message) }
        }

        /// The provider's own registered type identifier that conforms
        /// to `target` — loading by the exact registered identifier is
        /// more reliable than asking for the abstract UTI.
        private func typeIdentifier(for provider: NSItemProvider, conformingTo target: UTType) -> String? {
            provider.registeredTypeIdentifiers.first { identifier in
                UTType(identifier)?.conforms(to: target) == true
            }
        }

        private func handle(_ result: PHPickerResult) {
            let provider = result.itemProvider
            let suggestedName = provider.suggestedName
            let isImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            let isMovie = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.video.identifier)
            if isImage && !isMovie {
                loadImage(provider, suggestedName: suggestedName)
            } else if isMovie {
                loadMovie(provider, suggestedName: suggestedName)
            } else if isImage {
                loadImage(provider, suggestedName: suggestedName)
            } else {
                fail("That item is not a photo or video Concat can import.")
            }
        }

        // MARK: Movies

        private func loadMovie(_ provider: NSItemProvider, suggestedName: String?) {
            let identifier = typeIdentifier(for: provider, conformingTo: .movie)
                ?? typeIdentifier(for: provider, conformingTo: .video)
                ?? UTType.movie.identifier
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, _ in
                // The temporary file exists only inside this callback:
                // copy it into the project before doing anything else.
                if let url, let copied = MediaFiles.copyIntoProject(from: url) {
                    self.succeed(copied, suggestedName: suggestedName)
                    return
                }
                // Fallback for items with no usable file representation
                // (e.g. iCloud-only videos): pull the data and stage it
                // in a temp file, then copy that in.
                self.loadMovieData(provider, identifier: identifier, suggestedName: suggestedName)
            }
        }

        private func loadMovieData(_ provider: NSItemProvider, identifier: String,
                                   suggestedName: String?) {
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, error in
                guard let data else {
                    self.fail("Couldn't load that video from your library. "
                        + (error?.localizedDescription ?? "The item provided no video data."))
                    return
                }
                let ext = UTType(identifier)?.preferredFilenameExtension
                    ?? provider.registeredTypeIdentifiers
                        .compactMap { UTType($0)?.preferredFilenameExtension }.first
                    ?? "mov"
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).\(ext)")
                do {
                    try data.write(to: tmp, options: .atomic)
                } catch {
                    self.fail("Couldn't save that video while importing: \(error.localizedDescription)")
                    return
                }
                guard let copied = MediaFiles.copyIntoProject(from: tmp) else {
                    try? FileManager.default.removeItem(at: tmp)
                    self.fail("Couldn't copy that video into the project.")
                    return
                }
                try? FileManager.default.removeItem(at: tmp)
                self.succeed(copied, suggestedName: suggestedName)
            }
        }

        // MARK: Photos

        private func loadImage(_ provider: NSItemProvider, suggestedName: String?) {
            let identifier = typeIdentifier(for: provider, conformingTo: .image)
                ?? UTType.image.identifier
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, _ in
                if let url, let image = ImportImage.load(from: url) {
                    self.convert(image, suggestedName: suggestedName)
                    return
                }
                self.loadImageData(provider, identifier: identifier, suggestedName: suggestedName)
            }
        }

        private func loadImageData(_ provider: NSItemProvider, identifier: String,
                                   suggestedName: String?) {
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, error in
                guard let data else {
                    self.fail("Couldn't load that photo from your library. "
                        + (error?.localizedDescription ?? "The item provided no photo data."))
                    return
                }
                guard let image = ImportImage.load(data: data) else {
                    self.fail("That photo's format could not be read on this phone.")
                    return
                }
                self.convert(image, suggestedName: suggestedName)
            }
        }

        private func convert(_ image: UIImage, suggestedName: String?) {
            StillVideo.makeVideo(from: image) { result in
                switch result {
                case .success(let videoURL):
                    self.succeed(videoURL, suggestedName: suggestedName)
                case .failure(let error):
                    self.fail("Couldn't turn that photo into a clip: \(error.localizedDescription)")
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
