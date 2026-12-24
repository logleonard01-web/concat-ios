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
        guard let url = urlSchemeTask.request.url,
              let folder = LinuxBundle.folderURL else {
            urlSchemeTask.didFailWithError(NSError(domain: "LinuxScheme", code: 404))
            return
        }
        let file = folder.appendingPathComponent(url.lastPathComponent)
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

    private var webView: WKWebView?
    private var bootTimeout: DispatchWorkItem?
    private var serialText = ""
    private var commandCompletions: [String: (String?) -> Void] = [:]
    private var commandTimeouts: [String: DispatchWorkItem] = [:]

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

    /// Loads the host page, which starts the emulator. Boot completes
    /// (stage .ready) only when the shell probe round-trips; after
    /// 180 seconds the stage is .failed instead.
    func start() {
        guard bootStage == .idle || isFailed else { return }
        serialText = ""
        lastBootLine = ""
        bootStage = .starting
        let view = makeWebView()
        view.load(URLRequest(url: URL(string: "\(LinuxSchemeHandler.scheme)://app/index.html")!))
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.bootStage != .ready else { return }
            self.bootStage = .failed("Linux did not reach a shell in time.")
        }
        bootTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: timeout)
    }

    private var isFailed: Bool {
        if case .failed = bootStage { return true }
        return false
    }

    /// Stops the emulator and releases the web view.
    func stop() {
        bootTimeout?.cancel()
        bootTimeout = nil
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
            switch type {
            case "serial":
                if let text = body["text"] as? String { self.handleSerial(text) }
            case "prompt":
                if self.bootStage == .starting { self.bootStage = .promptSeen }
            case "ready":
                self.bootTimeout?.cancel()
                self.bootStage = .ready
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
