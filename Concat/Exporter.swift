// Exporter.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The core function, in the app's name: lay the trimmed clips end to end
// on one timeline and render the result. AVFoundation does the media
// work here (upstream's engine uses its own ffmpeg-based pipeline via
// concat-export; the composition here is the native equivalent — same
// edit semantics: in/out ranges, in order, nothing else).
//
// The same composition builder feeds the in-app preview, so what plays
// is what exports.

import AVFoundation
import Foundation

enum ExporterError: LocalizedError {
    case noClips
    case clipHasNoVideo(String)
    case exportUnavailable
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noClips: return "There is nothing on the timeline to export."
        case .clipHasNoVideo(let name): return "“\(name)” has no video track."
        case .exportUnavailable: return "No export session could be created for this edit."
        case .exportFailed(let why): return "Export failed: \(why)"
        }
    }
}

enum Exporter {
    private static let timescale: CMTimeScale = 600

    /// Builds the composition: every clip's trimmed range, in timeline
    /// order, video and audio, back to back with no gaps.
    static func makeComposition(clips: [EditClip]) async throws -> AVMutableComposition {
        guard !clips.isEmpty else { throw ExporterError.noClips }
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExporterError.exportUnavailable
        }
        let audioTrack = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        var firstTransform: CGAffineTransform?
        for clip in clips {
            let asset = AVURLAsset(url: ProjectStore.mediaURL(clip.fileName))
            let range = CMTimeRange(
                start: CMTime(seconds: clip.trimStart, preferredTimescale: timescale),
                duration: CMTime(seconds: clip.duration, preferredTimescale: timescale))
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideo = videoTracks.first else {
                throw ExporterError.clipHasNoVideo(clip.displayName)
            }
            try videoTrack.insertTimeRange(range, of: sourceVideo, at: cursor)
            if firstTransform == nil {
                firstTransform = try await sourceVideo.load(.preferredTransform)
            }
            if let audioTrack,
               let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
                // A clip with no sound, or sound shorter than the picture,
                // must not fail the whole edit.
                try? audioTrack.insertTimeRange(range, of: sourceAudio, at: cursor)
            }
            cursor = cursor + range.duration
        }
        if let firstTransform { videoTrack.preferredTransform = firstTransform }
        return composition
    }

    /// A video composition that presents the first clip's orientation
    /// correctly (portrait footage exports portrait, not letterboxed
    /// sideways), sized from the first clip's transformed natural size.
    static func makeVideoComposition(
        for composition: AVMutableComposition, firstClip: EditClip
    ) async -> AVMutableVideoComposition? {
        guard let compTrack = composition.tracks(withMediaType: .video).first else { return nil }
        let asset = AVURLAsset(url: ProjectStore.mediaURL(firstClip.fileName))
        guard let source = try? await asset.loadTracks(withMediaType: .video).first,
              let naturalSize = try? await source.load(.naturalSize),
              let transform = try? await source.load(.preferredTransform) else { return nil }

        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let renderSize = CGSize(width: abs(rect.width), height: abs(rect.height))
        guard renderSize.width > 0, renderSize.height > 0 else { return nil }

        // Shift the transformed picture back into positive space.
        let placed = transform.concatenating(
            CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y))
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compTrack)
        layerInstruction.setTransform(placed, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        return videoComposition
    }

    /// Preview-only video composition: one instruction per clip, each
    /// carrying the transform that fits THAT clip centered on the
    /// canvas (the canvas is the first clip's display size — the same
    /// canvas policy as the export builder above).
    ///
    /// Why the preview does not use the builder above: that builder
    /// sets ONE layer transform for the whole timeline, computed from
    /// the first clip, and the preview applies it to every segment.
    /// For any later clip whose display size differs from the first
    /// clip's, that mapping neither scales nor centers — the segment
    /// is drawn through the first clip's transform at its own natural
    /// size, anchored at the canvas origin. Concretely (verified by
    /// the host-side check in framefit_check.py): a 1920×1440 photo
    /// after a portrait video is mapped to the rect (-360, 0,
    /// 1440×1920) on the 1080×1920 canvas — rotated by the video's
    /// matrix and hanging off the edge, i.e. shoved into a corner and
    /// clipped; a smaller photo sits unscaled in the corner. Per-clip
    /// instructions are the fix. For the first clip, FrameFitter's
    /// result is exactly the transform the shared builder computes,
    /// so single-clip previews are unchanged.
    ///
    /// The export path deliberately keeps the builder above, byte for
    /// byte: exported framing is confirmed good and is not this
    /// change's business.
    static func makePreviewVideoComposition(
        for composition: AVMutableComposition, clips: [EditClip]
    ) async -> AVMutableVideoComposition? {
        guard let compTrack = composition.tracks(withMediaType: .video).first,
              let first = clips.first,
              let canvas = await displaySize(of: first),
              canvas.width > 0, canvas.height > 0 else { return nil }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for clip in clips {
            let duration = CMTime(seconds: clip.duration, preferredTimescale: timescale)
            guard duration > .zero,
                  let source = await videoTrack(of: clip),
                  let naturalSize = try? await source.load(.naturalSize),
                  let transform = try? await source.load(.preferredTransform)
            else { return nil }
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compTrack)
            layerInstruction.setTransform(
                FrameFitter.fitTransform(naturalSize: naturalSize,
                                         preferredTransform: transform,
                                         canvas: canvas),
                at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: duration)
            instruction.layerInstructions = [layerInstruction]
            instructions.append(instruction)
            cursor = cursor + duration
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = instructions
        videoComposition.renderSize = canvas
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        return videoComposition
    }

    private static func videoTrack(of clip: EditClip) async -> AVAssetTrack? {
        let asset = AVURLAsset(url: ProjectStore.mediaURL(clip.fileName))
        let tracks = try? await asset.loadTracks(withMediaType: .video)
        return tracks?.first
    }

    private static func displaySize(of clip: EditClip) async -> CGSize? {
        guard let track = await videoTrack(of: clip),
              let naturalSize = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return nil }
        return FrameFitter.displaySize(naturalSize: naturalSize,
                                       preferredTransform: transform)
    }

    /// Renders the edit to an .mp4 in the project's exports folder.
    /// `onProgress` is called on the main actor with 0...1.
    static func export(
        clips: [EditClip],
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        let composition = try await makeComposition(clips: clips)
        guard let session = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw ExporterError.exportUnavailable
        }
        ProjectStore.ensureDirs()
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let out = ProjectStore.exportsDir.appendingPathComponent("Concat-\(stamp).mp4")
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        if let first = clips.first {
            session.videoComposition = await makeVideoComposition(for: composition, firstClip: first)
        }

        let poller = Task { @MainActor in
            while session.status == .waiting || session.status == .exporting {
                onProgress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { poller.cancel() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                default:
                    continuation.resume(throwing: ExporterError.exportFailed(
                        session.error?.localizedDescription ?? "unknown error"))
                }
            }
        }
        await MainActor.run { onProgress(1) }
        return out
    }
}
