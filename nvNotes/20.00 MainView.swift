// MARK: - MainView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The main window's layout, which is fixed and never changes.
//
//   ┌──────────────────────────────────────────────────────────┐
//   │ ● ● ●   [ Search or Create …                           ] │  ← unified titlebar band
//   ╞════════════════════╤═════════════════════════════════════╡
//   │                    │                                     │
//   │   notes list       │        note body                    │
//   │   (sidebarWidth)   │        (flexible)                   │
//   │                    │                                     │
//   ├────────────────────┤                                     │
//   │   status bar       │                                     │
//   └────────────────────┴─────────────────────────────────────┘
//   ◀──────────────────  windowWidth  ─────────────────────────▶
//
// The search field is a custom-view NSToolbarItem in the window's toolbar, with the window in
// `.unified` toolbar style — so the field and the traffic lights share one band and there
// is no second strip below the titlebar. See the header of 21.00 SearchField.swift for why
// that, and not a titlebar accessory or a tinted bar in the content view.
//
// No NavigationSplitView: this layout is never dragged, collapsed, or rearranged, so a
// split view would mean permanently suppressing its defaults (sidebar toggling, the
// automatic toolbar item, column-width persistence, "Hide Sidebar"). A plain HStack with
// one fixed-width child says it directly: sidebar is `Preferences.sidebarWidth`, body
// takes the rest, neither is resizable.
//
// Empty states: the sidebar has none. It shows the notes list unconditionally — an empty
// list still draws its row backgrounds and rubber-bands — so "no folder", "folder
// missing", and "folder with no notes" all just look like an empty list. What the person
// needs TOLD is told once, in the body area, by `PlaceholderView` (90.10).
//
// Geometry: windowWidth, windowHeight, sidebarWidth in 96.00 Preferences.swift.

import AppKit
import SwiftUI

// MARK: - MainView

struct MainView: View {
    @Environment(NoteStore.self) private var store

    /// The system's appearance, so the override below can pass it back through when it is
    /// switched off rather than guess at a value.
    @Environment(\.colorScheme) private var systemColorScheme

    @AppStorage(Preferences.preferLightBodyKey) private var preferLightBody = false

    /// Drives the window-attached "Source Folder Unavailable" alert. Raised from the store's
    /// `missingFolderAlertToken` rather than from `sourceFolderState` directly, so a
    /// folder that is re-added and then disappears a second time alerts again.
    @State private var isShowingMissingFolderAlert = false

    var body: some View {
        HStack(spacing: 0) {

            // ── Notes list, with its status bar docked beneath ───────────────────
            VStack(spacing: 0) {
                NotesListView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // No Divider here: the status bar draws its own 1pt top rule. It is
                // painted in the list's base color, so that line is the only thing
                // separating them. See 22.20 SidebarStatusBar.swift.
                SidebarStatusBar()
            }
            .frame(width: Preferences.sidebarWidth)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            // ── Note body ────────────────────────────────────────────────────────
            NoteEditorView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(NSColor.textBackgroundColor))
                // "Always use a light background for notes" applies to this column only;
                // the list, status bar, and toolbar band keep following the system.
                //
                // Applied HERE, not inside `NoteEditorView`, so it also covers the
                // empty-state placeholder — otherwise the pane would change appearance as
                // notes were opened and closed. The editor's NSTextView is pinned
                // separately by `NoteEditorRepresentable.applyBodyAppearance`.
                .environment(\.colorScheme, preferLightBody ? .light : systemColorScheme)
        }
        .frame(width: Preferences.windowWidth, height: Preferences.windowHeight)
        // Pins the hosting NSWindow to the fixed content size, disables its zoom button,
        // and installs the unified toolbar carrying the search field. Attached as a
        // background so the zero-size probe can never intercept a click.
        .background(MainWindowConfigurator(store: store))
        .task { await store.start() }
        // Catches an external editor that rewrote a note in place rather than atomically —
        // the one change a directory vnode watch cannot observe. See the FolderMonitor
        // header for why that case is rare but worth covering.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refreshAfterActivation() }
        }
        // The launch case cannot come through `onChange`: the folder state is settled in
        // `NoteStore.bootstrap()` before this view is built, so a folder already missing
        // raised its token before anything here could observe it. Checked once on appear.
        .onAppear {
            if store.sourceFolderState == .missing { isShowingMissingFolderAlert = true }
        }
        // Every LATER disappearance, including a second one after the folder is re-added.
        .onChange(of: store.missingFolderAlertToken) { _, _ in
            isShowingMissingFolderAlert = true
        }
        // A SwiftUI alert on macOS is window-modal, attached to this window, without
        // hand-rolling an NSAlert sheet. SwiftUI runs the button's action after the alert
        // dismisses.
        .alert("Source Folder Unavailable", isPresented: $isShowingMissingFolderAlert) {
            Button("Open Settings") {
                // `openSettingsWindow(_:)` opens on the General tab (which holds the folder
                // chooser) and activates the app itself, so there is nothing to set here.
                NSApp.sendAction(#selector(AppDelegate.openSettingsWindow(_:)),
                                 to: nil, from: nil)
            }
            Button("Close", role: .cancel) {}
        } message: {
            Text("Your selected source folder couldn’t be accessed. Re-add it or select a new one in Settings.")
        }
    }
}
