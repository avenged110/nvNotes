// MARK: - Preferences.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The single place to read/write UserDefaults-backed settings, and to declare every
// tunable layout dimension in the app.

import AppKit
import Foundation
import SwiftUI

struct Preferences: Loggable {
    nonisolated static let logTag = "[Preferences]"

    // `.standard` is internally thread-safe for standard read/write. Accessors are called
    // from @MainActor contexts (plus LoggerCore reading `loggingEnabled`), so this is
    // computed rather than stored: there is no shared static state to isolate, which
    // satisfies strict concurrency and strict memory safety without pinning it to one actor.
    private static var defaults: UserDefaults { .standard }

    // MARK: - Window Geometry
    //
    // ┌─────────────────────────────────────────────────────┐
    // │ ● ● ●   [ Search or Create …                      ] │  ← unified titlebar+toolbar
    // ╞══════════════════╤══════════════════════════════════╡  ▲
    // │                  │                                  │  │
    // │  notes list      │   note body                      │  │ windowHeight
    // │  (sidebarWidth)  │   (flexible — takes the rest)    │  │  (CONTENT height)
    // ├──────────────────┤                                  │  │
    // │  status bar      │                                  │  │
    // └──────────────────┴──────────────────────────────────┘  ▼
    // ◀──────────────────  windowWidth  ─────────────────────▶
    //
    // The search field is a toolbar item in the unified titlebar band ABOVE the content
    // area, so `windowWidth`/`windowHeight` describe the content view exactly and the band
    // adds its own height on top.
    //
    // The window is fixed-size: these are applied as both min and max CONTENT size and the
    // `.resizable` mask is cleared (see MainWindowConfigurator). Adjust these two numbers
    // to resize the app.
    static let windowWidth: CGFloat = 940
    static let windowHeight: CGFloat = 620

    /// Width of the notes list. The body area absorbs whatever remains, so it does NOT
    /// track `windowWidth` — the list holds a title, a date, and two preview lines, none
    /// of which want more room.
    static let sidebarWidth: CGFloat = 322

    // Horizontal insets of the search field within the unified titlebar band. MEASURED
    // values: `NSToolbar` moves an over-wide item into the overflow menu rather than
    // shrinking it, so the field's width has to be computed to fit from these two numbers.
    //
    //   • leading — the traffic lights end at ~78pt; 90 clears them with AppKit's usual
    //     ~12pt gap before a first toolbar item.
    //   • trailing — the toolbar's right-hand margin; 15 reads balanced against the
    //     leading gap.
    //
    // Reducing `windowWidth` far enough makes the field vanish into overflow rather than
    // become cramped — AppKit's behavior, not a bug here.
    static let toolbarLeadingInset: CGFloat = 90
    static let toolbarTrailingInset: CGFloat = 15

    /// Width of the search field in the titlebar band: everything left over after the
    /// traffic lights and the toolbar's trailing margin.
    static let searchFieldWidth: CGFloat =
        windowWidth - toolbarLeadingInset - toolbarTrailingInset

    /// Point size of the text in the unified search field.
    static let searchFieldFontSize: CGFloat = 13

    /// Horizontal breathing room on each side of the note body text.
    static let bodyHorizontalInset: CGFloat = 15

    /// Vertical inset applied above the first line and below the last line of note body text.
    static let bodyVerticalInset: CGFloat = 14

    // MARK: - Settings Window
    //
    // The Settings window is hand-built (see 40.00 SettingsView.swift), so its width is
    // stated here. The CONTENT width, below the titlebar AppKit adds; the height is not a
    // constant — the kit measures the General tab at this width when the window is built.

    static let settingsWindowWidth: CGFloat = 500

    // MARK: - Notes List Row Metrics
    //
    // A row is two stacked bands:
    //   • title row   — bolded title (leading) + last-modified date (trailing)
    //   • preview     — two lines of leading note content, tail-truncated
    //
    // The row height is DERIVED from these parts (see `rowHeight`), so retuning a font or
    // padding cannot leave it out of agreement with the view's frame. The list's scroll
    // math is pure arithmetic over that constant (see NotesListView).
    static let rowTitleFontSize: CGFloat = 12
    static let rowDateFontSize: CGFloat = 10
    static let rowPreviewFontSize: CGFloat = 11

    /// Number of preview lines beneath the title.
    static let rowPreviewLineCount: Int = 2

    static let rowHorizontalPadding: CGFloat = 10
    static let rowVerticalPadding: CGFloat = 6
    /// Gap between the title and preview bands. Must exceed `rowTitleEditBezelPadding`, or
    /// the rename field's bezel would graze the first preview line.
    static let rowTitleToPreviewSpacing: CGFloat = 4

    /// How far the inline rename field extends BEYOND the title text on every side.
    ///
    /// The title label and the rename field are the same NSTextField, and its cell insets
    /// the text by this amount in both states (see `NoteTitleFieldCell`), so the field's
    /// frame is laid out this much larger and the text does not move when the box appears.
    /// Must stay smaller than `rowHorizontalPadding` and `rowVerticalPadding`.
    static let rowTitleEditBezelPadding: CGFloat = 3

