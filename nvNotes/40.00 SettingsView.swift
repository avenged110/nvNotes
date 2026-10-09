// MARK: - SettingsView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// nvNotes' Settings window, expressed as a configuration for the shared
// `SettingsWindowController` in 97.00 SettingsKit.swift.
//
// The window itself — the hand-built NSWindow, the focus sink, the content sizing, the
// teardown on close — now lives in the shared kit. What remains here is the part that is
// nvNotes': its title, its width, and its one tab.
//
// Not a SwiftUI `Settings` scene
// ──────────────────────────────
// A `Settings` scene takes its window title from the selected tab's `tabItem` label, with
// no public API to opt out — the title is reassigned on every tab change. Built through
// the kit instead, the title is set once to "nvNotes Settings" and never touched again.
//
// No tab bar: a toolbar tab bar with one item costs a band of window height for an icon
// that is already selected. With only General left (About moved to the system panel),
// `tabBar: .hidden` hosts the content directly. To add a second group of settings, drop
// that argument and add another `.swiftUI` tab.
//
// 10.00 nvNotesApp.swift restores the "Settings…" menu item at the `.appSettings` anchor.

import AppKit
import SwiftUI

// MARK: - Settings Window Factory

enum NotesSettingsWindow {

    /// Identifier of the one tab, for `open(tab:)` should a second tab ever be added.
    static let generalTabID = "general"

    /// Builds the controller for nvNotes' Settings window.
    ///
    /// The store is injected explicitly at the root of the hosted view because a hosting
    /// controller starts a fresh SwiftUI environment, and `STabGeneral` reads the
    /// `NoteStore` from it.
    ///
    /// `placement: .centered` keeps AppKit's own `center()` placement, which is where this
    /// window has always opened. `tabBar: .hidden` is the single-tab shape described above.
    @MainActor
    static func makeController(store: NoteStore) -> SettingsWindowController {
        SettingsWindowController(.init(
            title: "nvNotes Settings",
            // The content area, below the titlebar AppKit adds on top: a fixed width, and
            // whatever height the General tab measures at it — so a row added to the tab
            // moves the bottom edge instead of a constant in Preferences.
            sizing: .fitToContent(width: Preferences.settingsWindowWidth),
            tabs: [
                .swiftUI(id: generalTabID, title: "General") {
                    STabGeneral().environment(store)
                }
            ],
            tabBar: .hidden,
            placement: .centered))
    }
}
