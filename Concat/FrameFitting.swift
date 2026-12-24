// FrameFitting.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Pure framing math for the preview: given a clip's natural size and
// its track's preferred transform, produce the affine transform that
// presents the clip aspect-fit and centered on a shared canvas.
//
// Kept free of AVFoundation types so the algebra stands on its own.
// A host-side mirror of these exact steps (same formulas, same
// CGAffineTransform concatenation order) is checked in next to the
// project at ~/workspace/concat-ios/framefit_check.py: it proves the
// mapped rect lands centered and inside the canvas for identity,
// 90°/180° rotation, negative-origin rotation, smaller, larger and
// portrait-on-landscape sources, and that for the canvas-defining
// first clip the result is exactly the transform the export builder
// has always computed.

import CoreGraphics
import Foundation

enum FrameFitter {
    /// The rect a track's picture occupies once its preferred
    /// transform is applied. The origin can be negative or non-zero
    /// for rotations — that is expected, and is what the shift step
    /// in fitTransform corrects.
    static func displayRect(naturalSize: CGSize,
                            preferredTransform: CGAffineTransform) -> CGRect {
        CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
    }

    /// The picture's size once its preferred transform is applied
    /// (a portrait clip stored as landscape pixels reports portrait
    /// dimensions here).
    static func displaySize(naturalSize: CGSize,
                            preferredTransform: CGAffineTransform) -> CGSize {
        let rect = displayRect(naturalSize: naturalSize,
                               preferredTransform: preferredTransform)
        return CGSize(width: abs(rect.width), height: abs(rect.height))
    }

    /// The full placement transform, in application order:
    ///   1. the track's own preferred transform (orientation),
    ///   2. shift the transformed picture into positive space,
    ///   3. the uniform aspect-fit scale (min of the two axis ratios,
    ///      so nothing is cropped and nothing is stretched),
    ///   4. translate so the scaled picture is centered on the canvas.
    static func fitTransform(naturalSize: CGSize,
                             preferredTransform: CGAffineTransform,
                             canvas: CGSize) -> CGAffineTransform {
        let rect = displayRect(naturalSize: naturalSize,
                               preferredTransform: preferredTransform)
        let displayWidth = abs(rect.width)
        let displayHeight = abs(rect.height)
        guard displayWidth > 0, displayHeight > 0,
              canvas.width > 0, canvas.height > 0 else {
            return preferredTransform
        }
        let scale = min(canvas.width / displayWidth, canvas.height / displayHeight)
        let centerX = (canvas.width - displayWidth * scale) / 2
        let centerY = (canvas.height - displayHeight * scale) / 2
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: -rect.origin.x,
                                             y: -rect.origin.y))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: centerX, y: centerY))
    }
}