    /// Line height for preview text, and the height budgeted for the title band. Computed
    /// from the fonts above so a font-size change carries through to the row height.
    static let rowTitleLineHeight: CGFloat = ceil(NSFont.boldSystemFont(ofSize: rowTitleFontSize).boundingRectForFont.height)
    static let rowPreviewLineHeight: CGFloat = ceil(NSFont.systemFont(ofSize: rowPreviewFontSize).boundingRectForFont.height)

    /// The single source of truth for the list's row height.
    static let rowHeight: CGFloat =
        rowVerticalPadding * 2
        + rowTitleLineHeight
        + rowTitleToPreviewSpacing
        + rowPreviewLineHeight * CGFloat(rowPreviewLineCount)

    // MARK: - Note Body Typography
    /// Point size for the note body.
    static let bodyFontSize: CGFloat = 13

    /// The smallest and largest size View ▸ Make Text Smaller and Bigger reach.
    static let noteTextSizeRange: ClosedRange<CGFloat> = 9...36

    /// The size the note body is shown at — View ▸ Make Text Bigger / Normal Size / Smaller —
    /// one setting for every note. `bodyFontSize` is its default, and stays the
    /// size printing uses: a note enlarged for reading does not print enlarged.
    ///
    /// The editor and the static Markdown view read it through `@AppStorage` on
    /// `noteTextSizeKey`, so a change reaches the open note at once. A stored value out of
    /// range (a hand-edited default) is clamped rather than obeyed.
    static var noteTextSize: CGFloat {
        clampedNoteTextSize(defaults.double(forKey: Keys.noteTextSize))
    }

    static func clampedNoteTextSize(_ size: Double) -> CGFloat {
        guard size.isFinite, size > 0 else { return bodyFontSize }
        return min(max(CGFloat(size.rounded()), noteTextSizeRange.lowerBound), noteTextSizeRange.upperBound)
    }

    /// Steps the note text size by `points`, within `noteTextSizeRange`.
    static func adjustNoteTextSize(by points: CGFloat) {
        ensureDefaultsRegistered()
        setIfChanged(Double(clampedNoteTextSize(Double(noteTextSize + points))), forKey: Keys.noteTextSize)
    }

    /// View ▸ Make Text Normal Size.
    static func resetNoteTextSize() {
        ensureDefaultsRegistered()
        setIfChanged(Double(bodyFontSize), forKey: Keys.noteTextSize)
    }

    /// Spacing between tab stops in the note body, in points.
    ///
    /// 28pt is the platform's tab stop, the spacing `NSParagraphStyle.defaultParagraphStyle`
    /// has carried since NeXT and what TextEdit rules a plain-text document with.
    ///
    /// This is the spacing at `bodyFontSize`. It is NOT a multiple of the body font's space
    /// width — see `bodyParagraphStyle` — but it does scale with View ▸ Make Text Bigger and
    /// Smaller, in proportion to the point size, so a tab-aligned column stays aligned at
    /// every size. See `bodyParagraphStyle(forFontSize:)`.
    static let bodyTabInterval: CGFloat = 28

    /// The paragraph style applied to the note body, and the only place tab stops are
    /// decided.
    ///
    /// Clears the twelve stops `NSParagraphStyle.defaultParagraphStyle` carries and states
    /// the spacing as `defaultTabInterval` instead, which produces the identical grid while
    /// removing the default style's hard limit. That limit is not a rounding detail: the
    /// default pairs its twelve stops with a `defaultTabInterval` of 0, so past the twelfth
    /// (336pt) there is no stop and no rule for computing one, and the thirteenth tab WRAPS
    /// THE LINE — x resets to 28pt on a new line. Deeply indented text, nested outlines and
    /// wide columns hit that wall. One unbounded interval has no wall to hit.
    ///
    /// Why not nvALT's font-relative width
    /// ───────────────────────────────────
    /// nvALT measured four spaces of the body font (`-[GlobalPrefs noteBodyParagraphStyle]`)
    /// and nvNotes did the same for a while. It is wrong here, and was arguably wrong there.
    ///
    /// A tab stop grid only aligns columns when it is COARSER than the leading content rows
    /// differ by. Four spaces of a proportional font is 14.3pt at the system font's 13pt
    /// (13.3pt in nvALT's Helvetica 12) — narrower than almost any word. Two rows led by
    /// "" and "ab" then land on stop 1 and stop 2 for the same tab count and stay one stop
    /// apart forever, so the columns never line up no matter how many tabs are pressed. At
    /// 28pt "ab" still fits inside the first stop and both rows land together, which is the
    /// entire point of a tab. Aligning independent rows beats matching nvALT's numbers.
    ///
    /// The grid does follow the text SIZE, though: see `bodyParagraphStyle(forFontSize:)`.
    ///
    /// Computed once, and stored as an immutable `NSParagraphStyle` so TextKit never has to
    /// defensively copy it.
    ///
    /// `@MainActor` rather than `nonisolated(unsafe)`: `NSParagraphStyle` is not `Sendable`,
    /// and the only reader is the text view's setup, which is already on the main actor.
    @MainActor
    static let bodyParagraphStyle: NSParagraphStyle = bodyParagraphStyle(forFontSize: bodyFontSize)

