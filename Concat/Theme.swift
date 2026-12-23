// Theme.swift — Concat for iOS
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The phone editor's look, following upstream's mobile design notes:
// the desktop's dark theme with the lime accent; preview on top,
// timeline below, tools along the bottom.

import SwiftUI

enum Theme {
    static let bg = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let surface = Color(red: 0.10, green: 0.10, blue: 0.12)
    static let surfaceRaised = Color(red: 0.15, green: 0.15, blue: 0.18)
    static let hairline = Color(white: 1, opacity: 0.08)
    static let text = Color(white: 0.93)
    static let muted = Color(white: 0.55)
    /// Concat's lime accent.
    static let accent = Color(red: 0.66, green: 0.92, blue: 0.10)
    static let danger = Color(red: 0.96, green: 0.36, blue: 0.36)
}
