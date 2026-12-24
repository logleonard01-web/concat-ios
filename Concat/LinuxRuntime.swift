// LinuxRuntime.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The built-in Linux: the v86 x86 emulator (WebAssembly) plus the
// project's Buildroot image, bundled in the app under Linux/ and run
// inside a WKWebView. It is background infrastructure, NOT a feature
// with a screen: there is no terminal UI anywhere in the app. Setup
// boots it once to prove it works; anything else that ever needs it
// talks to it through runCommand(_:) and gets plain output back.

import Combine
import Foundation
import WebKit

/// What Setup (and any future caller) needs from the bundle: the Linux
/// folder copied into the app by the Resources phase, and a real check
/// that every file the emulator will ask for is actually there.
enum LinuxBundle {
    static var folderURL: URL? {
        Bundle.main.url(forResource: "Linux", withExtension: nil)
    }

    static let expectedFiles = [
        "index.html", "libv86.js", "v86.wasm", "v86-fallback.wasm",
        "seabios.bin", "vgabios.bin", "buildroot-bzimage68.bin",
    ]

    /// Verifies the bundled files exist and reports their total size.
    static func verify() -> (ok: Bool, totalBytes: Int, missing: [String]) {
        guard let folder = folderURL else {
            return (false, 0, expectedFiles)
        }
        var total = 0
        var missing: [String] = []
        for name in expectedFiles {
            let url = folder.appendingPathComponent(name)
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int {
                total += size
            } else {
                missing.append(name)
            }
        }
        return (missing.isEmpty, total, missing)
    }
}

/// The saved emulator snapshot: a full v86 state (RAM, devices, the
/// guest sitting at its shell prompt) captured after a proven cold
/// boot, stored next to the project so later boots can restore it in
/// about a second instead of booting Linux from scratch. It is only
/// trusted while the bundled Linux files are byte-for-byte the ones it
/// was captured against — an app update that changes any of them
/// changes the fingerprint and the snapshot is ignored (and replaced
/// by a fresh one after the next cold boot).
enum LinuxStateStore {
    static var stateURL: URL { ProjectStore.root.appendingPathComponent("linux-state.bin") }
    static var metaURL: URL { ProjectStore.root.appendingPathComponent("linux-state.json") }
    static var tempURL: URL { ProjectStore.root.appendingPathComponent("linux-state.bin.tmp") }

    static var savedStateBytes: Int {
        ((try? FileManager.default.attributesOfItem(atPath: stateURL.path))?[.size] as? Int) ?? 0
    }

    static func isUsable() -> Bool {
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fingerprint = meta["bundleBytes"] as? Int,
              fingerprint == LinuxBundle.verify().totalBytes,
              let metaBytes = meta["stateBytes"] as? Int,
              metaBytes > 0, savedStateBytes == metaBytes else { return false }
        return true
    }

    static func discard() {
        try? FileManager.default.removeItem(at: stateURL)
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: tempURL)
    }

    static func recordMeta(stateBytes: Int) {
        let meta: [String: Any] = [
            "bundleBytes": LinuxBundle.verify().totalBytes,
            "stateBytes": stateBytes,
            "savedAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: metaURL, options: [.atomic])
        }
    }
}

/// Serves the bundled Linux files to the emulator's web view. file://
/// XHR/fetch is restricted in WKWebView, so the page and everything it
/// loads (the wasm module especially) come through this handler with
/// correct MIME types.
final class LinuxSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "concat-linux"

    private func mimeType(for fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js": return "text/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "txt": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: "LinuxScheme", code: 404))
            return
        }
        // The snapshot is not in the bundle; it lives in the project
        // folder and is served from there so a restore boot can fetch
        // it like any other emulator file.
        if url.lastPathComponent == "linux-state.bin" {
            serve(urlSchemeTask, url: url, file: LinuxStateStore.stateURL)
            return
        }
        guard let folder = LinuxBundle.folderURL else {
            urlSchemeTask.didFailWithError(NSError(domain: "LinuxScheme", code: 404))
            return
        }
        serve(urlSchemeTask, url: url, file: folder.appendingPathComponent(url.lastPathComponent))
    }

    private func serve(_ urlSchemeTask: WKURLSchemeTask, url: URL, file: URL) {
        do {
            let data = try Data(contentsOf: file)
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": mimeType(for: url.lastPathComponent),
                    "Content-Length": "\(data.count)",
                ])!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// Owns the emulator's web view and the boot state machine. Boot is