    /// `bodyParagraphStyle` for the body set at `size` points: the same grid, scaled by
    /// `size / bodyFontSize`.
    ///
    /// A fixed 28pt grid under a resized font misaligns tab-separated columns. The text
    /// before each tab grows or shrinks with the font while the stops stay put, so a row's
    /// leading text crosses a stop at one size that it fell short of at another, and that
    /// row's tab jumps to the next stop while its neighbors' do not. Scaling the stops by
    /// the same ratio as the glyphs keeps every row's text-to-stop proportion, so a column
    /// lined up at one size is lined up at all of them.
    @MainActor
    static func bodyParagraphStyle(forFontSize size: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.setParagraphStyle(.default)
        style.tabStops = []
        style.defaultTabInterval = bodyTabInterval * size / bodyFontSize
        return style.copy() as! NSParagraphStyle
    }

    // MARK: - Behavior Constants
    /// How long after the last keystroke an edited note is flushed to disk.
    static let noteWriteDebounce: Duration = .milliseconds(600)

    /// Leading characters read from a note's body to build its list-row preview. A bounded
    /// prefix keeps preview construction O(1) per note.
    static let previewCharacterBudget: Int = 200

    /// File extension of a plain-text note — the format nvNotes creates unless Settings
    /// says Markdown (see `newNoteFormat`).
    static let noteFileExtension = "txt"

    /// File extension of a Markdown note. Read, edited, and renamed like any other note —
    /// its body is plain text on disk — and additionally offered a rendered, read-only
    /// view (see 23.20 MarkdownView.swift). Created by the app when Settings' "Create
    /// new notes as" says so, or by File ▸ Convert to Markdown file.
    static let markdownFileExtension = "md"

    /// Largest Markdown note, in UTF-8 bytes, that is parsed on the main thread when its
    /// static view is shown. Foundation's parser runs at about 1.6 s per MB (measured), so
    /// this is roughly 13 ms — under a frame — and covers nearly every real note; anything
    /// larger is parsed in the background and appears when ready.
    static let markdownSynchronousParseByteLimit = 8_000

    /// Every file extension that makes a file in the notes folder a note, lowercased.
    static let supportedNoteFileExtensions: Set<String> = [noteFileExtension, markdownFileExtension]

    // MARK: - File Safety Limits
    //
    // Bounds that keep the app's behavior defined whatever is in the notes folder. None
    // should ever be reached by a real note.

    /// Largest file nvNotes will read into memory. A `.txt` above this is listed and shown
    /// read-only WITHOUT being read, bounding the app's memory against a giant log or a
    /// renamed disk image. 32 MiB is several hundred novels of prose.
    static let maximumNoteByteSize: Int = 32 * 1024 * 1024

    /// How long one run-loop turn of the editor's whole-note passes — layout
    /// (`NoteTextView.ensureFullLayout`) and the URL scan
    /// (`NoteEditorRepresentable.Coordinator.scanLinksProgressively`) — may run before
    /// yielding. Both slice the note and stop slicing once this is spent; a small note
    /// finishes inside the first turn, a large one is on screen while the rest continues.
    /// Just over a 120 Hz frame, so the app stays responsive while a huge note settles.
    static let sliceTimeBudget: CFTimeInterval = 0.010

    /// Characters per layout slice. Plain text lays out at ~230 ms per million
    /// characters, so a slice is ~8 ms — one or two per turn.
    static let layoutSliceCharacterCount = 32_768

    /// Characters per URL-scan slice. `NSDataDetector` runs at ~150–240 ns per character
    /// of plain text, so a slice is ~3–4 ms — two or three per turn.
    static let linkScanSliceCharacterCount = 16_384

    /// Longest filename in UTF-8 BYTES the filesystem accepts (255 on APFS and HFS+).
    /// Titles are cut to fit (see `NoteFileStore.sanitize`) rather than failing the write.
    static let maximumFilenameByteLength: Int = 255

    /// How many " 2", " 3" … suffixes `createNote` tries before giving up.
    static let uniqueNameAttemptLimit: Int = 99

    /// Leading scalars examined when deciding whether a file no encoding accepts is really
    /// binary. A file is characterized by its opening.
    static let binarySniffScalarBudget: Int = 4096

    /// Fraction of suspicious scalars (controls, unassigned, private-use, surrogates)
    /// above which a GUESSED-encoding file is treated as binary.
    ///
    /// Generous. The decisive test is no prose characters at all (see
    /// `NoteFileStore.nonTextReason`); this ratio is only the second line, for mixed
    /// content. Set low, it locks a short legacy-encoded note read-only over one or two
    /// mis-mapped bytes. Genuinely binary content runs far above this.
    static let binaryScalarRatio: Double = 0.25

    /// How many leading scalars are examined when determining a file's line-ending style.
    static let lineEndingSniffScalarBudget: Int = 65_536

    /// How long a filesystem event may still be attributed to this app's own write before
    /// the attribution goes stale. Longer than `folderEventCoalescingWindow`, short enough
    /// that a self-write that produced NO event delays noticing an external change only
    /// briefly. See `NoteStore.selfInflictedWrites`.
    static let selfWriteAttributionWindow: TimeInterval = 2.0

    /// How long the folder watch waits for a burst of events to settle before reporting
    /// one change. Declared here, not in the monitor, because `NoteStore` records one
    /// attribution per event and must agree on how many events a run of writes produces.
    /// See `FolderMonitor`, `NoteStore.noteSelfInflictedWrite`.
    static let folderEventCoalescingWindow: TimeInterval = 0.2

