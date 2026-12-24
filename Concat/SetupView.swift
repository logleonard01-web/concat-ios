// SetupView.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The big first-run Setup. First launch it asks one question —
// "do you have 10 mins" — and means it: Yes runs the full setup
// (workspace prep, then the built-in Linux is booted once and its
// shell is probe-tested), No walks straight into the editor and the
// question comes back next launch. Once Setup has completed it never
// appears again, and nothing of the Linux shows anywhere in the app:
// it is background infrastructure, not a screen.

import SwiftUI
import WebKit

struct SetupView: View {
    /// Full setup finished — the app records it and never asks again.
    var onComplete: () -> Void
    /// Quick entry without setup — asked again on the next launch.
    var onSkip: () -> Void

    @StateObject private var linux = LinuxRuntime()
    @State private var phase: Phase = .ask
    @State private var steps: [Step] = Step.fresh
    @State private var failureMessage: String?

    private enum Phase { case ask, running, done, failed }

    private struct Step: Identifiable {
        enum Status { case pending, active, done, failed }
        let id: Int
        let title: String
        var detail: String
        var status: Status = .pending

        static var fresh: [Step] {
            [
                Step(id: 0, title: "Prepare your workspace",
                     detail: "Project folders and the files Concat needs"),
                Step(id: 1, title: "Start the built-in Linux",
                     detail: "Booting the Linux that ships inside the app"),
                Step(id: 2, title: "Check the Linux shell",
                     detail: "Running a test command to prove it works"),
                Step(id: 3, title: "Finish up",
                     detail: "Saving your setup"),
            ]
        }
    }

    var body: some View {
        ZStack {
            // The emulator's web view lives here, full-frame and
            // covered: it has to be in a window for its timers to run
            // at full speed, but it is not a screen the user looks at.
            if phase == .running {
                LinuxHostView(runtime: linux)
                    .ignoresSafeArea()
            }
            Theme.bg.ignoresSafeArea()
            content
        }
        .preferredColorScheme(.dark)
        .onChange(of: linux.bootStage) { stage in
            guard phase == .running else { return }
            switch stage {
            case .promptSeen:
                setStep(1, status: .done)
                setStep(2, status: .active)
            case .ready:
                setStep(2, status: .done)
                setStep(3, status: .active,
                        detail: linux.bootedFromSnapshot
                            ? "Fast-start snapshot already saved — finishing up"
                            : "Saving a fast-start snapshot of the Linux")
                linux.saveSnapshot { ok in
                    finishSetup(snapshotSaved: ok)
                }
            case .failed(let message):
                if steps[1].status == .active { setStep(1, status: .failed) }
                if steps[2].status == .active { setStep(2, status: .failed) }
                failureMessage = message
                phase = .failed
            default:
                break
            }
        }
        .onChange(of: linux.lastBootLine) { line in
            guard phase == .running, steps[1].status == .active, !line.isEmpty else { return }
            steps[1].detail = line
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .ask: askView
        case .running: runningView
        case .done: doneView
        case .failed: failedView
        }
    }

    // MARK: - "do you have 10 mins"

