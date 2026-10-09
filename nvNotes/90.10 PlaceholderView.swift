// MARK: - PlaceholderView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The single, standardized empty-state placeholder used everywhere nvNotes has nothing to
// show. Every placeholder in the app is built from this type; none of them draw their own
// glyph, title, or description.
//
// Anatomy
// ───────
//   ┌───────────────────────────┐  ▲                     ▲
//   │           ◇               │  │ glyphBandHeight     │
//   │         (glyph)           │  ▼                     │
//   │        Title Text         │  ▲ titleBandHeight     │ placeholderHeight
//   │   Optional description,   │  ▲                     │
//   │   up to two lines.        │  ▼ descriptionBand     │
//   │                           │  ▲ actionBandHeight    ▼
//   └───────────────────────────┘
//   ◀───── placeholderWidth ────▶
//
// Every band has a FIXED height from Preferences, so the glyph, title, and description
// occupy the same pixels in every state and switching between placeholders (on a folder
// change) does not shuffle the block. The bottom band is empty space reserved for a row
// of buttons, which no placeholder currently carries; it keeps the block seated where
// it has always been rather than centered a half-band lower.
//
// The box is centered in whatever it is placed in.

import SwiftUI

// MARK: - PlaceholderView

struct PlaceholderView: View {

    /// SF Symbol name. Always rendered hierarchically — see `body`.
    let systemImage: String
    let title: String
    var description: String? = nil

    var body: some View {
        VStack(spacing: 0) {

            // ── Glyph ────────────────────────────────────────────────────────────
            Image(systemName: systemImage)
                // Hierarchical rendering gives the badged folder and note symbols their
                // two-tone treatment; monochrome loses the badge at this size.
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: Preferences.placeholderGlyphSize, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(height: Preferences.placeholderGlyphBandHeight)

            // ── Title ────────────────────────────────────────────────────────────
            Text(title)
                .font(.system(size: Preferences.placeholderTitleFontSize, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: Preferences.placeholderTitleBandHeight)

            // ── Description ──────────────────────────────────────────────────────
            // The band is reserved whether or not there is text in it, so a placeholder
            // without a description still positions its action row identically.
            // `description ?? ""` rather than an `if let`, so the band always holds a Text
            // of the same font: an EMPTY branch has no baseline of its own, and SwiftUI was
            // free to lay the band out fractionally differently from one that had text in
            // it. Passing the empty string keeps one view, one metric, in every state.
            Text(description ?? "")
                .font(.system(size: Preferences.placeholderDescriptionFontSize))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(Preferences.placeholderDescriptionLineCount)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .frame(height: Preferences.placeholderDescriptionBandHeight, alignment: .top)

            // ── Reserved action band ─────────────────────────────────────────────
            Color.clear
                .frame(height: Preferences.placeholderActionBandHeight)
        }
        .frame(width: Preferences.placeholderWidth,
               height: Preferences.placeholderHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The whole block is decorative; VoiceOver should read it as one statement rather
        // than as a symbol followed by two disconnected strings.
        .accessibilityElement(children: .combine)
    }
}
