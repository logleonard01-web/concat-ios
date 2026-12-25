// Models.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The edit model the shell works with. It is deliberately small: one
// timeline, one lane, clips in order, each with an in/out trim into its
// source file. Upstream's document model (concat-doc) is far richer —
// lanes, keyframes, effects — and is the model the Rust engine edits.
// This is the subset the native shell drives today, in the same spirit
// as the ClipView list the Android shell reads from its engine.

import Foundation

/// One clip on the timeline: a trimmed range of one source file.
struct EditClip: Identifiable, Codable, Equatable {
    var id: UUID
    /// File name inside the project media folder (see ProjectStore).
    var fileName: String
    var displayName: String
    /// Full length of the source file, seconds, probed at import.
    var sourceDuration: Double
    /// In-point into the source, seconds.
    var trimStart: Double
    /// Out-point into the source, seconds.
    var trimEnd: Double

    /// Length on the timeline, seconds.
    var duration: Double { max(0, trimEnd - trimStart) }
}

/// One project: a name and the clips on its timeline, in order.
struct Project: Codable, Equatable {
    var name: String = "Untitled"
    var clips: [EditClip] = []
}

/// Where the project lives on disk: Documents/ConcatProject, with the
/// project as a JSON file and imported media copied next to it, so a
/// project survives the app being reinstalled over itself and media the
/// user deletes from Photos is never lost mid-edit.
enum ProjectStore {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ConcatProject", isDirectory: true)
    }
    static var mediaDir: URL { root.appendingPathComponent("media", isDirectory: true) }
    static var exportsDir: URL { root.appendingPathComponent("exports", isDirectory: true) }
    static var projectFile: URL { root.appendingPathComponent("project.json") }

    static func ensureDirs() {
        for dir in [mediaDir, exportsDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    static func mediaURL(_ fileName: String) -> URL {
        // Pen-test M2: a name that comes from a project file is
        // reduced to its final path component before it is joined,
        // so it can never point outside the media folder. This one
        // function feeds every media read and the clip delete alike.
        let base = (fileName as NSString).lastPathComponent
        let safe = (base.isEmpty || base == "." || base == "..") ? "unnamed" : base
        return mediaDir.appendingPathComponent(safe)
    }
}

/// m:ss.t formatting used across the editor UI.
enum TimeFmt {
    static func string(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00.0" }
        let total = Int(seconds.rounded(.down))
        let tenths = Int((seconds - Double(total)) * 10)
        return String(format: "%d:%02d.%d", total / 60, total % 60, tenths)
    }
}