    // MARK: - Sidebar Status Bar
    //
    // A one-line readout docked beneath the notes list; see 22.20 SidebarStatusBar.swift.
    //
    // The same height as a Markdown note's view-mode bar (`viewModeBarHeight`), which sits
    // at the foot of the other column: the two read as one band across the window.
    static let statusBarHeight: CGFloat = 26
    static let statusBarFontSize: CGFloat = 11

    /// Thickness of the rule along the TOP of the status bar. The bar is painted in the
    /// list's base color, so this line — not a color change — separates the two. A whole
    /// point, not a hairline, so it reads as a deliberate divider.
    static let statusBarDividerHeight: CGFloat = 1

    /// How far the content of the two bottom bars — the sidebar's count and a Markdown
    /// note's picker — sits ABOVE the center of its bar. One point less space above than
    /// below: centered exactly, content in a bar at the very bottom of a window reads as
    /// sitting low, because the window's edge below it is heavier than the rule above.
    static let bottomBarContentLift: CGFloat = 1

    /// Height of the bar beneath a Markdown note that holds the "View as" picker, not
    /// counting its 1pt top rule. Defined AS the sidebar status bar's height so the two
    /// bars, docked at the same edge of adjacent columns, always line up.
    static let viewModeBarHeight: CGFloat = statusBarHeight

    /// Space between the "View as" picker and the left and right ends of its bar.
    static let viewModeBarHorizontalInset: CGFloat = 10

    // MARK: - Row File-Type Badge
    //
    // The ".txt" / ".md" tag ahead of a row's timestamp. Its type size is the timestamp's
    // (`rowDateFontSize`); these are the box drawn around it. See `NoteRowBadgeView`.

    /// Space between the badge's text and the left and right edges of its fill.
    static let rowBadgeHorizontalPadding: CGFloat = 3
    /// Room around the badge's fill for its drop shadow, which falls downward: the view
    /// is this much larger than the fill, and aligned by the fill (see
    /// `NoteRowBadgeView.alignmentRectInsets`), so the shadow costs no layout.
    static let rowBadgeShadowInsets = NSEdgeInsets(top: 1, left: 2, bottom: 3, right: 2)
    /// Corner radius of the badge's fill.
    static let rowBadgeCornerRadius: CGFloat = 3
    /// Gap between the preview text and the badge to its right.
    static let rowPreviewToBadgeSpacing: CGFloat = 6

    // MARK: - Markdown Static View

    /// Corner radius of the filled boxes in a Markdown note's static view — code blocks
    /// and inline code.
    static let markdownFillCornerRadius: CGFloat = 5

    /// The color of a link in a note, in the editor and the static Markdown view alike.
    ///
    /// The accent color as it is on a light background; on a dark one, lightened toward
    /// white, where the stock accent blue is hard to read as text. Dynamic, so it follows
    /// the appearance of the view that draws it — including a note body pinned to light.
    static let noteLinkColor = NSColor(name: nil) { appearance in
        let accent = NSColor.controlAccentColor
        guard appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua else { return accent }
        return accent.blended(withFraction: 0.4, of: .white) ?? accent
    }

    /// Largest Markdown note, in UTF-8 bytes, the static view will render.
    ///
    /// Parsing, styling, and layout all run in the background and the hand-over to the
    /// view takes milliseconds, so the app never stalls whatever the size; what grows is
    /// the wait under the spinner and the memory. Measured in a Release build on 14 cores,
    /// for the densest notes (a table, callout, and code block every kilobyte): a 5 MB
    /// note is parsed and styled in about 3.4 s — in pieces, concurrently; see
    /// `NoteMarkdownRenderer.renderNote` — and laid out in about 7 s, peaking near 500 MB.
    /// Prose takes about half as long. Some 800,000 words of prose is where it stops.
    static let markdownRenderByteLimit = 5 * 1024 * 1024

    /// The widest an image is drawn in the static view: the note body's text width (the
    /// window is a fixed size, so this is a constant), less a little so an image never
    /// touches the scroller.
    static let markdownMaxImageWidth: CGFloat =
        windowWidth - sidebarWidth - 1 - bodyHorizontalInset * 2 - 16

    // MARK: - Empty-State Placeholder Metrics
    //
    // Every band of `PlaceholderView` is a fixed height, so the glyph, title, description,
    // and action row land on the same pixels in every empty state and switching between
    // states never shuffles the block. See 90.10 PlaceholderView.swift.
    static let placeholderWidth: CGFloat = 300
    static let placeholderGlyphSize: CGFloat = 48
    static let placeholderGlyphBandHeight: CGFloat = 64
    static let placeholderTitleFontSize: CGFloat = 13
    static let placeholderTitleBandHeight: CGFloat = 24
    static let placeholderDescriptionFontSize: CGFloat = 11
    /// Two lines is the most any placeholder description in the app needs; the band is
    /// budgeted for exactly that so a one-line description does not raise the action row.
    static let placeholderDescriptionLineCount: Int = 2
    static let placeholderDescriptionBandHeight: CGFloat = 36
    /// Reserved even for placeholders that carry no buttons, so all of them are the same
    /// overall height.
    static let placeholderActionBandHeight: CGFloat = 32

    /// Total height of a placeholder block, summed from its bands so retuning one cannot
    /// leave the box and its contents disagreeing.
    static let placeholderHeight: CGFloat =
        placeholderGlyphBandHeight
        + placeholderTitleBandHeight
        + placeholderDescriptionBandHeight
        + placeholderActionBandHeight

