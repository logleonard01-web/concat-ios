// ConcatApp.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later

import SwiftUI

@main
struct ConcatApp: App {
    /// Set once the big first-run Setup has completed; Setup never
    /// appears again afterwards.
    @AppStorage("concat.didCompleteSetup") private var didCompleteSetup = false
    /// "Not now" on the setup question: into the editor for this
    /// launch only — the question returns on the next launch.
    @State private var enteredWithoutSetup = false

    var body: some Scene {
        WindowGroup {
            if didCompleteSetup || enteredWithoutSetup {
                ContentView()
            } else {
                SetupView(
                    onComplete: { didCompleteSetup = true },
                    onSkip: { enteredWithoutSetup = true })
            }
        }
    }
}
