// EngineBridge.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The shell talks to the editing engine only through this bridge, one
// JSON request per call and a JSON reply — the same shape as upstream's
// concat-api (`EditorApi.call(json)`), which the Android app reaches
// through UniFFI. Keeping the boundary here means the Rust core can be
// linked later behind the same protocol without touching the UI:
//
//   - `NativeEngine`: upstream's real document engine — concat-doc's
//     model and edit commands, linked as libconcat_ios_engine.a and
//     reached through UniFFI-generated bindings (NativeEngine.swift).
//   - `LocalEngine`: an in-memory model persisted as a JSON file in
//     the project folder — the same role Android's FakeEngineBridge
//     plays when its native library is absent. It remains as the
//     fallback for any launch where the Rust engine does not open and
//     answer, and behind the ConcatForceLocalEngine default.

import Foundation

protocol EngineBridge: AnyObject {
    /// True when the Rust engine answers; false for the local stand-in.
    var isNativeEngine: Bool { get }
    /// One JSON request in, one JSON reply out.
    /// Requests:  {"cmd":"state"}
    ///            {"cmd":"probe","path":"<absolute file path>"}
    ///            {"cmd":"addClip","clip":{...EditClip}}
    ///            {"cmd":"removeClip","id":"<uuid>"}
    ///            {"cmd":"moveClip","id":"<uuid>","to":<index>}
    ///            {"cmd":"trimClip","id":"<uuid>","start":<s>,"end":<s>}
    ///            {"cmd":"splitClip","id":"<uuid>","at":<source seconds>,"newId":"<uuid>"}
    ///            {"cmd":"rename","name":"..."}
    /// Replies:   {"ok":true,"project":{...Project}} | {"ok":false,"error":"..."}
    @discardableResult
    func call(_ requestJSON: String) -> String
}

enum EngineFactory {
    /// The Rust engine when it opens and answers; the local stand-in
    /// otherwise. The badge in the header reads whichever answered.
    static func make() -> EngineBridge {
        NativeEngine.make() ?? LocalEngine()
    }
}

/// The local stand-in engine: applies edit commands to a Project held in
/// memory and saved to project.json after every change.
final class LocalEngine: EngineBridge {
    let isNativeEngine = false
    private var project: Project

    init() {
        ProjectStore.ensureDirs()
        if let data = try? Data(contentsOf: ProjectStore.projectFile),
           let saved = try? JSONDecoder().decode(Project.self, from: data) {
            project = saved
        } else {
            project = Project()
        }
    }

    func call(_ requestJSON: String) -> String {
        guard let data = requestJSON.data(using: .utf8),
              let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cmd = req["cmd"] as? String else {
            return Self.reply(ok: false, error: "malformed request", project: project)
        }
        switch cmd {
        case "state":
            break
        case "probe":
            // Probing media is the Rust engine's job when it is built
            // with concat-media in; the stand-in declines, and the
            // shell falls back to AVFoundation.
            return Self.reply(ok: false, error: "the local engine cannot probe media", project: project)
        case "rename":
            if let name = req["name"] as? String { project.name = name }
        case "addClip":
            if let clip = Self.decodeClip(req["clip"]) {
                project.clips.append(clip)
            } else {
                return Self.reply(ok: false, error: "bad clip", project: project)
            }
        case "removeClip":
            guard let id = Self.uuid(req["id"]) else {
                return Self.reply(ok: false, error: "bad id", project: project)
            }
            project.clips.removeAll { $0.id == id }
        case "moveClip":
            guard let id = Self.uuid(req["id"]), let to = req["to"] as? Int,
                  let from = project.clips.firstIndex(where: { $0.id == id }) else {
                return Self.reply(ok: false, error: "bad move", project: project)
            }
            let clip = project.clips.remove(at: from)
            project.clips.insert(clip, at: max(0, min(to, project.clips.count)))
        case "trimClip":
            guard let id = Self.uuid(req["id"]),
                  let start = req["start"] as? Double, let end = req["end"] as? Double,
                  let i = project.clips.firstIndex(where: { $0.id == id }) else {
                return Self.reply(ok: false, error: "bad trim", project: project)
            }
            let clip = project.clips[i]
            let s = max(0, min(start, clip.sourceDuration))
            let e = max(s + 0.1, min(end, clip.sourceDuration))
            project.clips[i].trimStart = s
            project.clips[i].trimEnd = e
        case "splitClip":
            guard let id = Self.uuid(req["id"]), let at = req["at"] as? Double,
                  let newId = Self.uuid(req["newId"]),
                  let i = project.clips.firstIndex(where: { $0.id == id }) else {
                return Self.reply(ok: false, error: "bad split", project: project)
            }
            var first = project.clips[i]
            guard at > first.trimStart + 0.05, at < first.trimEnd - 0.05 else {
                return Self.reply(ok: false, error: "split point outside clip", project: project)
            }
            var second = first
            second.id = newId
            second.trimStart = at
            first.trimEnd = at
            project.clips[i] = first
            project.clips.insert(second, at: i + 1)
        default:
            return Self.reply(ok: false, error: "unknown command \(cmd)", project: project)
        }
        save()
        return Self.reply(ok: true, error: nil, project: project)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(project) {
            try? data.write(to: ProjectStore.projectFile, options: .atomic)
        }
    }

    private static func uuid(_ value: Any?) -> UUID? {
        (value as? String).flatMap(UUID.init(uuidString:))
    }

    private static func decodeClip(_ value: Any?) -> EditClip? {
        guard let value, let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(EditClip.self, from: data)
    }

    private static func reply(ok: Bool, error: String?, project: Project) -> String {
        var dict: [String: Any] = ["ok": ok]
        if let error { dict["error"] = error }
        if let data = try? JSONEncoder().encode(project),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            dict["project"] = obj
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let string = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"encode failed\"}"
        }
        return string
    }
}