    // MARK: - Launch Bootstrap

    /// How many note bodies are read SYNCHRONOUSLY during launch, before the window is
    /// built. See `NoteStore.bootstrap()`.
    ///
    /// Every read here is main-thread time spent before the first frame is drawn, and the
    /// only thing a body buys at that moment is the row's two-line preview. So the budget
    /// is exactly what the first frame can SHOW, plus a small margin — DERIVED from the
    /// window and row geometry rather than guessed, so that changing `windowHeight`, a row
    /// font, or the status bar carries through instead of leaving a stale constant behind.
    ///
    /// The window is fixed-size and the preview band is not optional, so the arithmetic is
    /// exact: 597pt of list viewport over a 59pt row is ten whole rows and a partial
    /// eleventh. `ceil` counts that partial row — it is on screen and wants its preview —
    /// and `+ 3` covers scroll elasticity briefly revealing a row past the bottom edge.
    ///
    /// Everything below the budget is built with an empty body marked
    /// `.contentsNotLoaded`, and filled in by the async scan moments later INTO THE SAME
    /// `Note` objects, so nothing on screen moves when it lands.
    ///
    /// What the budget does NOT govern
    /// ───────────────────────────────
    /// Whether a body-text search is complete before the scan lands. An unread note has an
    /// empty body and cannot match on body text (its TITLE always matches — titles come
    /// from filenames, which the directory read already supplied). That gap spans every
    /// note the budget does not cover, which in any library worth searching is nearly all
    /// of them regardless of what this number is: at twenty thousand notes it is the
    /// difference between 19,960 and 19,984. It is closed by the scan completing, not by
    /// reading more files here — which is why the scan reads them concurrently
    /// (`NoteFileStore.scan(unchanged:)`) rather than this budget being raised to hide it.
    ///
    /// The note being restored into the editor is read regardless of this budget; see the
    /// `isRestored` exemption in `NoteStore.bootstrap()`.
    static let bootstrapBodyBudget: Int =
        Int(ceil((windowHeight - statusBarHeight - statusBarDividerHeight) / rowHeight)) + 3

    // MARK: - Find Bar
    //
    // The intra-note find bar (23.10 NoteFindBar.swift), which slides down from beneath the
    // toolbar over the note body.

    /// Height of ONE row of the find bar's content band. The bar is one row normally and
    /// two with Replace showing; the find row sits in the same place in both states.
    static let findBarRowHeight: CGFloat = 32

    /// Height of the whole bar with only the find row showing.
    static let findBarHeight: CGFloat = findBarRowHeight

    /// Height of the whole bar with the replace row showing beneath the find row.
    static let findBarHeightWithReplace: CGFloat = findBarRowHeight * 2

    /// Inset from the bar's leading and trailing edges to its first and last control.
    static let findBarHorizontalPadding: CGFloat = 10

    /// Gap between adjacent controls in the bar.
    static let findBarControlSpacing: CGFloat = 8

    /// How long the bar takes to slide in or out, in seconds.
    static let findBarSlideDuration: TimeInterval = 0.18

    /// Point size of the bar's status text ("3 of 17").
    static let findBarStatusFontSize: CGFloat = 11

    /// Fill behind every match of the current query EXCEPT the one being looked at. Drawn
    /// as a RENDERING attribute (see `NoteFindHighlighter`), so it never touches the note's
    /// contents. `systemYellow` is a dynamic color, so it resolves per appearance; the
    /// alpha keeps it a wash the text still reads through.
    static let findMatchColor = NSColor.systemYellow.withAlphaComponent(0.30)

    /// Fill behind the one match the find bar is currently on.
    ///
    /// `findHighlightColor` is AppKit's own color for exactly this — the fill of the find
    /// indicator, the bubble `showFindIndicator(for:)` pops over a hit. It is a brilliant
    /// yellow and, unlike the rest of the palette, is deliberately NOT appearance-dependent:
    /// the current match reads the same in light and dark, which is the point.
    ///
    /// Opaque, and paired with `findCurrentMatchTextColor` below, because the whole reason
    /// this exists is to be unmistakable.
    static let findCurrentMatchColor = NSColor.findHighlightColor

    /// The text drawn ON `findCurrentMatchColor`.
    ///
    /// Required, not cosmetic: the fill is a fixed bright yellow, so in dark mode the note's
    /// white `textColor` over it is invisible (a measured contrast ratio of 1.07:1). Fixed
    /// black for the same reason the fill is fixed — the pair has to travel together.
    static let findCurrentMatchTextColor = NSColor.black

    /// How far beyond the viewport, in viewport heights above and below, find highlights
    /// are drawn (see `NoteFindHighlighter`). One screen each way means a scroll of less
    /// than a screenful never shows an unlit match, and a redraw happens about once per
    /// screenful scrolled rather than once per scroll tick.
    static let findHighlightMarginScreens: CGFloat = 1