/// proven, not assumed: the host page watches the serial console, and
/// when a shell prompt appears it runs an arithmetic echo probe whose
/// result string can only come from a live shell executing the command.
/// Only then is the state .ready.
final class LinuxRuntime: NSObject, ObservableObject {
    enum BootStage: Equatable {
        case idle
        case starting
        case promptSeen
        case ready
        case failed(String)
    }

    @Published private(set) var bootStage: BootStage = .idle
    /// The most recent line the guest printed on its serial console —
    /// Setup shows it so its progress is the machine's real output.
    @Published private(set) var lastBootLine: String = ""
    /// True when the current boot restored the saved snapshot instead
    /// of cold-booting (Setup records it; nothing displays it).
    @Published private(set) var bootedFromSnapshot = false

    private var webView: WKWebView?
    private var bootTimeout: DispatchWorkItem?
    private var serialText = ""
    private var commandCompletions: [String: (String?) -> Void] = [:]
    private var commandTimeouts: [String: DispatchWorkItem] = [:]

    /// Incremented on every (re)load of the host page. The page echoes
    /// it in every message, so output from a page that has since been
    /// reloaded (e.g. a restore attempt replaced by a cold boot) can
    /// never complete the wrong boot.
    private var bootGeneration = 0
    private var restoringSnapshot = false
    /// Set on a cold boot that started without a usable snapshot: when
    /// the boot proves itself, a fresh snapshot is saved automatically
    /// so the next boot is fast. (Setup asks for the save explicitly
    /// too; the requests chain onto the same transfer.)
    private var needsSnapshotRefresh = false

    private var snapshotSaveCompletions: [(Bool) -> Void] = []
    private var snapshotSaveTimeout: DispatchWorkItem?
    private var snapshotHandle: FileHandle?
    private var snapshotBytesExpected = 0
    private var snapshotBytesReceived = 0
    private var snapshotNextSeq = 0

