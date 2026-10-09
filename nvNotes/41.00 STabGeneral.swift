// MARK: - STabGeneral.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The Settings window's General tab: the notes-folder chooser, the note-appearance switch,
// and the debug logging controls.
//
// The Debug Logging block — the toggle, its caption, and the Reveal/Clear buttons driven
// by the log file's actual existence — is the shared `SettingsLoggingSection` from
// 97.00 SettingsKit.swift, which carries its own `LogFileMonitor`.
//
// Layout: every measure comes from `SettingsMetrics` in 97.00 SettingsKit.swift,
// which is where the kit's own row factory reads them from — so this hand-built tab and
// anything later built with `SettingsRow` sit on ONE grid rather than on two sets of
// identical magic numbers that can drift apart.
//   • outer VStack(alignment: .leading, spacing: .sectionSpacing), .padding(.edgePadding)
//   • each section's body indented by `.checkboxTitleInset` — the width of a checkbox plus
//     its gap, so unchecked-box sections and label-headed sections align on one column
//   • the logging Toggle is NOT indented: its own checkbox occupies that column, and its
//     label VStack lines up with everything else

import AppKit
import SwiftUI

// MARK: - STabGeneral

struct STabGeneral: View, Loggable {
    nonisolated static let logTag = "[STabGeneral]"

    @Environment(NoteStore.self) private var store

    // Each toggle binds straight to its UserDefaults key. `@AppStorage` writes the value
    // itself; the `Preferences` accessors are for the code that READS these settings.
    @AppStorage(Preferences.preferLightBodyKey) private var preferLightBody = false
    @AppStorage(Preferences.recognizeHyperlinksKey) private var recognizeHyperlinks = true
    @AppStorage(Preferences.rememberLastSelectedAtLaunchKey)
    private var rememberLastSelectedAtLaunch = true
    @AppStorage(Preferences.rememberScrollPositionsKey)
    private var rememberScrollPositions = false

    @State private var isChoosingFolder = false

    /// The chosen folder, read from the store — which mirrors it as observable state
    /// precisely so views can follow it — rather than from `Preferences.sourceFolderURL`,
    /// which resolves a bookmark on every read and invalidates nothing when it changes.
    private var sourceFolder: URL? { store.sourceFolderURL }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {

            // ── Notes Folder ─────────────────────────────────────────────────
            // Indented by `checkboxTitleInset` so its label lands on the same column as
            // the Toggle labels below, whose checkboxes occupy the outer margin.
            VStack(alignment: .leading, spacing: SettingsMetrics.rowContentSpacing) {

                // Title and path bar on one line. `firstTextBaseline`, not `center`: the
                // bar is a bordered control and taller than the label.
                HStack(alignment: .firstTextBaseline,
                       spacing: SettingsMetrics.titleControlSpacing) {
                    Text("Store notes at:")
                        .fixedSize(horizontal: true, vertical: false)

                    // Drawn whether or not a folder is chosen; a nil URL is its empty
                    // state. See the PathBarView header.
                    PathBarView(url: sourceFolder, isUnavailable: isFolderMissing)
                }

                // Echoes what the main window's placeholder shows, for someone who opened
                // Settings straight from the alert.
                if isFolderMissing {
                    Label {
                        Text("This folder could not be accessed. Re-add it or select another.")
                            .font(.system(size: NSFont.smallSystemFontSize))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        // Palette rendering so the glyph keeps the native caution coloring:
                        // yellow triangle, black exclamation mark. The two foreground styles
                        // map to the symbol's own layers (mark first, then triangle).
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .yellow)
                    }
                }

                Text("nvNotes reads and writes plain-text (.txt) files directly in this folder.")
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: SettingsMetrics.controlSpacing) {
                    // "Select Folder…" with no folder, "Change…" with one. The two labels
                    // are different widths, so the visible label is drawn in a ZStack
                    // over a hidden copy of the wider title, reserving that width so
                    // "Clear Selection" beside it never shifts.
                    Button {
                        Task { await chooseFolder() }
                    } label: {
                        ZStack {
                            Text("Select Folder…").hidden()
                            Text(sourceFolder == nil ? "Select Folder…" : "Change…")
                        }
                    }
                    .disabled(isChoosingFolder)

                    // Revealing the folder is on the path bar (double-click its name).
                    // Always present, disabled when there is nothing to clear, so the row
                    // does not re-flow when the first folder is chosen. A missing folder
                    // is always clearable — including one whose bookmark no longer
                    // resolves at all, which leaves no URL to show but is still a
                    // remembered selection holding the app in "Folder Unavailable".
                    Button("Clear Selection") {
                        Task { await store.clearSourceFolder() }
                    }
                    .disabled(sourceFolder == nil && !isFolderMissing)

                    Spacer()
                }
                .padding(.top, SettingsMetrics.accessoryTopPadding)
            }
            .settingsCheckboxTitleAligned()

            Divider()

            // ── Note Appearance ──────────────────────────────────────────────
            // Read only at launch, so no note moves when this is toggled; the change shows
            // up the next time the app starts.
            Toggle("Remember the last-selected note across sessions",
                   isOn: $rememberLastSelectedAtLaunch)

            // Read by the editor at the moment a note is left or opened, so the change
            // takes effect at the next selection.
            Toggle("Remember prior scroll positions on a session-local, per-note basis",
                   isOn: $rememberScrollPositions)

            // Both read live by the editor through its own `@AppStorage`, so they take
            // effect on the open note as soon as they are flipped.
            Toggle("Format hyperlinks and make them clickable",
                   isOn: $recognizeHyperlinks)

            Toggle("Always use a light background for notes", isOn: $preferLightBody)

            Divider()

            // ── Debug Logging ────────────────────────────────────────────────
            // The shared block from 97.00 SettingsKit.swift: the toggle, its
            // caption, and the Reveal/Clear buttons gated on the log file's existence,
            // with its own directory monitor. The kit logs the change itself and handles
            // the forced final log line and the logger shutdown when logging is switched
            // off; the `Logger` reads the new value through the same key.
            SettingsLoggingSection(
                loggingEnabledKey: Preferences.loggingEnabledKey,
                title: "Debug logging")
        }
        // Top-leading, so any height the window has beyond the content's goes below the
        // sections rather than around them.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(SettingsMetrics.edgePadding)
    }

    /// Whether the remembered folder is currently unreachable, as opposed to simply
    /// not chosen.
    private var isFolderMissing: Bool { store.sourceFolderState == .missing }

    // MARK: - Folder Selection

    private func chooseFolder() async {
        isChoosingFolder = true
        defer { isChoosingFolder = false }

        guard let chosen = await NotesFolderPanel.present(startingAt: sourceFolder) else { return }
        // Re-picking the same folder is a no-op — UNLESS it is currently missing, which is
        // how a re-created folder or a stale bookmark is recovered.
        if !isFolderMissing,
           chosen.standardizedFileURL == sourceFolder?.standardizedFileURL { return }

        await store.changeSourceFolder(to: chosen)
        Self.log("Notes folder changed to \(chosen.path(percentEncoded: false))")
    }
}