    // MARK: - Keys
    // Keys used for UserDefaults.
    private enum Keys {
        static let loggingEnabled = "preferences.loggingEnabled"
        static let preferLightBody = "preferences.preferLightBody"
        static let recognizeHyperlinks = "preferences.recognizeHyperlinks"
        static let rememberLastSelectedAtLaunch = "preferences.rememberLastSelectedAtLaunch"
        static let rememberScrollPositions = "preferences.rememberScrollPositions"
        static let sourceFolderBookmark = "preferences.sourceFolderBookmark"
        static let lastSelectedNotePath = "preferences.lastSelectedNotePath"
        static let spellCheckingDisabledNotePaths = "preferences.spellCheckingDisabledNotePaths"
        static let findIgnoreCase = "preferences.findIgnoreCase"
        static let findMatchMode = "preferences.findMatchMode"
        static let findShowsReplace = "preferences.findShowsReplace"
        static let noteBadgeVisibility = "preferences.noteBadgeVisibility"
        static let showNoteBadges = "preferences.showNoteBadges"
        static let newNoteFormat = "preferences.newNoteFormat"
        static let printIncludesTitle = "preferences.printIncludesTitle"
        static let printHeaderAndFooter = "preferences.printHeaderAndFooter"
        static let pageSetup = "preferences.pageSetup"
        static let noteTextSize = "preferences.noteTextSize"
    }

    // Public key names, for @AppStorage call sites that bind directly to UserDefaults.
    static let loggingEnabledKey = Keys.loggingEnabled

    /// Forces the note body to be drawn in the light appearance regardless of the system's.
    ///
    /// Only the body: the list, toolbar, find bar, and Settings window keep following the
    /// system. Dark chrome with a white writing surface is a combination macOS offers no
    /// way to express. Read and written only through `@AppStorage`, so it has no accessor.
    static let preferLightBodyKey = Keys.preferLightBody

    /// Whether URLs found in a note's text are marked up as clickable links.
    ///
    /// On by default. Turned off, a URL is drawn as ordinary body text and a click places
    /// the insertion point. A display decision only — link markup is applied to the text
    /// view's storage, never to what the store writes to disk. See `NoteLinkDetector`.
    /// Read and written only through `@AppStorage`, so it has no accessor.
    static let recognizeHyperlinksKey = Keys.recognizeHyperlinks
    static let rememberLastSelectedAtLaunchKey = Keys.rememberLastSelectedAtLaunch
    static let rememberScrollPositionsKey = Keys.rememberScrollPositions

    /// Which notes show a file-type badge in the list WHEN badges are on (see
    /// `showNoteBadgesKey`). Holds a `NoteBadgeVisibility` raw value other than `.off`.
    /// Read and written only through `@AppStorage` — the list observes it, so a change in
    /// Settings shows at once — so it has no accessor.
    static let noteBadgeVisibilityKey = Keys.noteBadgeVisibility

    /// Whether the list shows file-type badges at all — the checkbox of Settings' "Show a
    /// file type badge on" row. Off, no row is badged whatever `noteBadgeVisibilityKey`
    /// holds; that choice is kept for when the checkbox goes back on. `@AppStorage` only.
    static let showNoteBadgesKey = Keys.showNoteBadges

    /// The format new notes are created in — Settings' "Create new notes as". Holds a
    /// `NoteFileFormat` raw value. Written through `@AppStorage`; read through
    /// `newNoteFormat` at the moment a note is created.
    static let newNoteFormatKey = Keys.newNoteFormat

    /// The note body's text size — see `noteTextSize`. Observed through `@AppStorage`.
    static let noteTextSizeKey = Keys.noteTextSize

    // MARK: - Defaults Registration
    private static let _registeredDefaults: Void = {
        let defaultsToRegister: [String: Any] = [
            Keys.loggingEnabled: false,
            // Off, so the note body follows the system appearance like everything else.
            Keys.preferLightBody: false,
            // ON — most notes benefit from clickable links; the setting exists to turn it
            // off. See `recognizeHyperlinksKey`.
            Keys.recognizeHyperlinks: true,
            // ON, preserving the behavior this setting was added to make optional.
            Keys.rememberLastSelectedAtLaunch: true,
            // OFF — reopening a note at its top is the behavior that predates this
            // setting, and the positions it would restore do not outlive the session.
            Keys.rememberScrollPositions: false,
            Keys.findIgnoreCase: true,
            // "Contains" — the only mode that finds a substring of a word.
            Keys.findMatchMode: NoteFindMatchMode.contains.rawValue,
            // Replace row hidden until asked for, so ⌘F opens a shallow bar.
            Keys.findShowsReplace: false,
            // Badges off, and — once turned on — on Markdown notes only: the minority
            // format in most folders, so the badge marks the exception.
            Keys.showNoteBadges: false,
            Keys.noteBadgeVisibility: NoteBadgeVisibility.markdownOnly.rawValue,
            // Plain text, the format nvNotes has always created.
            Keys.newNoteFormat: NoteFileFormat.plainText.rawValue,
            // Printing: the note's title heads its first page, and AppKit's own header
            // (title and date) and footer (page numbers) are on, as TextEdit has them.
            Keys.printIncludesTitle: true,
            Keys.printHeaderAndFooter: true,
            // The body's long-standing size, until View ▸ Make Text Bigger/Smaller.
            Keys.noteTextSize: Double(bodyFontSize)
        ]
        // Before registering, so what it reads is only what was actually saved.
        migrateBadgePreference()
        defaults.register(defaults: defaultsToRegister)
    }()