    private var askView: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "wand.and.stars")
                .font(.system(size: 54))
                .foregroundColor(Theme.accent)
            Text("Welcome to Concat")
                .font(.title.bold())
                .foregroundColor(Theme.text)
                .padding(.top, 18)
            Text("do you have 10 mins")
                .font(.largeTitle.bold())
                .foregroundColor(Theme.text)
                .padding(.top, 6)
            Text("Concat sets itself up properly once: it prepares your project workspace and installs the Linux that runs inside the app, then boots it to make sure everything works. It usually takes less than 10 minutes — but it does take a few.")
                .font(.body)
                .foregroundColor(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.top, 14)
            Spacer()
            VStack(spacing: 12) {
                Button {
                    runSetup()
                } label: {
                    Text("Yes — set it up")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Theme.accent)
                        .foregroundColor(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                Button {
                    linux.stop()
                    onSkip()
                } label: {
                    Text("Not now")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Theme.surfaceRaised)
                        .foregroundColor(Theme.text)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                Text("No is fine — you'll land straight in the editor, and we'll ask again next time you open Concat.")
                    .font(.footnote)
                    .foregroundColor(Theme.muted)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 30)
        }
    }

    // MARK: - Running

    private var runningView: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Setting up Concat")
                .font(.title.bold())
                .foregroundColor(Theme.text)
            Text("This only happens once.")
                .foregroundColor(Theme.muted)
                .padding(.top, 4)
            VStack(spacing: 18) {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 14) {
                        stepIcon(step.status)
                            .frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(step.title)
                                .font(.headline)
                                .foregroundColor(step.status == .pending ? Theme.muted : Theme.text)
                            Text(step.detail)
                                .font(.footnote)
                                .foregroundColor(Theme.muted)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                }
            }
            .padding(.top, 34)
            Spacer()
            Text("Keep Concat open while this runs.")
                .font(.footnote)
                .foregroundColor(Theme.muted)
        }
        .padding(28)
    }

    @ViewBuilder
    private func stepIcon(_ status: Step.Status) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle").foregroundColor(Theme.muted)
        case .active:
            ProgressView().tint(Theme.accent)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.accent)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundColor(Theme.danger)
        }
    }

    // MARK: - Done / failed

    private var doneView: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 54))
                .foregroundColor(Theme.accent)
            Text("You're set up")
                .font(.title.bold())
                .foregroundColor(Theme.text)
                .padding(.top, 18)
            Text("Workspace ready, and the built-in Linux booted and answered its test command. You won't see it again — it just works in the background when Concat needs it.")
                .font(.body)
                .foregroundColor(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.top, 12)
            Spacer()
            Button {
                linux.stop()
                onComplete()
            } label: {
                Text("Start editing")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Theme.accent)
                    .foregroundColor(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 30)
        }
    }

    private var failedView: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 54))
                .foregroundColor(Theme.danger)
            Text("Setup didn't finish")
                .font(.title.bold())
                .foregroundColor(Theme.text)
                .padding(.top, 18)
            Text(failureMessage ?? "Something went wrong during setup.")
                .font(.body)
                .foregroundColor(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.top, 12)
            Spacer()
            VStack(spacing: 12) {
                Button {
                    runSetup()
                } label: {
                    Text("Try setup again")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Theme.accent)
                        .foregroundColor(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                Button {
                    linux.stop()
                    onSkip()
                } label: {
                    Text("Skip for now")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Theme.surfaceRaised)
                        .foregroundColor(Theme.text)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 30)
        }
    }

    // MARK: - The setup itself

    private func setStep(_ index: Int, status: Step.Status, detail: String? = nil) {
        steps[index].status = status
        if let detail { steps[index].detail = detail }
    }

    private func runSetup() {
        steps = Step.fresh
        failureMessage = nil
        phase = .running

        // Step 1: real workspace prep + a real check that the Linux
        // files are bundled and complete.
        setStep(0, status: .active)
        ProjectStore.ensureDirs()
        let check = LinuxBundle.verify()
        guard check.ok else {
            setStep(0, status: .failed,
                    detail: "Missing from the app: \(check.missing.joined(separator: ", "))")
            failureMessage = "The Linux files are incomplete in this build of the app."
            phase = .failed
            return
        }
        let mb = Double(check.totalBytes) / 1_048_576
        setStep(0, status: .done,
                detail: String(format: "Folders ready · Linux files verified (%.1f MB)", mb))

        // Steps 2–3 are driven by the emulator's real boot progress
        // via onChange(of: linux.bootStage).
        setStep(1, status: .active)
        linux.start()
    }

    private func finishSetup(snapshotSaved: Bool) {
        // Step 4: leave a record of what was set up, then finish. The
        // snapshot outcome is recorded but never blocks completion —
        // it is a fast-start optimisation, not a requirement.
        let check = LinuxBundle.verify()
        let record: [String: Any] = [
            "completedAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            "linuxImage": "buildroot-bzimage68.bin — Buildroot, Linux 6.8.12 (i686)",
            "linuxBytes": check.totalBytes,
            "linuxBootedFromSnapshot": linux.bootedFromSnapshot,
            "linuxSnapshotSaved": snapshotSaved,
            "linuxSnapshotBytes": LinuxStateStore.savedStateBytes,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: ProjectStore.root.appendingPathComponent("setup-info.json"))
        }
        setStep(3, status: .done)
        phase = .done
    }
}

/// Hosts the emulator's web view so it sits in the window (its timers
/// run at full speed) underneath Setup's own opaque UI.
private struct LinuxHostView: UIViewRepresentable {
    let runtime: LinuxRuntime

    func makeUIView(context: Context) -> WKWebView { runtime.makeWebView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
