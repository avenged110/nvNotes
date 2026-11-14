// MARK: - SidebarStatusBar.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The one-line count readout docked beneath the notes list.
//
// A SIBLING of the list's scroll view in the sidebar's VStack, not an overlay: an overlay
// would permanently half-cover the last row. As a sibling it takes its own height and the
// scroll content ends cleanly above it.
//
// The count is of NOTES IN THE FOLDER — every note file the scan found — not the visible
// rows: a search narrows the list without changing how many notes exist. Live updates
// come from `allNotes` being observable and republished by every scan.
//
// Color: the bar is painted in the notes list's own base color
// (`alternatingContentBackgroundColors[0]`), so the sidebar reads as one surface top to
// bottom. The separation is then carried entirely by a 1pt rule along the bar's top edge,
// which belongs to the bar so color and line are defined together.

import SwiftUI

// MARK: - SidebarStatusBar

struct SidebarStatusBar: View {
    @Environment(NoteStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(NSColor.separatorColor))
                .frame(height: Preferences.statusBarDividerHeight)

            Text(displayText)
                .font(.system(size: Preferences.statusBarFontSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                // Lifted off dead center; see `Preferences.bottomBarContentLift`.
                .offset(y: -Preferences.bottomBarContentLift)
        }
        .frame(height: Preferences.statusBarHeight + Preferences.statusBarDividerHeight)
        .background(Color(NSColor.alternatingContentBackgroundColors[0]))
        // Announced as one figure rather than as a bare number.
        .accessibilityLabel(displayText.isEmpty ? "No notes folder" : displayText)
    }

    /// Empty when there is no library to count: the bar keeps its height, but "0 notes"
    /// would be untrue for a folder that is missing or was never chosen.
    private var displayText: String {
        guard store.sourceFolderState == .ready else { return "" }
        let count = store.allNotes.count
        return "\(count) \(count == 1 ? "note" : "notes")"
    }
}