    /// Carries a badge choice saved before the on/off switch existed — when "no notes"
    /// was one of the menu's options — over to the two settings that replace it: "no
    /// notes" becomes the checkbox off (and the menu its default), any other choice the
    /// checkbox on with that choice kept. Runs once; a set checkbox means it has.
    private static func migrateBadgePreference() {
        guard defaults.object(forKey: Keys.showNoteBadges) == nil,
              let raw = defaults.string(forKey: Keys.noteBadgeVisibility),
              let saved = NoteBadgeVisibility(rawValue: raw) else { return }
        if saved == .off {
            defaults.removeObject(forKey: Keys.noteBadgeVisibility)
            defaults.set(false, forKey: Keys.showNoteBadges)
        } else {
            defaults.set(true, forKey: Keys.showNoteBadges)
        }
    }

    /// Ensure the registration has run (force the static initializer). Non-private so
    /// the app delegate can explicitly ensure registration early during launch.
    static func ensureDefaultsRegistered() { _ = _registeredDefaults }

    // MARK: - Bool Accessor Plumbing
    //
    // Every Bool-backed setting below is the same two lines: register the defaults (so a
    // value never read before is the intended default rather than UserDefaults' `false`),
    // then read or conditionally write. Stated once here so an accessor is its
    // documentation plus its key, and so no future setting can be added with the
    // registration call left off — which was already the case for `loggingEnabled`'s
    // getter. Harmless there (its registered default IS `false`), but only by coincidence.

    private static func bool(_ key: String) -> Bool {
        ensureDefaultsRegistered()
        return defaults.bool(forKey: key)
    }

    private static func setBool(_ value: Bool, _ key: String, logMessage: String? = nil) {
        ensureDefaultsRegistered()
        setIfChanged(value, forKey: key, logMessage: logMessage)
    }

    // MARK: - Toggles
    static var loggingEnabled: Bool {
        get { bool(Keys.loggingEnabled) }
        set { setBool(newValue, Keys.loggingEnabled,
                      logMessage: "loggingEnabled set to \(newValue)") }
    }

    /// Whether the note selected at quit is reopened at the next launch.
    ///
    /// On by default, which is the behavior that predates this setting.
    ///
    /// Turned off, the app always launches to the state File ▸ Close Selected Note leaves:
    /// no note open, the placeholder in the body, nothing selected in the list, and an
    /// empty search field holding the keyboard.
    ///
    /// This gates only the RESTORE. `lastSelectedNotePath` keeps being written while the
    /// app runs, so turning the setting back on reopens the note from the session that
    /// followed rather than a stale one from before it was switched off.
    static var rememberLastSelectedAtLaunch: Bool {
        get { bool(Keys.rememberLastSelectedAtLaunch) }
        set { setBool(newValue, Keys.rememberLastSelectedAtLaunch,
                      logMessage: "rememberLastSelectedAtLaunch set to \(newValue)") }
    }

    /// Whether a note reopens scrolled to where it was left, rather than at its top.
    ///
    /// Off by default. The SETTING persists like every other; the positions do not — they
    /// are held in memory for the running session only (`NoteScrollPositions` in
    /// 23.00 NoteEditorView.swift) and are gone at quit. Nothing is written to disk for
    /// this, so there is no per-note record to prune or to go stale across launches.
    ///
    /// Gates both the recording and the restore: with it off, leaving a note records
    /// nothing and opening one lands at the top, whatever was recorded before.
    static var rememberScrollPositions: Bool {
        get { bool(Keys.rememberScrollPositions) }
        set { setBool(newValue, Keys.rememberScrollPositions,
                      logMessage: "rememberScrollPositions set to \(newValue)") }
    }

    // MARK: - Printing
    //
    // The two choices of the print panel's nvNotes section, and File ▸ Page Setup's
    // paper, orientation, and scale — all kept for the next print. See 23.30 NotePrinting.swift.

    static var printIncludesTitle: Bool {
        get { bool(Keys.printIncludesTitle) }
        set { setBool(newValue, Keys.printIncludesTitle) }
    }

    static var printHeaderAndFooter: Bool {
        get { bool(Keys.printHeaderAndFooter) }
        set { setBool(newValue, Keys.printHeaderAndFooter) }
    }

    /// The page setup, as an archived `NSPrintInfo`. Nil until Page Setup or a print has
    /// been run once.
    static var pageSetupData: Data? {
        get { defaults.data(forKey: Keys.pageSetup) }
        set { defaults.set(newValue, forKey: Keys.pageSetup) }
    }

    // MARK: - Find Options
    //
    // The find bar's switches, persisted: a person who searches case-sensitively once
    // usually means it for the session.

    static var findIgnoreCase: Bool {
        get { bool(Keys.findIgnoreCase) }
        set { setBool(newValue, Keys.findIgnoreCase) }
    }

    /// Which find match style is in force. Stored by raw value, not index, so reordering
    /// or adding a mode cannot reinterpret what someone chose.
    static var findMatchMode: NoteFindMatchMode {
        get {
            ensureDefaultsRegistered()
            let raw = defaults.string(forKey: Keys.findMatchMode) ?? ""
            return NoteFindMatchMode(rawValue: raw) ?? .contains
        }
        set {
            ensureDefaultsRegistered()
            setIfChanged(newValue.rawValue, forKey: Keys.findMatchMode)
        }
    }