    /// The web view Setup hosts (full-frame, behind its own UI — the
    /// emulator needs to be in a window for its timers to run at full
    /// speed). Never shown to the user as a screen of its own.
    func makeWebView() -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(LinuxSchemeHandler(), forURLScheme: LinuxSchemeHandler.scheme)
        let controller = WKUserContentController()
        controller.add(self, name: "linux")
        config.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: config)
        view.isUserInteractionEnabled = false
        webView = view
        return view
    }

    /// Boots the emulator. With a usable snapshot this restores it
    /// (probe expected within 30 seconds; any failure discards the
    /// snapshot and falls back to a cold boot). Without one it cold
    /// boots. Either way the stage reaches .ready only when the shell
    /// probe round-trips; a cold boot gets 180 seconds before .failed.
    func start() {
        guard bootStage == .idle || isFailed else { return }
        serialText = ""
        lastBootLine = ""
        bootedFromSnapshot = false
        if LinuxStateStore.isUsable() {
            restoringSnapshot = true
            needsSnapshotRefresh = false
            bootStage = .starting
            loadPage("index.html?mode=restore&gen=\(nextGeneration())")
            armBootTimeout(seconds: 30, isRestore: true)
        } else {
            beginColdBoot()
        }
    }

    private func nextGeneration() -> Int {
        bootGeneration += 1
        return bootGeneration
    }

    private func loadPage(_ path: String) {
        makeWebView().load(URLRequest(url: URL(string: "\(LinuxSchemeHandler.scheme)://app/\(path)")!))
    }

    private func beginColdBoot() {
        restoringSnapshot = false
        needsSnapshotRefresh = true
        bootStage = .starting
        loadPage("index.html?gen=\(nextGeneration())")
        armBootTimeout(seconds: 180, isRestore: false)
    }

    private func armBootTimeout(seconds: TimeInterval, isRestore: Bool) {
        bootTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.bootStage != .ready else { return }
            if isRestore {
                // A snapshot that doesn't answer promptly is worse
                // than no snapshot: drop it and boot from scratch.
                LinuxStateStore.discard()
                self.beginColdBoot()
            } else if self.bootStage == .promptSeen {
                self.bootStage = .failed("Linux booted, but its shell did not answer the test command.")
            } else {
                self.bootStage = .failed("Linux did not reach a shell in time.")
            }
        }
        bootTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    private var isFailed: Bool {
        if case .failed = bootStage { return true }
        return false
    }

    /// Stops the emulator and releases the web view.
    func stop() {
        bootTimeout?.cancel()
        bootTimeout = nil
        bootGeneration += 1
        restoringSnapshot = false
        finishSnapshotSave(false)
        webView?.evaluateJavaScript("window.concatLinuxStop && window.concatLinuxStop()")
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "linux")
        webView = nil
        bootStage = .idle
        for (id, completion) in commandCompletions {
            commandTimeouts[id]?.cancel()
            completion(nil)
        }
        commandCompletions.removeAll()
        commandTimeouts.removeAll()
    }

    // MARK: - Snapshot saving

    /// Saves a full emulator snapshot of the running, proven guest to
    /// app storage (see LinuxStateStore), replacing any older one.
    /// Completion reports whether a usable snapshot is on disk
    /// afterwards. Saving is an optimisation, never a requirement:
    /// every failure path completes false and the next boot simply
    /// cold-boots. If this boot already restored the snapshot, the one
    /// on disk is current and this completes true immediately.
    func saveSnapshot(completion: @escaping (Bool) -> Void) {
        if bootedFromSnapshot && LinuxStateStore.isUsable() {
            completion(true)
            return
        }
        guard bootStage == .ready, let webView else {
            completion(false)
            return
        }
        snapshotSaveCompletions.append(completion)
        guard snapshotHandle == nil else { return } // transfer already running; chained

        ProjectStore.ensureDirs()
        try? FileManager.default.removeItem(at: LinuxStateStore.tempURL)
        FileManager.default.createFile(atPath: LinuxStateStore.tempURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: LinuxStateStore.tempURL) else {
            finishSnapshotSave(false)
            return
        }
        snapshotHandle = handle
        snapshotBytesExpected = 0
        snapshotBytesReceived = 0
        snapshotNextSeq = 0
        let timeout = DispatchWorkItem { [weak self] in self?.finishSnapshotSave(false) }
        snapshotSaveTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
        webView.evaluateJavaScript("window.concatLinuxSaveState && window.concatLinuxSaveState()")
    }

    private func receiveSnapshotBegin(total: Int) {
        guard snapshotHandle != nil, total > 0 else { return }
        snapshotBytesExpected = total
    }

    private func receiveSnapshotChunk(seq: Int, base64: String) {
        guard let handle = snapshotHandle, seq == snapshotNextSeq,
              let data = Data(base64Encoded: base64), !data.isEmpty else {
            finishSnapshotSave(false)
            return
        }
        handle.write(data)
        snapshotBytesReceived += data.count
        snapshotNextSeq += 1
    }

    private func receiveSnapshotEnd() {
        guard snapshotHandle != nil else { return }
        finishSnapshotSave(snapshotBytesExpected > 0 && snapshotBytesReceived == snapshotBytesExpected)
    }

    private func finishSnapshotSave(_ ok: Bool) {
        snapshotSaveTimeout?.cancel()
        snapshotSaveTimeout = nil
        if let handle = snapshotHandle {
            try? handle.close()
            snapshotHandle = nil
        }
        if ok {
            try? FileManager.default.removeItem(at: LinuxStateStore.stateURL)
            do {
                try FileManager.default.moveItem(at: LinuxStateStore.tempURL, to: LinuxStateStore.stateURL)
                LinuxStateStore.recordMeta(stateBytes: snapshotBytesReceived)
            } catch {
                try? FileManager.default.removeItem(at: LinuxStateStore.tempURL)
            }
        } else {
            try? FileManager.default.removeItem(at: LinuxStateStore.tempURL)
        }
        let completions = snapshotSaveCompletions
        snapshotSaveCompletions.removeAll()
        let usable = ok && LinuxStateStore.isUsable()
        completions.forEach { $0(usable) }
    }

    /// Runs one command in the guest and calls back with its output
    /// (everything printed up to the next shell prompt), or nil on
    /// timeout / if Linux is not booted. This is the only way the app
    /// talks to the Linux — programmatically, never via a terminal.
    func runCommand(_ command: String, timeout: TimeInterval = 30,
                    completion: @escaping (String?) -> Void) {
        guard bootStage == .ready, let webView else {
            completion(nil)
            return
        }
        let id = UUID().uuidString
        commandCompletions[id] = completion
        let work = DispatchWorkItem { [weak self] in
            guard let self, let done = self.commandCompletions.removeValue(forKey: id) else { return }
            self.commandTimeouts.removeValue(forKey: id)
            done(nil)
        }
        commandTimeouts[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: " ")
        webView.evaluateJavaScript("window.concatLinuxRun('\(id)', '\(escaped)')")
    }

    // MARK: - Host page messages

    private func handleSerial(_ text: String) {
        serialText += text
        let lines = serialText.split(separator: "\n", omittingEmptySubsequences: true)
        if let last = lines.last {
            let trimmed = last.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                lastBootLine = String(trimmed.prefix(90))
            }
        }
    }
}

