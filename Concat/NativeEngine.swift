// NativeEngine.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The real engine: upstream's concat-doc document model and its edit
// commands, built as libconcat_ios_engine.a (see engine/ in this repo)
// and reached through the UniFFI-generated bindings in
// Engine/concat_ios_engine.swift. It answers the same EngineBridge
// JSON protocol as LocalEngine, so nothing above the bridge changed.
//
// The badge follows this class, and this class only exists when the
// Rust engine actually opened the project and answered a state call —
// EngineFactory falls back to LocalEngine otherwise.

import Foundation

final class NativeEngine: EngineBridge {
    let isNativeEngine = true
    private let engine: Engine

    private init(engine: Engine) {
        self.engine = engine
    }

    /// Builds the Rust engine over the project folder and proves it
    /// answers: a {"cmd":"state"} round-trip whose reply parses, says
    /// ok, and carries a project. Anything less — the document would
    /// not open, the reply is not the protocol — returns nil, and the
    /// factory falls back rather than trusting a badge.
    static func make() -> NativeEngine? {
        // The flag: set this default to keep the stand-in even when
        // the Rust engine is linked (engine work, A/B checks).
        if UserDefaults.standard.bool(forKey: "ConcatForceLocalEngine") {
            return nil
        }
        ProjectStore.ensureDirs()
        guard let engine = try? Engine(storageDir: ProjectStore.root.path) else {
            return nil
        }
        let candidate = NativeEngine(engine: engine)
        let reply = candidate.call(#"{"cmd":"state"}"#)
        guard let data = reply.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              obj["project"] is [String: Any] else {
            return nil
        }
        candidate.importLocalProjectIfNeeded(stateReply: obj)
        return candidate
    }

    /// One-time hand-over: a project the LocalEngine kept in
    /// project.json, from before the Rust engine was linked, is
    /// replayed into the document — but only while the document is
    /// still empty, so this can never run twice or overwrite an edit
    /// the Rust engine already holds.
    private func importLocalProjectIfNeeded(stateReply: [String: Any]) {
        guard let project = stateReply["project"] as? [String: Any],
              let clips = project["clips"] as? [Any], clips.isEmpty,
              let data = try? Data(contentsOf: ProjectStore.projectFile),
              let saved = try? JSONDecoder().decode(Project.self, from: data),
              !saved.clips.isEmpty else {
            return
        }
        if saved.name != "Untitled" {
            _ = call(requestJSON(["cmd": "rename", "name": saved.name]))
        }
        for clip in saved.clips {
            guard let clipData = try? JSONEncoder().encode(clip),
                  var clipObj = try? JSONSerialization.jsonObject(with: clipData) as? [String: Any]
            else { continue }
            clipObj.removeValue(forKey: "duration")
            _ = call(requestJSON(["cmd": "addClip", "clip": clipObj]))
        }
    }

    private func requestJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    @discardableResult
    func call(_ requestJSON: String) -> String {
        engine.call(request: requestJSON)
    }
}