    /// The format `NoteStore.createNote()` creates a note in. An unrecognized stored value
    /// (a hand-edited default) falls back to plain text rather than failing creation.
    static var newNoteFormat: NoteFileFormat {
        ensureDefaultsRegistered()
        let raw = defaults.string(forKey: Keys.newNoteFormat) ?? ""
        return NoteFileFormat(rawValue: raw) ?? .plainText
    }

    /// Whether the find bar's replace row is showing. Persisted for the same reason the
    /// match options are: someone replacing text does it more than once.
    static var findShowsReplace: Bool {
        get { bool(Keys.findShowsReplace) }
        set { setBool(newValue, Keys.findShowsReplace) }
    }

    // MARK: - Source Folder
    //
    // The folder nvNotes reads and writes notes in. Persisted as a security-scoped
    // bookmark, not a path string, because the app is sandboxed. The `NoteFileStore` actor
    // owns the startAccessingSecurityScopedResource() bracketing for the lifetime of a
    // chosen folder, so callers of this property never need to.
    static var sourceFolderURL: URL? {
        get { resolveBookmark(forKey: Keys.sourceFolderBookmark) }
        set {
            if let url = newValue {
                saveBookmark(url, forKey: Keys.sourceFolderBookmark,
                             logMessage: "sourceFolderURL set to \(url.path(percentEncoded: false))")
            } else {
                defaults.removeObject(forKey: Keys.sourceFolderBookmark)
                log("sourceFolderURL cleared")
            }
        }
    }

    /// Whether a source folder has been chosen, without paying for bookmark resolution.
    /// Used on the launch path to decide between the empty state and a scan.
    static var hasSourceFolder: Bool {
        defaults.data(forKey: Keys.sourceFolderBookmark) != nil
    }

    // MARK: - Session Restoration
    /// Paths of the notes whose spell-checking-as-you-type has been turned OFF.
    ///
    /// Stored as the exceptions, because on is the default: a note never touched needs no
    /// entry, and the list holds only what someone chose. Kept here rather than in the
    /// file — a note is plain text with nowhere to put it, and an extended attribute
    /// would not survive the atomic saves other editors make. `NoteStore` keeps the paths
    /// current across a rename, a delete, and a moved notes folder. A note renamed
    /// OUTSIDE nvNotes is a new path and starts checked again.
    static var spellCheckingDisabledNotePaths: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.spellCheckingDisabledNotePaths) ?? []) }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Keys.spellCheckingDisabledNotePaths)
            } else {
                defaults.set(newValue.sorted(), forKey: Keys.spellCheckingDisabledNotePaths)
            }
        }
    }

    /// Path of the note selected when the app last quit, so it can be reselected next
    /// launch. A path, not a bookmark: it is a child of the bookmarked source folder, so
    /// it needs no scope, and a deleted or renamed note simply fails to match.
    static var lastSelectedNotePath: String? {
        get { defaults.string(forKey: Keys.lastSelectedNotePath) }
        set {
            if let newValue {
                setIfChanged(newValue, forKey: Keys.lastSelectedNotePath)
            } else {
                defaults.removeObject(forKey: Keys.lastSelectedNotePath)
            }
        }
    }

    // MARK: - Application Support
    /// Persistent Application Support folder (fixed sandbox container path). This is
    /// where the log file lives; note files themselves live in the user's chosen source
    /// folder and never here.
    static var dataFolderURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .standardizedFileURL
    }

    // MARK: — Bookmark Helpers
    private static func saveBookmark(_ url: URL, forKey key: String, logMessage: String? = nil) {
        do {
            let standardized = url.standardizedFileURL
            // Do NOT call startAccessingSecurityScopedResource() here. Both callers pass a
            // URL whose sandbox extension is already active for the duration of the call
            // (an NSOpenPanel result, or one just resolved from a bookmark). Calling it on
            // a URL without a persisted bookmark returns false and makes the OS refuse the
            // subsequent open() with NSCocoaErrorDomain 256.
            let data = try standardized.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            defaults.set(data, forKey: key)
            if let msg = logMessage { log(msg) }
        } catch {
            log("Failed to create bookmark for \(url.path(percentEncoded: false)): \(error)")
        }
    }

    private static func resolveBookmark(forKey key: String) -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data,
                              options: [.withSecurityScope],
                              relativeTo: nil,
                              bookmarkDataIsStale: &isStale)
            if isStale { saveBookmark(url, forKey: key) }
            return url
        } catch {
            log("Failed to resolve bookmark for key '\(key)': \(error)")
            return nil
        }
    }

    // MARK: - Change Guard
    //
    // Sets a value only if it differs, and logs when it does — several settings controls
    // write on every view update, and `lastSelectedNotePath` on every selection change.
    //
    // Typed rather than generic: the comparison must go through the TYPED accessor so a
    // value from `register(defaults:)` is read back as itself rather than nil.

    private static func setIfChanged(_ value: Bool, forKey key: String,
                                     logMessage: String? = nil) {
        guard defaults.bool(forKey: key) != value else { return }
        defaults.set(value, forKey: key)
        if let logMessage { log(logMessage) }
    }

    private static func setIfChanged(_ value: String, forKey key: String) {
        guard defaults.string(forKey: key) != value else { return }
        defaults.set(value, forKey: key)
    }

    private static func setIfChanged(_ value: Double, forKey key: String) {
        guard defaults.object(forKey: key) as? Double != value else { return }
        defaults.set(value, forKey: key)
    }
}