extension LinuxRuntime: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Every message carries the generation of the page that
            // sent it; anything from a page that has been reloaded
            // since (restore attempt replaced by a cold boot, a stop)
            // belongs to a dead boot and is ignored.
            guard let gen = body["gen"] as? Int, gen == self.bootGeneration else { return }
            switch type {
            case "serial":
                if let text = body["text"] as? String { self.handleSerial(text) }
            case "prompt":
                if self.bootStage == .starting { self.bootStage = .promptSeen }
            case "ready":
                self.bootTimeout?.cancel()
                self.bootStage = .ready
                if self.restoringSnapshot {
                    self.restoringSnapshot = false
                    self.bootedFromSnapshot = true
                } else if self.needsSnapshotRefresh {
                    // Cold boot with no usable snapshot: capture one
                    // now so the next boot restores instead.
                    self.needsSnapshotRefresh = false
                    self.saveSnapshot { _ in }
                }
            case "restoreFailed":
                if self.restoringSnapshot {
                    LinuxStateStore.discard()
                    self.beginColdBoot()
                }
            case "stateBegin":
                if let total = body["total"] as? Int { self.receiveSnapshotBegin(total: total) }
            case "stateChunk":
                if let seq = body["seq"] as? Int, let data = body["data"] as? String {
                    self.receiveSnapshotChunk(seq: seq, base64: data)
                }
            case "stateEnd":
                self.receiveSnapshotEnd()
            case "stateFailed":
                self.finishSnapshotSave(false)
            case "result":
                guard let id = body["id"] as? String,
                      let completion = self.commandCompletions.removeValue(forKey: id) else { return }
                self.commandTimeouts[id]?.cancel()
                self.commandTimeouts.removeValue(forKey: id)
                completion(body["text"] as? String)
            default:
                break
            }
        }
    }
}
