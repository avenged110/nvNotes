// MARK: - NoteFindBar.swift
// Copyright © 2026 avenged110.
// Portions Copyright (c) 2010, Zachary Schneirov (nvALT LinkingEditor.m, https://github.com/ttscoff/nv).
// SPDX-License-Identifier: GPL-3.0-only AND BSD-3-Clause
// Find highlighting adapted from nvALT and modified by avenged110, 2026. The BSD-3-Clause
// portions are subject to the notice in NOTICES/nvALT-LinkingEditor-BSD-3-Clause.txt.
//
// Find-within-the-open-note: the bar, the search itself, and the highlighting.
//
//   ┌──────────────────────────────────────────────────────────────────────┐
//   │ ● ● ●   [ Search or Create …                                       ] │  ← toolbar
//   ├──────────────────────────────────────────────────────────────────────┤
//   │ 🔍⌄ migration         3 of 17   ‹ ›   Replace                  Done  │  ← THIS
//   │ [ replacement                    ]    Replace  All  Replace & Find   │  ← when on
//   ├──────────────────────────────────────────────────────────────────────┤
//   │ …note body…                                                          │
//
// ⌘F slides the bar down from behind the toolbar and pushes the body down with it; Escape
// or Done slides it back. Not an overlay: the body is never covered, so the match being
// looked at cannot be the one hidden behind the bar.
//
// What it offers
// ──────────────
//   • find string      — live, as typed, not only on Return
//   • next / previous  — ‹ ›, Return / ⇧Return, ⌘G / ⇧⌘G, always wrapping
//   • ignore case      — a menu item on the magnifying glass, on by default
//   • match style      — a radio group: Contains (substring anywhere), Begins With (start
//                        of a word), Whole Words. Contains is the default.
//   • replace          — a replace field and Replace / Replace All / Replace & Find, on a
//                        second row that appears only when asked for
//   • every match highlighted, a "3 of 17" count, and the query shared through the system
//     find pasteboard so ⌘E here and ⌘F elsewhere agree
//
// Where the options live
// ──────────────────────
// Everything except Ignore Case and Replace is in a menu on the magnifying glass at the
// head of the find field, via `NSSearchField.searchMenuTemplate`: AppKit draws the
// chevron, makes the glyph a button, and runs the menu. Items without the recents tags
// are passed through untouched.
//
// The recent searches (last five, most recent first, with "Clear Recent Searches") are
// NOT AppKit's `recentSearches`: that appends on every search action, and this field
// sends its action on every keystroke, so the list would fill with "n", "no", "not",
// "note". They are built as ordinary menu items and recorded only where a query is
// COMMITTED — stepping to a match, closing the bar, ⌘E — in a plain array that lives as
// long as the open note's editor.
//
// A visible pop-up in the bar would spend a permanent slice of a 32pt band on switches
// set once. Replace, toggled mid-search, stays a checkbox. Done is pinned to the center
// of the FIRST row, so the replace row appears beneath it and nothing above moves.
//
// Why the highlight never touches the note
// ───────────────────────────────────────
// Notes are plain text. `NoteFindHighlighter` uses TEMPORARY attributes — the same
// mechanism TextEdit and nvALT use. `NSLayoutManager` keeps them beside the text, never
// in `textStorage`, so the file on disk is untouched; setting or removing one invalidates
// the affected range's display as a side effect, so a highlight cannot outlive the match
// list it was drawn from. Every one of them comes off when the bar closes.
//
// Why searching never moves the insertion point
// ─────────────────────────────────────────────
// The note's selection belongs to whoever is typing in the note, and the search writes it
// exactly once: in `hide()`, placing it on the match being looked at, so the keyboard
// returns to the body where the person was looking — TextEdit's behavior.
//
// Nowhere else. A search that re-selected its current match on every recompute took the
// cursor away from someone typing in the body — one keystroke, and the next went to the
// match instead of where they were working. And while the keyboard is in the find bar the
// body is not first responder, so selecting the match there draws the UNFOCUSED selection
// over it: a flat gray that buries the highlight meant to pick it out. The current match
// is shown by `Preferences.findCurrentMatchColor` alone, with AppKit's find indicator
// flashed over it on each step.

import AppKit

// MARK: - Notification Plumbing

extension Notification.Name {
    /// Posted by the Edit ▸ Find menu items. Carries a `NoteFindAction` in `userInfo`.
    ///
    /// A notification for the same reason `nvNotesFocusSearchField` is one: the find bar is
    /// an AppKit view rebuilt on every note change, and a `Commands` builder has nothing to
    /// hold a reference to. The live controller (only ever one) knows where the bar is.
    static let nvNotesFindAction = Notification.Name("nvNotesFindAction")
}

/// The find commands, as posted by the menu.
enum NoteFindAction: String {
    /// ⌘F. Toggles the bar. A toggle rather than "show" because Escape closes it only when
    /// the keyboard is inside it or the note body, while ⌘F is reachable from anywhere.
    case toggle = "show"
    case next
    case previous
    case useSelection

    static let userInfoKey = "action"

    /// Posts this action to whichever find controller is currently alive.
    @MainActor
    func post() {
        NotificationCenter.default.post(
            name: .nvNotesFindAction,
            object: nil,
            userInfo: [Self.userInfoKey: rawValue])
    }
}

// MARK: - NoteFindMatchMode

/// How a query is matched against the note's text.
///
/// A radio group: the three are mutually exclusive answers to one question, and
/// independent checkboxes would let "begins with" and "whole words" both be on.
enum NoteFindMatchMode: String, CaseIterable {

    /// The query anywhere in the text, including inside a longer word. The default.
    case contains

    /// The query only where a word starts with it — "note" finds "notebook" but not
    /// "keynote".
    case beginsWith

    /// The query only where it is the whole word — "note" finds neither "notebook" nor
    /// "keynote".
    case wholeWords

    var title: String {
        switch self {
        case .contains: return "Contains"
        case .beginsWith: return "Begins With"
        case .wholeWords: return "Whole Words"
        }
    }
}

// MARK: - NoteFindEngine

/// Finding matches in a string. Pure, and deliberately separate from everything that draws.
enum NoteFindEngine {

    /// Every range of `query` in `text`, in document order.
    ///
    /// `NSString.range(of:options:range:)` rather than a regex: the query is a literal.
    /// `.literal` compares code units directly, skipping the canonical-decomposition work
    /// full Unicode comparison requires.
    ///
    /// Boundary filtering is applied afterwards, not folded into the search, so a rejected
    /// match does not consume the text it covered — the search resumes one character past
    /// its START, so an overlapping match beginning inside it is still found.
    ///
    /// An ACCEPTED match does consume its text: the search resumes at its END. Matches are
    /// therefore never overlapping, which is both what every other editor reports — "aaa"
    /// in "aaaaa" is one match, not three — and what the rest of this file relies on.
    /// Overlapping ranges made Replace All apply edits on top of each other and crash the
    /// app on the second one, and made the "n of m" count disagree with what is on screen.
    static func matches(of query: String,
                        in text: NSString,
                        ignoreCase: Bool,
                        mode: NoteFindMatchMode) -> [NSRange] {
        let needle = query as NSString
        guard needle.length > 0, text.length > 0 else { return [] }

        var options: NSString.CompareOptions = [.literal]
        if ignoreCase { options.insert(.caseInsensitive) }

        var results: [NSRange] = []
        var searchStart = 0
        while searchStart < text.length {
            let scope = NSRange(location: searchStart, length: text.length - searchStart)
            let found = text.range(of: query, options: options, range: scope)
            guard found.location != NSNotFound else { break }

            if accepts(found, in: text, mode: mode) {
                results.append(found)
                // Past the whole match: matches do not overlap. `max` guards the
                // zero-length case, which the length check above already rules out but
                // which would otherwise be an infinite loop.
                searchStart = max(NSMaxRange(found), found.location + 1)
            } else {
                // Rejected on a word boundary, so it consumes nothing: a match starting
                // inside it may still be acceptable.
                searchStart = found.location + 1
            }
        }
        return results
    }

    /// Whether a literal hit at `range` survives the current match mode.
    ///
    /// The two boundaries are tested separately: Begins With requires only the leading
    /// boundary, Whole Words both, Contains neither. "Word character" is `alphanumerics`
    /// plus the underscore; the document's edges count as boundaries.
    private static func accepts(_ range: NSRange,
                                in text: NSString,
                                mode: NoteFindMatchMode) -> Bool {
        guard mode != .contains else { return true }

        func isWordCharacter(at index: Int) -> Bool {
            guard index >= 0, index < text.length else { return false }
            let unit = text.character(at: index)
            if let scalar = Unicode.Scalar(unit) { return Self.wordCharacters.contains(scalar) }
            // A surrogate half: one unit of a character outside the BMP. Judged as that
            // character rather than assumed to be word content, which made every emoji a
            // false word boundary failure — "note" in "📝note" was not a whole word — while
            // an astral LETTER ("𝐀") still counts, as it should.
            let composed = text.rangeOfComposedCharacterSequence(at: index)
            guard let scalar = text.substring(with: composed).unicodeScalars.first else {
                return true
            }
            return Self.wordCharacters.contains(scalar)
        }

        // A boundary is only asked for where the match itself has a word character at its
        // edge: ".com" is a whole word in "example.com", and "-v" one in "ls-v", as every
        // other editor has it. Testing the neighbor alone rejected any query that began or
        // ended with punctuation wherever it sat next to a letter.
        if isWordCharacter(at: range.location), isWordCharacter(at: range.location - 1) {
            return false
        }
        guard mode == .wholeWords else { return true }
        let end = range.location + range.length
        return !(isWordCharacter(at: end - 1) && isWordCharacter(at: end))
    }

    /// "Word character" for the boundary tests above. Built ONCE — composing this set is
    /// 28µs a call, and `accepts` runs per candidate match.
    private static let wordCharacters =
        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))

    /// The index of the match to land on when stepping from `selection`.
    ///
    /// Wrapping is unconditional: a note is a single short document, and a search that
    /// stops at its end has stopped early.
    static func index(steppingFrom selection: NSRange,
                      through matches: [NSRange],
                      forward: Bool) -> Int? {
        guard !matches.isEmpty else { return nil }
        if forward {
            let next = firstIndex(in: matches) { $0.location >= NSMaxRange(selection) }
                ?? firstIndex(in: matches) { $0.location > selection.location }
            return next ?? 0
        } else {
            // The last match ending at or before the selection is the one just ahead of
            // the first that ends after it.
            let following = firstIndex(in: matches) { NSMaxRange($0) > selection.location }
                ?? matches.count
            return following > 0 ? following - 1 : matches.count - 1
        }
    }

    /// The match to sit on while the query is still being typed: the first one at or after
    /// where the person already was, so the view does not jump backwards on every keystroke.
    static func index(nearest selection: NSRange, in matches: [NSRange]) -> Int? {
        guard !matches.isEmpty else { return nil }
        return firstIndex(in: matches) { NSMaxRange($0) >= selection.location } ?? 0
    }

    /// The first match satisfying `predicate`, or nil if none does.
    ///
    /// A binary search, which is valid because `matches` is in document order and
    /// non-overlapping (see `matches(of:in:ignoreCase:mode:)`), so both a match's start
    /// and its end increase along the array, and every predicate used here — "starts at
    /// or after X", "ends after X" — is false for a prefix of the array and true for the
    /// rest. A linear scan cost 17 ms per keystroke at three hundred thousand matches.
    static func firstIndex(in matches: [NSRange],
                           where predicate: (NSRange) -> Bool) -> Int? {
        var low = 0
        var high = matches.count
        while low < high {
            let middle = low + (high - low) / 2
            if predicate(matches[middle]) { high = middle } else { low = middle + 1 }
        }
        return low < matches.count ? low : nil
    }
}

// MARK: - NoteFindHighlighter

/// Draws the match highlights, without writing anything into the note.
///
/// Only the matches in and around the viewport are drawn at any moment, and the set is
/// refreshed as the note scrolls — so every match is lit as it comes into view, at a cost
/// that does not grow with how many there are. See `redraw`.
///
/// TEMPORARY ATTRIBUTES, which is what every other Cocoa editor uses
/// ────────────────────────────────────────────────────────────────
/// `NSLayoutManager.addTemporaryAttributes(_:forCharacterRange:)` and
/// `removeTemporaryAttribute(_:forCharacterRange:)`. This is the mechanism TextEdit uses,
/// and the mechanism nvALT uses (`LinkingEditor.m`, `-highlightRangesTemporarily:` and
/// `-removeHighlightedTerms`) — the reference this file is adapted from. Attributes live
/// beside the text, never in `textStorage`, so the note's contents are never touched and
/// the file on disk stays plain text.
///
/// The reason this is the right mechanism, and TextKit 2 rendering attributes are not:
/// **a temporary attribute invalidates display as a side effect.** Setting one repaints
/// the range; removing one repaints the range. There is nothing to orchestrate, so there
/// is no state in which the note is drawn from something other than the current match
/// list.
///
/// What this replaced, and why
/// ───────────────────────────
/// This used TextKit 2's `NSTextLayoutManager` rendering attributes, and the stale
/// highlight everyone kept hitting — a match still lit after the bar closed or the query
/// was emptied, cleared only by leaving the note — was inherent to them. A rendering
/// attribute is resolved INTO a layout fragment when that fragment is laid out; changing
/// the layout manager's attribute map afterwards does not change what the fragments on
/// screen draw. Measured, in that order:
///
///   • `needsDisplay = true` alone does nothing — a fragment whose layout is still valid
///     redraws from its cache.
///   • `invalidateLayout(for:)` alone does nothing — it MARKS fragments for rebuilding
///     without rebuilding them. With the attribute verified present in the map and the
///     layout invalidated, forcing a full `cacheDisplay` of the text view still drew no
///     highlight.
///   • `invalidateRenderingAttributes(for:)` is destructive by design: it exists to make a
///     `renderingAttributesValidator` re-supply the attributes, so without one it wipes
///     every highlight the instant it is applied.
///   • A `renderingAttributesValidator` cannot be used here at all — `NSTextView` installs
///     its own to resolve link rendering and overwrites any set on the layout manager, so
///     the block is simply never called.
///
/// Which left driving `textViewportLayoutController.layoutViewport()` by hand, from inside
/// an `NSText.didChangeNotification` posted from within TextKit's own edit processing.
/// That is not a mechanism, it is a series of guesses about someone else's invariants.
/// The note body is TextKit 1 for this reason — see `NoteEditorView.makeNSView`.
@MainActor
final class NoteFindHighlighter: NSObject {

    /// The attributes this type writes, and therefore the exact set `removeAll` takes
    /// back off before anything is written.
    ///
    /// Kept as one list so the two can never drift: a highlight cleared of its background
    /// but not its foreground would leave black text on the note's own background, which
    /// in dark mode is unreadable — a worse artifact than the highlight it replaced.
    private static let keys: [NSAttributedString.Key] = [.backgroundColor, .foregroundColor]

    private unowned let textView: NSTextView

    /// The whole of the drawn state. Nothing else decides what is lit.
    private var matches: [NSRange] = []
    private var current: Int?

    /// The character span whose matches are on screen, with the margin — nil when nothing
    /// is drawn. A scroll that stays inside it changes nothing; one that leaves it redraws.
    private var drawnSpan: NSRange?

    init(textView: NSTextView) {
        self.textView = textView
        super.init()

        // Highlights follow the viewport, so the viewport has to be watched. The clip
        // view is the thing that scrolls; its bounds change is the scroll.
        if let clipView = textView.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(viewportChanged),
                                                   name: NSView.boundsDidChangeNotification,
                                                   object: clipView)
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func apply(matches: [NSRange], current: Int?) {
        self.matches = matches
        self.current = current
        redraw()
    }

    /// Takes every highlight off, immediately and by construction: the match list is
    /// emptied and the note is redrawn from it.
    func clear() {
        matches = []
        current = nil
        redraw()
    }

    /// Redraws only when the scroll has left the span already lit. With a margin of one
    /// viewport each side, that is once per screenful, not once per scroll tick.
    @objc private func viewportChanged() {
        guard !matches.isEmpty, let drawnSpan else { return }
        let visible = visibleCharacterRange(margin: 0)
        guard NSIntersectionRange(visible, drawnSpan) != visible else { return }
        redraw()
    }

    /// Rewrites the note's highlights from `matches` alone — the ones in and around the
    /// viewport, plus the current match wherever it is.
    ///
    /// Everything this type has ever applied comes off first, so the note cannot keep a
    /// mark the current match list does not account for. Then only what can be seen goes
    /// on: a match is drawn when scrolling brings it near, and every match is drawn
    /// eventually, without a cap. Attributes for the thousands of matches a short query
    /// finds in a long note were where the cost was — 10–25 ms per keystroke and per
    /// step, measured, for highlights nobody could see.
    private func redraw() {
        guard let layoutManager = unsafe textView.layoutManager,
              let storage = unsafe textView.textStorage else { return }

        removeAll(from: layoutManager, documentLength: storage.length)
        // Belt and braces on top of the invalidation the attribute calls already do. With
        // `allowsNonContiguousLayout` on, the layout manager is entitled to defer the work
        // to its next pass, and this is the one place in the app that needs the note to be
        // right on the way out of the call rather than on the way into the next event.
        defer { textView.needsDisplay = true }

        guard !matches.isEmpty else {
            drawnSpan = nil
            return
        }

        let document = NSRange(location: 0, length: storage.length)
        let span = visibleCharacterRange(margin: Preferences.findHighlightMarginScreens)

        // The matches touching the span, found by binary search since the list is in
        // document order; the current match is drawn even when it falls outside, since it
        // is the one match that must always be visible — it is about to be scrolled to.
        let first = NoteFindEngine.firstIndex(in: matches) { NSMaxRange($0) >= span.location }
            ?? matches.count
        var index = first
        while index < matches.count, matches[index].location < NSMaxRange(span) {
            draw(index, clampedTo: document, in: layoutManager)
            index += 1
        }
        if let current, current < first || current >= index {
            draw(current, clampedTo: document, in: layoutManager)
        }
        drawnSpan = span
    }

    private func draw(_ index: Int, clampedTo document: NSRange, in layoutManager: NSLayoutManager) {
        // Clamped rather than trusted, as the reference does: a match list can outlive
        // by one run loop turn the text it was measured against.
        let range = NSIntersectionRange(matches[index], document)
        guard range.length > 0 else { return }
        layoutManager.addTemporaryAttributes(attributes(at: index), forCharacterRange: range)
    }

    /// Takes off exactly the runs this type applied, wherever they now are.
    ///
    /// Found by enumeration rather than removed over the whole document: a removal over
    /// the document invalidates the document's display, which on a long note is several
    /// milliseconds even when nothing is applied. Enumeration walks only the runs that
    /// exist. And found rather than remembered, because temporary attributes move with
    /// the text they sit on — a note edited since the last redraw has its highlights
    /// somewhere other than where they were put.
    private func removeAll(from layoutManager: NSLayoutManager, documentLength: Int) {
        guard documentLength > 0 else { return }
        let document = NSRange(location: 0, length: documentLength)
        var applied: [NSRange] = []
        // Every highlight carries a background, so that key alone finds them all. Walked
        // run by run: each call answers the longest run at the index with one value, so a
        // document with nothing applied is a single call.
        var index = 0
        while index < documentLength {
            var run = NSRange()
            let value = unsafe layoutManager.temporaryAttribute(.backgroundColor,
                                                         atCharacterIndex: index,
                                                         longestEffectiveRange: &run,
                                                         in: document)
            guard run.length > 0 else { break }
            if value != nil { applied.append(run) }
            index = NSMaxRange(run)
        }
        for range in applied {
            for key in Self.keys {
                layoutManager.removeTemporaryAttribute(key, forCharacterRange: range)
            }
        }
    }

    /// The characters on screen, widened by `margin` viewport heights above and below.
    ///
    /// The whole document when the view has no visible rect to speak of — not in a window
    /// — so that a redraw then behaves as it always did.
    private func visibleCharacterRange(margin: CGFloat) -> NSRange {
        let document = NSRange(location: 0, length: unsafe textView.textStorage?.length ?? 0)
        guard let layoutManager = unsafe textView.layoutManager,
              let container = unsafe textView.textContainer else { return document }

        var rect = textView.visibleRect
        guard !rect.isEmpty else { return document }
        rect = rect.insetBy(dx: 0, dy: -rect.height * margin)
        // The layout manager answers in container coordinates.
        let origin = textView.textContainerOrigin
        rect.origin.x -= origin.x
        rect.origin.y -= origin.y

        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: container)
        return unsafe layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    private func attributes(at index: Int) -> [NSAttributedString.Key: NSColor] {
        index == current
            ? [.backgroundColor: Preferences.findCurrentMatchColor,
               .foregroundColor: Preferences.findCurrentMatchTextColor]
            : [.backgroundColor: Preferences.findMatchColor]
    }
}

// MARK: - FindRecentQueries

/// The session's rotating find history.
///
/// Held once for the process, not on the bar: `NoteEditorView` rebuilds the bar on every
/// note change, and "the searches I have been running" does not reset because the person
/// looked at a different note. It does NOT outlive the process — a find history restored
/// at launch would offer queries aimed at notes no longer open.
@MainActor
enum FindRecentQueries {

    /// The cap. Five holds a working session's queries and keeps the menu a menu.
    static let maximum = 5

    private(set) static var queries: [String] = []

    /// Puts `query` at the head, moving it there if already in the list. Matching is
    /// case-insensitive; the newly recorded spelling wins.
    ///
    /// - Returns: Whether the list changed, so callers can skip an identical menu rebuild
    ///   — called on every step through the matches.
    @discardableResult
    static func record(_ query: String) -> Bool {
        // Kept as typed: a space at either end is part of what was searched for (" id"
        // finds a word, "id" also finds "valid"), and a trimmed entry ran another search.
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              queries.first != query else { return false }

        queries.removeAll { $0.compare(query, options: .caseInsensitive) == .orderedSame }
        queries.insert(query, at: 0)
        if queries.count > maximum {
            queries.removeLast(queries.count - maximum)
        }
        return true
    }

    /// - Returns: Whether there was anything to clear.
    @discardableResult
    static func clear() -> Bool {
        guard !queries.isEmpty else { return false }
        queries.removeAll()
        return true
    }
}

// MARK: - NoteFindBar

/// The bar itself: controls and layout only. Every action is forwarded to the controller,
/// which owns the search.
final class NoteFindBar: NSView {

    // MARK: Callbacks

    var onQueryChanged: ((String) -> Void)?
    var onStep: ((_ forward: Bool) -> Void)?
    var onOptionsChanged: (() -> Void)?
    var onDismiss: (() -> Void)?

    /// The replace row was shown or hidden. The bar cannot resize itself — its height is a
    /// constraint owned by `NoteEditorContainer`, which also owns the slide — so it reports
    /// the change and the container animates to `preferredHeight`.
    var onReplaceVisibilityChanged: (() -> Void)?

    /// Replace the current match, or every match, and — for `.replaceAndFind` — step to the
    /// next one afterwards.
    var onReplace: ((ReplaceScope) -> Void)?

    /// A query was chosen from the recent-searches section of the magnifying-glass menu.
    /// The bar has already put it in the field; the controller is what re-runs the search.
    var onRecentQueryChosen: ((String) -> Void)?

    enum ReplaceScope { case current, all, currentThenFind }

    // MARK: Subviews

    let queryField = NSSearchField()
    let replaceField = NSTextField(string: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let stepControl = NSSegmentedControl()
    private let replaceToggleButton = NSButton(checkboxWithTitle: "Replace", target: nil, action: nil)
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)
    private let replaceButton = NSButton(title: "Replace", target: nil, action: nil)
    private let replaceAllButton = NSButton(title: "All", target: nil, action: nil)
    private let replaceAndFindButton = NSButton(title: "Replace & Find", target: nil, action: nil)

    /// The options menu hanging off the magnifying glass. Held so its checkmarks can be
    /// updated whenever an option changes — AppKit copies this template's items when it
    /// presents the menu, so no delegate is needed.
    private let optionsMenu = NSMenu(title: "Find Options")
    private var matchModeItems: [NoteFindMatchMode: NSMenuItem] = [:]
    private var ignoreCaseMenuItem: NSMenuItem?

    /// How many items of the options menu are the OPTIONS; everything below is the
    /// recent-searches section, rebuilt whenever the list changes. Recorded at the end of
    /// `buildOptionsMenu` rather than hard-coded.
    private var optionsItemCount = 0

    /// The queries the person has actually run, most recent first.
    ///
    /// Read straight from the session store, not mirrored: the bar is rebuilt on every
    /// note change, and a copy would go stale when another bar recorded something. See
    /// `FindRecentQueries`.
    private var recentQueries: [String] { FindRecentQueries.queries }

    /// The font the bar's placeholders and menu items are drawn in: the standard menu
    /// font, so it matches the contextual menus beside it.
    private static var emphasisFont: NSFont {
        .menuFont(ofSize: 0)
    }

    /// A placeholder in that same font, kept a placeholder's gray.
    private static func placeholder(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: emphasisFont,
            .foregroundColor: NSColor.placeholderTextColor
        ])
    }

    /// The space held open for the trailing readout.
    ///
    /// Measured from the two widest strings that can land there — "Not found" and a count
    /// with four digits each side of "of" — so the reservation is exactly as large as it
    /// needs to be.
    private static let statusWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(
            ofSize: Preferences.findBarStatusFontSize, weight: .regular)
        let widest = ["Not found", "8888 of 8888"].map {
            ($0 as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0
        return ceil(widest)
    }()

    /// The find row's controls hang off this rather than off the bar, so that adding the
    /// replace row beneath cannot move any of them — including Done.
    private let findRowGuide = NSLayoutGuide()
    private let replaceRowGuide = NSLayoutGuide()

    // MARK: Options

    /// Ignore Case lives here, not on a control, so it has one representation — the menu
    /// item on the magnifying glass.
    private(set) var ignoresCase: Bool = Preferences.findIgnoreCase

    private(set) var matchMode: NoteFindMatchMode = Preferences.findMatchMode

    var isShowingReplace: Bool { replaceToggleButton.state == .on }

    /// How tall the bar wants to be in its current state. Read by the container.
    var preferredHeight: CGFloat {
        isShowingReplace ? Preferences.findBarHeightWithReplace : Preferences.findBarHeight
    }

    var query: String {
        get { queryField.stringValue }
        set {
            queryField.stringValue = newValue
            // A search field is drawn by its CELL until the keyboard arrives, by its field
            // editor afterwards. Setting the value while an editor is up leaves the two
            // holding different strings, so push it through the editor too.
            if let editor = queryField.currentEditor() {
                editor.string = newValue
                editor.selectedRange = NSRange(location: newValue.utf16.count, length: 0)
            }
            queryField.needsLayout = true
            queryField.needsDisplay = true
        }
    }

    var replacement: String { replaceField.stringValue }

    // MARK: Construction

    init() {
        super.init(frame: .zero)
        // The bar sits over the note body and must not let it show through while sliding.
        wantsLayer = true
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Painted in the window's own chrome color so the bar reads as an extension of the
    /// toolbar it slides out from rather than as a panel dropped onto the note.
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    /// The bar is chrome; its background is opaque and does not change with the appearance
    /// beyond what `draw` already resolves.
    override var isOpaque: Bool { true }

    private func build() {
        queryField.placeholderAttributedString = Self.placeholder("Find in Note")
        queryField.setAccessibilityLabel("Find in note")
        queryField.sendsWholeSearchString = false
        queryField.sendsSearchStringImmediately = true
        queryField.target = self
        queryField.action = #selector(queryFieldChanged)
        queryField.translatesAutoresizingMaskIntoConstraints = false
        buildOptionsMenu()

        // `roundedBezel` gives the NSTextField the capsule an NSSearchField already has,
        // so both rows carry one shape.
        replaceField.bezelStyle = .roundedBezel
        replaceField.placeholderAttributedString = Self.placeholder("Replace With")
        replaceField.setAccessibilityLabel("Replace with")
        replaceField.target = self
        replaceField.action = #selector(replaceClicked)
        // Return in the replace field means "replace this one", which is the same thing the
        // button beside it does; the field sends its action on Return only.
        replaceField.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .monospacedDigitSystemFont(
            ofSize: Preferences.findBarStatusFontSize, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byClipping
        // Width is pinned below; these just make an over-wide label clip rather than push
        // the row.
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stepControl.segmentCount = 2
        stepControl.segmentStyle = .rounded
        stepControl.trackingMode = .momentary
        stepControl.setImage(NSImage(systemSymbolName: "chevron.left",
                                     accessibilityDescription: "Find previous"), forSegment: 0)
        stepControl.setImage(NSImage(systemSymbolName: "chevron.right",
                                     accessibilityDescription: "Find next"), forSegment: 1)
        stepControl.target = self
        stepControl.action = #selector(stepControlClicked)

        replaceToggleButton.state = Preferences.findShowsReplace ? .on : .off
        replaceToggleButton.target = self
        replaceToggleButton.action = #selector(replaceToggled)

        doneButton.bezelStyle = .rounded
        doneButton.target = self
        doneButton.action = #selector(doneClicked)

        for (button, action) in [(replaceButton, #selector(replaceClicked)),
                                 (replaceAllButton, #selector(replaceAllClicked)),
                                 (replaceAndFindButton, #selector(replaceAndFindClicked))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        replaceAllButton.setAccessibilityLabel("Replace all")

        // Small controls throughout, to keep each band shallow. The status label is
        // excluded (its font is set above; `controlSize` would reassign it), and so are
        // the two fields (a matched pair — the find one is a regular-size NSSearchField).
        let sizedControls: [NSControl] = [stepControl, replaceToggleButton,
                                          doneButton, replaceButton,
                                          replaceAllButton, replaceAndFindButton]
        for control in sizedControls { control.controlSize = .small }

        for view: NSView in [statusLabel, stepControl, replaceToggleButton,
                             doneButton, queryField, replaceField, replaceButton,
                             replaceAllButton, replaceAndFindButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        addLayoutGuide(findRowGuide)
        addLayoutGuide(replaceRowGuide)

        // The query field is the only thing on its row that stretches; everything else is
        // measured by its own content, so the bar rearranges nothing when the count goes
        // from "3 of 9" to "13 of 900".
        let pad = Preferences.findBarHorizontalPadding
        let gap = Preferences.findBarControlSpacing
        let row = Preferences.findBarRowHeight

        NSLayoutConstraint.activate([
            // ── The two rows ────────────────────────────────────────────────────
            //
            // Both pinned to the bar's TOP with a fixed height, so the find row occupies
            // the same rectangle whether or not the replace row exists. Nothing on the
            // find row is positioned against the bar's center or bottom.
            findRowGuide.topAnchor.constraint(equalTo: topAnchor),
            findRowGuide.leadingAnchor.constraint(equalTo: leadingAnchor),
            findRowGuide.trailingAnchor.constraint(equalTo: trailingAnchor),
            findRowGuide.heightAnchor.constraint(equalToConstant: row),

            replaceRowGuide.topAnchor.constraint(equalTo: findRowGuide.bottomAnchor),
            replaceRowGuide.leadingAnchor.constraint(equalTo: leadingAnchor),
            replaceRowGuide.trailingAnchor.constraint(equalTo: trailingAnchor),
            replaceRowGuide.heightAnchor.constraint(equalToConstant: row),

            // ── Find row ────────────────────────────────────────────────────────
            queryField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            queryField.centerYAnchor.constraint(equalTo: findRowGuide.centerYAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: queryField.trailingAnchor, constant: gap),
            statusLabel.centerYAnchor.constraint(equalTo: findRowGuide.centerYAnchor),
            // Fixed, not fitted: a label sized to its contents would breathe against the
            // query field on every keystroke. Width from `statusWidth`.
            statusLabel.widthAnchor.constraint(equalToConstant: Self.statusWidth),

            stepControl.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: gap),
            stepControl.centerYAnchor.constraint(equalTo: findRowGuide.centerYAnchor),

            replaceToggleButton.leadingAnchor.constraint(equalTo: stepControl.trailingAnchor,
                                                         constant: gap * 2),
            replaceToggleButton.centerYAnchor.constraint(equalTo: findRowGuide.centerYAnchor),

            doneButton.leadingAnchor.constraint(greaterThanOrEqualTo: replaceToggleButton.trailingAnchor,
                                                constant: gap),
            doneButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            doneButton.centerYAnchor.constraint(equalTo: findRowGuide.centerYAnchor),

            // ── Replace row ─────────────────────────────────────────────────────
            //
            // The replace field's leading and trailing edges line up with the find field's
            // and with Done's, so the two rows read as one grid.
            replaceField.leadingAnchor.constraint(equalTo: queryField.leadingAnchor),
            replaceField.centerYAnchor.constraint(equalTo: replaceRowGuide.centerYAnchor),
            replaceField.trailingAnchor.constraint(lessThanOrEqualTo: replaceButton.leadingAnchor,
                                                   constant: -gap * 2),

            replaceButton.trailingAnchor.constraint(equalTo: replaceAllButton.leadingAnchor,
                                                    constant: -gap),
            replaceButton.centerYAnchor.constraint(equalTo: replaceRowGuide.centerYAnchor),

            replaceAllButton.trailingAnchor.constraint(
                equalTo: replaceAndFindButton.leadingAnchor, constant: -gap),
            replaceAllButton.centerYAnchor.constraint(equalTo: replaceRowGuide.centerYAnchor),

            replaceAndFindButton.trailingAnchor.constraint(equalTo: doneButton.trailingAnchor),
            replaceAndFindButton.centerYAnchor.constraint(equalTo: replaceRowGuide.centerYAnchor)
        ])

        // The fields take the slack and yield it back before any other control compresses.
        for field in [queryField, replaceField] as [NSControl] {
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        // Without a width floor the query field would collapse before the checkboxes gave
        // way.
        queryField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        // The replace field fills whatever the buttons leave; pinned, not merely bounded,
        // so it does not collapse to its empty intrinsic width.
        let replaceFieldWidth = replaceField.trailingAnchor.constraint(
            equalTo: replaceButton.leadingAnchor, constant: -Preferences.findBarControlSpacing * 2)
        replaceFieldWidth.priority = .defaultHigh
        replaceFieldWidth.isActive = true

        applyReplaceRowVisibility()
    }

    // MARK: Options Menu

    /// Builds the menu that hangs off the magnifying glass.
    ///
    /// `searchMenuTemplate` turns the glyph into a button and draws the chevron. Every
    /// search option lives here and nowhere else.
    ///
    /// The group labels are `NSMenuItem.sectionHeader(title:)` — AppKit's own construct for
    /// exactly this, rather than a disabled item dressed up to look like one. It is
    /// unselectable without being "disabled", and is skipped by keyboard navigation and
    /// VoiceOver's item list. A disabled item only LOOKED similar, and told assistive
    /// technology the wrong thing: that a real command was unavailable. They are titled as
    /// system menus title theirs, without a trailing colon.
    private func buildOptionsMenu() {
        // Kept off so the mode and recents items hold the enabled state set on them; the
        // section headers no longer depend on it.
        optionsMenu.autoenablesItems = false

        let ignoreCase = item(titled: "Ignore Case", action: #selector(ignoreCaseMenuItemChosen))
        optionsMenu.addItem(ignoreCase)
        ignoreCaseMenuItem = ignoreCase

        optionsMenu.addItem(.separator())
        optionsMenu.addItem(header(titled: "Match"))

        for mode in NoteFindMatchMode.allCases {
            let modeItem = item(titled: mode.title, action: #selector(matchModeChosen(_:)))
            // Carried on the item rather than looked up by title, so the mapping survives
            // the copy AppKit makes of this template when it presents the menu.
            modeItem.representedObject = mode.rawValue
            optionsMenu.addItem(modeItem)
            matchModeItems[mode] = modeItem
        }

        optionsItemCount = optionsMenu.numberOfItems

        syncOptionsMenuState()
        syncRecentsMenuSection()
        queryField.searchMenuTemplate = optionsMenu
    }

    // MARK: Recent Searches

    /// Records a query the person actually RAN, at the head of the rotating list.
    ///
    /// The find field's action fires on every keystroke, so recording there would fill the
    /// list with the prefixes of one word. The controller calls this only where a query
    /// is committed: stepping to a match, closing the bar, or ⌘E. Matching is
    /// case-insensitive; the newly recorded spelling wins.
    func recordRecentQuery(_ query: String) {
        guard FindRecentQueries.record(query) else { return }
        syncRecentsMenuSection()
    }

    /// Rebuilds the recent-searches section at the foot of the options menu.
    ///
    /// At the FOOT rather than the head so the options above keep one position as the list
    /// grows. Rebuilt in full rather than patched — at most seven items, changing only when
    /// a search is recorded.
    private func syncRecentsMenuSection() {
        while optionsMenu.numberOfItems > optionsItemCount {
            optionsMenu.removeItem(at: optionsMenu.numberOfItems - 1)
        }

        // Nothing run yet: no separator, no header, no empty placeholder.
        if !recentQueries.isEmpty {
            optionsMenu.addItem(.separator())
            optionsMenu.addItem(header(titled: "Recent Searches"))

            for query in recentQueries {
                let queryItem = item(titled: query, action: #selector(recentQueryChosen(_:)))
                // Carried on the item, not read back from its (possibly truncated) title.
                queryItem.representedObject = query
                optionsMenu.addItem(queryItem)
            }

            optionsMenu.addItem(.separator())
            optionsMenu.addItem(item(titled: "Clear Recent Searches",
                                     action: #selector(clearRecentQueries)))
        }

        // THE RE-ASSIGNMENT IS THE POINT, and why the recents never appeared before.
        //
        // `searchMenuTemplate` is not consulted when the menu is presented. The search
        // field's cell takes a COPY at the moment it is assigned and hands that copy to the
        // magnifying glass; mutating the template afterwards changes an object nothing
        // reads. The template built at `build()` time was assigned while the recents list
        // was still empty, so the glass kept showing the six options forever.
        //
        // Assigning the same object again is what makes the cell re-copy it. Cheap, and
        // this runs only when a query is actually recorded.
        queryField.searchMenuTemplate = optionsMenu
    }

    @objc private func recentQueryChosen(_ sender: NSMenuItem) {
        guard let chosen = sender.representedObject as? String else { return }
        query = chosen
        // Re-recorded so choosing an old query moves it back to the head.
        recordRecentQuery(chosen)
        onRecentQueryChosen?(chosen)
    }

    @objc private func clearRecentQueries() {
        guard FindRecentQueries.clear() else { return }
        syncRecentsMenuSection()
    }

    /// One menu item, titled in the bar's menu font. `attributedTitle` rather than a menu
    /// font, because AppKit copies this item before presenting it.
    private func item(titled title: String, action: Selector?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title,
                                                  attributes: [.font: Self.emphasisFont])
        if action != nil {
            item.target = self
            item.isEnabled = true
        }
        return item
    }

    /// One section header, in AppKit's own header style: the smaller, bold, secondary-color
    /// type every system menu uses for its section titles, untitled by any font of ours.
    private func header(titled title: String) -> NSMenuItem {
        NSMenuItem.sectionHeader(title: title)
    }

    /// Mirrors the current options onto the template's checkmarks. Called after every
    /// change, because the presented menu is a copy taken at the moment it opens.
    private func syncOptionsMenuState() {
        ignoreCaseMenuItem?.state = ignoresCase ? .on : .off
        for (mode, item) in matchModeItems { item.state = mode == matchMode ? .on : .off }
    }

    // MARK: Replace Row

    /// Shows or hides the replace row's controls. The bar's HEIGHT is the container's to
    /// change; this is only the contents.
    private func applyReplaceRowVisibility() {
        let showing = isShowingReplace
        for view in [replaceField, replaceButton, replaceAllButton, replaceAndFindButton] {
            view.isHidden = !showing
        }
    }

    // MARK: Status

    /// Sets the trailing readout, and enables or disables the controls that only mean
    /// something when there is something to step through.
    func showStatus(matchCount: Int, currentIndex: Int?, queryIsEmpty: Bool) {
        if queryIsEmpty {
            statusLabel.stringValue = ""
        } else if matchCount == 0 {
            statusLabel.stringValue = "Not found"
        } else if let currentIndex {
            statusLabel.stringValue = "\(currentIndex + 1) of \(matchCount)"
        } else {
            statusLabel.stringValue = "\(matchCount)"
        }

        statusLabel.textColor = (!queryIsEmpty && matchCount == 0)
            ? .systemRed
            : .secondaryLabelColor
        stepControl.isEnabled = matchCount > 0

        // "Replace" and "Replace & Find" need a current match; "All" needs only that some
        // exist.
        replaceButton.isEnabled = currentIndex != nil
        replaceAndFindButton.isEnabled = currentIndex != nil
        replaceAllButton.isEnabled = matchCount > 0
    }

    // MARK: Actions

    @objc private func queryFieldChanged() { onQueryChanged?(queryField.stringValue) }

    @objc private func stepControlClicked() {
        onStep?(stepControl.selectedSegment == 1)
    }

    /// Ignore Case chosen from the menu — the only place it can be chosen from.
    ///
    /// `syncOptionsMenuState` redraws the checkmark; `onOptionsChanged` re-runs the search
    /// so the change takes effect on the matches already on screen.
    @objc private func ignoreCaseMenuItemChosen() {
        ignoresCase.toggle()
        Preferences.findIgnoreCase = ignoresCase
        syncOptionsMenuState()
        onOptionsChanged?()
    }

    @objc private func matchModeChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = NoteFindMatchMode(rawValue: raw) else { return }
        guard mode != matchMode else { return }
        matchMode = mode
        Preferences.findMatchMode = mode
        syncOptionsMenuState()
        onOptionsChanged?()
    }

    @objc private func replaceToggled() {
        Preferences.findShowsReplace = isShowingReplace
        applyReplaceRowVisibility()
        onReplaceVisibilityChanged?()
        // Turning the row on moves the keyboard there; turning it off moves the keyboard
        // to the find field only if it was in the row being removed.
        if isShowingReplace {
            unsafe window?.makeFirstResponder(replaceField)
        } else if let responder = unsafe window?.firstResponder as? NSView,
                  responder === replaceField || responder.isDescendant(of: replaceField) {
            unsafe window?.makeFirstResponder(queryField)
        }
    }

    @objc private func replaceClicked() { onReplace?(.current) }
    @objc private func replaceAllClicked() { onReplace?(.all) }
    @objc private func replaceAndFindClicked() { onReplace?(.currentThenFind) }

    @objc private func doneClicked() { onDismiss?() }
}

// MARK: - NoteEditorContainer

/// The note body with the find bar above it.
///
/// The bar is a sibling of the scroll view, not an overlay: the scroll view's top is
/// pinned to the bar's bottom, and the bar's top to the container's, offset by its full
/// height while hidden. Animating that one constant from `-height` to `0` is the whole
/// slide. `masksToBounds` keeps the hidden bar from drawing over the toolbar it tucks
/// behind.
final class NoteEditorContainer: NSView {

    let scrollView: NSScrollView
    let textView: NoteTextView
    let findBar = NoteFindBar()
    let findController: NoteFindController

    /// The constraint the slide animates: the bar's top, at `0` when shown and at minus its
    /// own height when hidden. Assigned in `init` rather than declared alongside the other
    /// constraints because it is built from `self`.
    private var barTopConstraint: NSLayoutConstraint?

    /// The bar's height, which changes when its replace row is shown or hidden. Held
    /// because the hidden position is minus this value, so the two move together.
    private var barHeightConstraint: NSLayoutConstraint?

    /// Whether the note body is currently pinned to the light appearance. See
    /// `setBodyPinnedLight`.
    private var isBodyPinnedLight = false

    /// Kept only while the body is pinned: the system's appearance can change under a
    /// pinned bar, and the bar is following the system, so it has to be told.
    private var systemAppearanceObservation: NSKeyValueObservation?

    // MARK: Markdown Notes
    //
    // All nil / `.text` for a plain-text note, and never touched. Declared here because an
    // extension cannot hold storage; everything that uses them is in 23.20
    // MarkdownView.swift.

    /// The "View as" bar beneath the body. Present only for a Markdown note.
    var viewModeBar: NoteViewModeBar?

    /// The rendered, read-only view. Built the first time it is asked for.
    var markdownPane: NoteMarkdownPane?

    /// Handed to the pane when it is built, so Escape in it can close the note.
    weak var markdownStore: NoteStore?

    /// Covers the body with a spinner while a slow static rendering is on its way. See
    /// `NoteEditorContainer.showMarkdownLoadingIfStillWaiting`.
    var markdownLoadingView: NoteMarkdownLoadingView?

    /// Bumped by every view-mode switch, so a spinner scheduled for an earlier switch
    /// never appears for a later one.
    var markdownLoadingToken = 0

    /// The spinner took the keyboard from the editor it hid; it goes to whichever view
    /// replaces the spinner.
    var markdownLoadingTookKeyboard = false

    /// Which view of the note is showing. Changed only by `setViewMode(_:)`.
    var viewMode: NoteViewMode = .text

    /// Counts changes to the editor's characters, so the static view can tell its text is
    /// unchanged without comparing it — see `NoteMarkdownPane.show`.
    var markdownTextRevision = 0

    /// Pins the body's bottom edge — to the container, or to the view-mode bar once one is
    /// installed.
    var bodyBottomConstraint: NSLayoutConstraint?

    init(scrollView: NSScrollView, textView: NoteTextView) {
        self.scrollView = scrollView
        self.textView = textView
        self.findController = NoteFindController(textView: textView, findBar: findBar)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true

        findBar.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        addSubview(findBar)

        let top = findBar.topAnchor.constraint(equalTo: topAnchor,
                                               constant: -findBar.preferredHeight)
        barTopConstraint = top

        let height = findBar.heightAnchor.constraint(equalToConstant: findBar.preferredHeight)
        barHeightConstraint = height

        let bodyBottom = scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bodyBottomConstraint = bodyBottom

        NSLayoutConstraint.activate([
            findBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            height,
            top,

            scrollView.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bodyBottom
        ])

        findBar.isHidden = true
        // The replace row is a bar-height change, and the bar cannot change its own height.
        findBar.onReplaceVisibilityChanged = { [weak self] in self?.updateBarHeight() }
        findController.container = self
        textView.findController = findController

        NotificationCenter.default.addObserver(self, selector: #selector(scrollToTop),
                                               name: .nvNotesScrollToTop, object: nil)
    }

    /// View ▸ Scroll to Top: whichever of the note's views is showing glides to its top.
    /// The insertion point stays where it was, as Home leaves it in TextEdit.
    @objc private func scrollToTop() {
        guard unsafe window?.isKeyWindow == true else { return }
        let showing = viewMode == .markdown ? (markdownPane?.scrollView ?? scrollView) : scrollView
        showing.glideToTop()
    }

    /// Pins the find bar OUT of the light-appearance override, or hands it back.
    ///
    /// The SwiftUI `colorScheme` for "Always use a light background for notes" reaches this
    /// container and is inherited by everything beneath it, the find bar included — but the
    /// bar is chrome and follows the system. Inheritance cannot be declined halfway, so the
    /// bar is given the application's appearance directly. That is a fixed value, hence the
    /// observation, so a system switch to dark still reaches it. While the setting is off,
    /// the override is removed and inheritance resumes.
    func setBodyPinnedLight(_ pinned: Bool) {
        isBodyPinnedLight = pinned
        applyChromeAppearance()

        guard pinned else {
            systemAppearanceObservation = nil
            return
        }
        guard systemAppearanceObservation == nil else { return }
        systemAppearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.applyChromeAppearance() }
        }
    }

    /// The find bar, and a Markdown note's view-mode bar: the container's chrome, both of
    /// which follow the system whatever the body is pinned to.
    func applyChromeAppearance() {
        let appearance = isBodyPinnedLight ? NSApp.effectiveAppearance : nil
        findBar.appearance = appearance
        viewModeBar?.appearance = appearance
    }

    /// Grows or shrinks the bar to match its contents, pushing the note body with it.
    ///
    /// The hidden offset is kept equal to the new height so a bar toggled while closed
    /// stays invisible; only a bar that is currently OUT animates.
    private func updateBarHeight() {
        guard let heightConstraint = barHeightConstraint,
              let topConstraint = barTopConstraint else { return }
        let target = findBar.preferredHeight
        guard heightConstraint.constant != target else { return }

        guard isFindBarVisible else {
            heightConstraint.constant = target
            topConstraint.constant = -target
            return
        }
        slide { heightConstraint.animator().constant = target }
    }

    /// The bar's one animation: an ease-out over `Preferences.findBarSlideDuration`, with
    /// the layout pass inside it so the constraint change is what animates.
    private func slide(_ changes: () -> Void, completion: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Preferences.findBarSlideDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            changes()
            layoutSubtreeIfNeeded()
        } completionHandler: {
            guard let completion else { return }
            MainActor.assumeIsolated(completion)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Slides the bar in or out. Idempotent, so a second ⌘F while the bar is open does not
    /// re-run the animation.
    func setFindBarVisible(_ visible: Bool, animated: Bool = true) {
        guard let constraint = barTopConstraint else { return }
        guard visible != isFindBarVisible else { return }

        // Recorded BEFORE the animation, not in its completion handler: this is the state
        // every other decision is made against, and a close that takes a fifth of a second
        // to finish is closed from the moment it is asked for. Reading `isHidden` instead
        // meant a ⌘G arriving mid-slide saw an open bar, searched, re-highlighted, and then
        // had the completion handler hide the bar out from under its highlights.
        isFindBarVisible = visible

        // THE structural guarantee that no highlight outlives the bar.
        //
        // Every route that closes the find bar — Done, Escape from the bar, Escape from
        // the note body, ⌘F, a replace row toggle mid-close — arrives here, and this is
        // the moment the bar stops being on screen. Clearing anywhere else is clearing in
        // one of the routes; clearing here is clearing in all of them, including any added
        // later. Recorded before the animation, for the same reason `isFindBarVisible` is:
        // a close is closed from the moment it is asked for.
        if !visible { findController.clearHighlights() }

        if visible { findBar.isHidden = false }

        // Guarded on the state not having reversed again while the animation ran, so an
        // open that interrupts a close does not end with the bar hidden.
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.isFindBarVisible == visible else { return }
            if !visible { self.findBar.isHidden = true }
        }

        let target: CGFloat = visible ? 0 : -findBar.preferredHeight

        guard animated else {
            constraint.constant = target
            layoutSubtreeIfNeeded()
            finish()
            return
        }

        slide({ constraint.animator().constant = target }, completion: finish)
    }

    /// Whether the bar is open, as ASKED FOR rather than as currently drawn. See
    /// `setFindBarVisible`.
    private(set) var isFindBarVisible = false
}

// MARK: - NoteFindController

/// Owns the search: the query, the matches, which one is current, and the highlighting.
///
/// One of these exists at a time, because one note is open at a time — `NoteEditorView`
/// rebuilds its representable per note. That is what makes the menu commands able to reach
/// it through a notification without addressing anything.
@MainActor
final class NoteFindController: NSObject, NSSearchFieldDelegate, Loggable {
    nonisolated static let logTag = "[NoteFind]"

    private let textView: NoteTextView
    private let findBar: NoteFindBar
    private let highlighter: NoteFindHighlighter
    weak var container: NoteEditorContainer?

    private var matches: [NSRange] = []
    private var currentIndex: Int?

    init(textView: NoteTextView, findBar: NoteFindBar) {
        self.textView = textView
        self.findBar = findBar
        self.highlighter = NoteFindHighlighter(textView: textView)
        super.init()

        findBar.queryField.delegate = self
        // The replace field too, for Escape alone: with no delegate its Escape climbed the
        // responder chain and fell off the end with a beep, because the note's text view
        // — where Escape closes the bar — is the scroll view's child, a sibling of the bar
        // rather than an ancestor of it. Return there stays the field's own action.
        findBar.replaceField.delegate = self
        findBar.onQueryChanged = { [weak self] _ in self?.queryChanged() }
        findBar.onStep = { [weak self] forward in self?.step(forward: forward) }
        // An option change moves which text matches, not where the person is looking, so
        // it tracks — the same treatment a keystroke in the query field gets.
        findBar.onOptionsChanged = { [weak self] in self?.recompute(.track) }
        findBar.onDismiss = { [weak self] in self?.hide() }
        findBar.onReplace = { [weak self] scope in self?.replace(scope) }
        findBar.onRecentQueryChosen = { [weak self] query in
            guard let self else { return }
            self.writeToFindPasteboard(query)
            self.recompute(.step)
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleFindAction(_:)),
                           name: .nvNotesFindAction, object: nil)
        // The note's text can change under the search, so stale ranges would highlight the
        // wrong places. Recomputing is cheap next to the edit that caused it.
        center.addObserver(self, selector: #selector(handleTextChanged),
                           name: NSText.didChangeNotification, object: textView)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// Detaches from the note being torn down. Called from `dismantleNSView` — a
    /// controller left observing a dead text view would answer menu commands for a note no
    /// longer on screen.
    func detach() {
        NotificationCenter.default.removeObserver(self)
        highlighter.clear()
        findBar.onQueryChanged = nil
        findBar.onStep = nil
        findBar.onOptionsChanged = nil
        findBar.onDismiss = nil
        findBar.onReplace = nil
        findBar.onRecentQueryChosen = nil
        findBar.queryField.delegate = nil
        findBar.replaceField.delegate = nil
    }

    // MARK: Menu Commands

    @objc private func handleFindAction(_ notification: Notification) {
        // Scoped to the main window's editor. The Settings window is a separate NSWindow
        // with no note in it, and a find command sent while it is key belongs to nobody.
        guard unsafe textView.window?.isKeyWindow == true,
              let raw = notification.userInfo?[NoteFindAction.userInfoKey] as? String,
              let action = NoteFindAction(rawValue: raw) else { return }

        // A Markdown note's static view has no text the bar can search. Every find command
        // but one means "search this note", so each takes the note back to its editor and
        // then does what it would have done there — only after the switch has been drawn,
        // so the bar's slide is not competing with it. See
        // `NoteEditorContainer.switchToTextView(then:)`.
        //
        // The exception is ⌘E, "use selection": the selection it would take is the hidden
        // editor's, not the one on screen, so it does nothing here.
        if let container, container.viewMode == .markdown {
            guard action != .useSelection else { return }
            container.switchToTextView { [weak self] in self?.perform(action) }
            return
        }
        perform(action)
    }

    private func perform(_ action: NoteFindAction) {
        switch action {
        case .toggle: toggleVisibility()
        case .next: stepOrShow(forward: true)
        case .previous: stepOrShow(forward: false)
        case .useSelection: useSelectionForFind()
        }
    }

    // MARK: Showing and Hiding

    /// ⌘F. Closed → opens; open with the keyboard in the query field → closes, through
    /// `hide()` so the keyboard lands back on the current match as Escape and Done leave it;
    /// open with the keyboard elsewhere (the person searched, then went and worked in the
    /// body) → puts the keyboard back in the query field, so ⌘F is the way back to a search
    /// left open rather than a dismissal that has to be reopened.
    func toggleVisibility() {
        guard container?.isFindBarVisible == true else { show(); return }
        if isQueryFieldFocused { hide() } else { focusQueryField() }
    }

    /// Whether the query field owns the keyboard. A focused `NSTextField` is not itself
    /// the first responder — its field editor is, with the field as the editor's delegate.
    private var isQueryFieldFocused: Bool {
        guard let responder = unsafe findBar.window?.firstResponder else { return false }
        if responder === findBar.queryField { return true }
        return (responder as? NSTextView)?.delegate === findBar.queryField
    }

    func show() {
        container?.setFindBarVisible(true)
        // AFTER the bar is laid out: a search field handed a string while its frame is
        // empty measures its text against that empty frame.
        findBar.layoutSubtreeIfNeeded()
        adoptFindPasteboardIfUseful()
        // Recomputed on every showing: the note may have been edited or replaced since the
        // bar was last closed.
        recompute(.track)
        focusQueryField()
    }

    private func focusQueryField() {
        guard let window = unsafe findBar.window else { return }
        window.makeFirstResponder(findBar.queryField)
        findBar.queryField.currentEditor()?.selectAll(nil)
    }

    /// Hides the bar and returns the keyboard to the note, leaving the insertion point on
    /// the match that was current.
    ///
    /// `animated: false` is for the one caller that is replacing the view under the bar in
    /// the same frame — switching a Markdown note to its static view.
    func hide(animated: Bool = true) {
        guard container?.isFindBarVisible == true else { return }
        // Records the query the person typed and walked away from. See
        // `NoteFindBar.recordRecentQuery`.
        findBar.recordRecentQuery(findBar.query)

        // The one and only write of the note's selection, and the reason the search itself
        // never touches it: the keyboard is going back to the body, so the match being
        // looked at becomes the selection there. Drawn in the ordinary focused selection
        // color, exactly as TextEdit leaves a find — and ready to be typed over.
        //
        // Before `makeFirstResponder`, so the text view takes focus with the selection
        // already in place and draws it focused the first time.
        //
        // The viewport is NOT moved. Closing the bar is a dismissal, not a seek: the person
        // may have scrolled away from the match since, and the view stays where they left it.
        if let range = currentMatchRange {
            textView.setSelectedRange(range)
        }

        // Takes the highlights off as part of closing — see `setFindBarVisible`.
        container?.setFindBarVisible(false, animated: animated)

        // AFTER the close, not before: resigning the find field sends its action one last
        // time, and a clear that ran ahead of that would be undone by it.
        unsafe textView.window?.makeFirstResponder(textView)

        // The search is over. Left standing, these would let a later ⌘G step through ranges
        // measured against text that has since been edited. Repeated after the responder
        // change for the same reason.
        clearHighlights()
    }

    /// Hides the bar if it is open, and reports whether it did. Escape in the note body
    /// closes the find bar when one is open, and closes the NOTE otherwise — see
    /// `NoteTextView.cancelOperation`.
    @discardableResult
    func hideIfVisible() -> Bool {
        guard container?.isFindBarVisible == true else { return false }
        hide()
        return true
    }

    // MARK: Searching

    /// Empties the search and takes every highlight off. The single operation "there is
    /// no search on screen", so the drawn state and the match list can never disagree.
    func clearHighlights() {
        matches = []
        currentIndex = nil
        highlighter.clear()
    }

    private func queryChanged() {
        // An emptied field is a decision as much as a typed one. The field's action fires
        // on the clear button and on the keystroke that deletes the last character, so
        // this is where "I do not want that query any more" arrives — and if it did not
        // reach the pasteboard, the next ⌘F would hand the old query straight back (see
        // `adoptFindPasteboardIfUseful`), and the only way to be rid of it was a Return on
        // the empty field.
        if findBar.query.isEmpty {
            clearFindPasteboard()
        } else {
            writeToFindPasteboard(findBar.query)
        }
        recompute(.track)
    }

    /// The note's text changed. Almost always because the person is TYPING IN IT.
    ///
    /// `.leaveAlone` is the whole point: the matches and the count are refreshed, and the
    /// insertion point is left exactly where the typing put it. Revealing here would take
    /// the cursor away from the person mid-edit and hand their next keystroke to the
    /// highlighted match instead.
    @objc private func handleTextChanged() {
        guard container?.isFindBarVisible == true else { return }
        // A replace is driving this notification and will recompute itself, with the
        // `Reveal` the gesture actually calls for. Answering it here as well ran a second
        // full sweep of the document per replace — and, for Replace All on a large note,
        // over a match list that had just been rewritten. See `replace(_:)`.
        guard !isReplacing else { return }
        recompute(.leaveAlone)
    }

    /// Set for the duration of a replace, so the `NSText.didChangeNotification` that the
    /// edit posts is not answered twice. See `handleTextChanged`.
    private var isReplacing = false

    /// The note's body was replaced from the model (an external edit, reloaded by
    /// `updateNSView`), which posts no `NSText.didChangeNotification`, so the recompute is
    /// asked for explicitly.
    func noteBodyReplaced() {
        guard container?.isFindBarVisible == true else {
            highlighter.clear()
            return
        }
        recompute(.leaveAlone)
    }

    /// What a recompute is allowed to do to the note itself, beyond re-drawing highlights
    /// and re-counting.
    ///
    /// The distinction the find bar turns on: a search NEVER moves the insertion point.
    /// The note's selection belongs to the person typing in it, and is written exactly
    /// once — by `hide()`, on the way out.
    private enum Reveal {
        /// The person asked to be taken to a specific match: ‹ ›, Return, ⌘G. Scrolls it
        /// into view and flashes the find indicator over it, as TextEdit does.
        case step
        /// The query or an option changed, so the match being looked at may have moved.
        /// Scrolls it into view, without the flash — one per keystroke would strobe.
        case track
        /// The NOTE changed under the search. Re-highlight, re-count, touch nothing else.
        case leaveAlone
    }

    /// Re-runs the search and re-highlights.
    ///
    /// The current match is picked NEAREST the place of interest rather than restarting at
    /// the top, so refining a query does not throw the view back to the first match on
    /// every keystroke. That place is the match already being looked at while searching,
    /// and the person's own insertion point once they are back in the note.
    private func recompute(_ reveal: Reveal) {
        // Nothing may light the note while the bar is not on screen. The find field is an
        // NSSearchField, which sends its action on a timer and again when it ends editing,
        // so a keystroke's recompute can land AFTER the close it raced — re-applying the
        // highlights the close had just taken off, with no bar left on screen to explain
        // them. Every recompute passes through here, so this is the one place that has to
        // know it.
        guard container?.isFindBarVisible == true else {
            clearHighlights()
            return
        }

        // Read BEFORE `matches` is replaced: `currentMatchRange` is an index INTO that
        // array, and an old index into a new array is a valid subscript with the wrong
        // answer — the anchor would silently become an unrelated match.
        let anchor = reveal == .leaveAlone
            ? textView.selectedRange()
            : (currentMatchRange ?? textView.selectedRange())

        refreshMatches()
        currentIndex = NoteFindEngine.index(nearest: anchor, in: matches)

        applyCurrentMatch(reveal)
    }

    /// Re-runs the search after the match at `replaced` was rewritten as `replacement`,
    /// and sits on the first match AFTER the rewritten text.
    ///
    /// Not `recompute(.track)`, whose "nearest match" rule anchors on the START of the
    /// replaced range and so answers with the very next match — after which the step that
    /// Replace & Find performs went one further and skipped a match on every click. It
    /// also answered with a match INSIDE the replacement whenever the replacement
    /// contained the query ("a" replaced with "ab"), so a repeated Replace rewrote the
    /// same spot over and over rather than moving through the note. Resuming from the end
    /// of the replacement is what every other editor's Replace & Find does. Wraps to the
    /// first match when nothing follows, as stepping does.
    private func recompute(after replaced: NSRange, replacedBy replacement: String,
                           reveal: Reveal) {
        guard container?.isFindBarVisible == true else {
            clearHighlights()
            return
        }
        refreshMatches()
        let resumeAt = replaced.location + (replacement as NSString).length
        currentIndex = NoteFindEngine.firstIndex(in: matches) { $0.location >= resumeAt }
            ?? (matches.isEmpty ? nil : 0)
        applyCurrentMatch(reveal)
    }

    /// Replaces the match list with the query's matches in the note's current text. The
    /// current index is the caller's to choose: it is an index into the OLD list until
    /// something new is assigned.
    private func refreshMatches() {
        matches = NoteFindEngine.matches(of: findBar.query,
                                         in: textView.string as NSString,
                                         ignoreCase: findBar.ignoresCase,
                                         mode: findBar.matchMode)
    }

    /// Steps to the next or previous match. Beeps when there is nothing to step to.
    private func step(forward: Bool) {
        // Stepping commits the query. Recorded before the empty-matches guard, since a
        // query that found nothing is still one the person ran and may want back.
        findBar.recordRecentQuery(findBar.query)

        guard !matches.isEmpty else {
            NSSound.beep()
            return
        }
        let from = currentMatchRange ?? textView.selectedRange()
        currentIndex = NoteFindEngine.index(steppingFrom: from,
                                            through: matches,
                                            forward: forward)
        applyCurrentMatch(.step)
    }

    /// ⌘G with the bar closed opens it and searches, using the remembered query.
    private func stepOrShow(forward: Bool) {
        if container?.isFindBarVisible != true {
            adoptFindPasteboardIfUseful()

            guard !findBar.query.isEmpty else {
                show()
                return
            }
            container?.setFindBarVisible(true)
            findBar.layoutSubtreeIfNeeded()
            recompute(.leaveAlone)
            // Stepped from the insertion point, not from the match nearest it: that match
            // IS the next one when the caret sits before it, and stepping on from it
            // skipped it — ⌘G from the top of a note landed on the second match.
            currentIndex = nil
        }
        step(forward: forward)
    }

    /// ⌘E: take the note's current selection as the query, without opening the bar.
    private func useSelectionForFind() {
        let selection = textView.selectedRange()
        guard selection.length > 0 else { return }
        let text = (textView.string as NSString).substring(with: selection)
        findBar.query = text
        // ⌘E is one gesture, so the query is recorded here.
        findBar.recordRecentQuery(text)
        writeToFindPasteboard(text)
        if container?.isFindBarVisible == true { recompute(.track) }
    }

    /// Whether the current match was picked by the search (typing, an option change, a
    /// replace) and not yet stepped to. Return in the query field then lands on it instead
    /// of skipping it — otherwise typing "vanilla" and pressing Return showed 2 of 2.
    private var currentMatchIsUnvisited = false

    private var currentMatchRange: NSRange? {
        guard let currentIndex, currentIndex < matches.count else { return nil }
        return matches[currentIndex]
    }

    /// Pushes the computed state onto the view: highlights, status, and — only when the
    /// person asked to be taken somewhere — scrolling and the find indicator.
    ///
    /// The note's SELECTION is deliberately not written here. The current match is shown by
    /// its highlight alone (`Preferences.findCurrentMatchColor`), because selecting it while
    /// the keyboard is in the find bar draws the text view's UNFOCUSED selection over the
    /// top — a flat gray that buries the highlight it is meant to emphasize, in light and
    /// dark alike. The selection is placed on the match once, by `hide()`.
    private func applyCurrentMatch(_ reveal: Reveal) {
        // A match chosen by typing, an option change, or a replace is shown but not yet
        // gone to; a step goes to it. A note edit (`.leaveAlone`) changes neither.
        switch reveal {
        case .track: currentMatchIsUnvisited = true
        case .step: currentMatchIsUnvisited = false
        case .leaveAlone: break
        }
        highlighter.apply(matches: matches, current: currentIndex)
        findBar.showStatus(matchCount: matches.count,
                           currentIndex: currentIndex,
                           queryIsEmpty: findBar.query.isEmpty)

        guard reveal != .leaveAlone, let range = currentMatchRange else { return }
        textView.scrollRangeToVisible(range)
        // AppKit's own "here it is" gesture — the yellow bubble TextEdit flashes when you
        // step to a hit. Only on an explicit step: once per keystroke would strobe.
        if reveal == .step { textView.showFindIndicator(for: range) }
    }

    // MARK: Replacing
    //
    // Replace, Replace All, and Replace & Find all go through the text view's
    // `shouldChangeText` / `didChangeText` pair rather than writing storage directly,
    // which registers the change with the undo manager and posts the
    // `NSText.didChangeNotification` the editor saves on.

    /// A replace that did not happen always SAYS so — a beep, and a line in the log
    /// naming the reason. A button that is clicked and does nothing at all reads as
    /// broken, and a refusal that leaves no trace cannot be diagnosed afterwards.
    private func replace(_ scope: NoteFindBar.ReplaceScope) {
        let replacement = findBar.replacement

        switch scope {
        case .current, .currentThenFind:
            guard let range = currentMatchRange else {
                refuseReplace("no current match")
                return
            }
            switch replaceRanges([range], with: replacement) {
            case .refused:
                return
            case .changed:
                // The text changed, so every later match has moved. The match to sit on
                // next is the first one past the replacement — which for Replace & Find IS
                // the find, so no separate step follows (see `recompute(after:)` for the
                // match that step used to skip). Replace & Find commits the query the way
                // a step does; a plain Replace no more than typing one did.
                if scope == .currentThenFind { findBar.recordRecentQuery(findBar.query) }
                recompute(after: range, replacedBy: replacement,
                          reveal: scope == .currentThenFind ? .step : .track)
            case .unchanged:
                // The match already reads as the replacement. Replace alone has nothing
                // to do and says so; Replace & Find still finds — stepping is the second
                // half of that gesture, and walking a note whose matches are half done
                // already would otherwise stall on every finished one.
                guard scope == .currentThenFind else {
                    refuseReplace("the match already reads as the replacement")
                    return
                }
                step(forward: true)
            }

        case .all:
            guard !matches.isEmpty else {
                refuseReplace("no matches")
                return
            }
            switch replaceRanges(matches, with: replacement) {
            case .changed: recompute(.track)
            case .unchanged: refuseReplace("every match already reads as the replacement")
            case .refused: return
            }
        }
    }

    private enum ReplaceOutcome {
        /// The note was edited.
        case changed
        /// Nothing needed editing: every range already read as the replacement.
        case unchanged
        /// The edit could not be made; already reported through `refuseReplace`.
        case refused
    }

    private func refuseReplace(_ reason: String) {
        NSSound.beep()
        log("Replace refused: \(reason)")
    }

    /// Replaces `ranges` with `replacement`, as one undoable edit.
    ///
    /// The ranges are applied back to front so each replacement cannot shift the ones
    /// still to come. `shouldChangeTextInRanges` is asked once for all of them, so an undo
    /// of Replace All is a single step.
    ///
    private func replaceRanges(_ ranges: [NSRange], with replacement: String) -> ReplaceOutcome {
        guard !ranges.isEmpty else {
            refuseReplace("nothing to replace")
            return .refused
        }
        guard textView.isEditable else {
            refuseReplace("note is read-only")
            return .refused
        }

        // `didChangeText()` below posts the notification `handleTextChanged` observes. The
        // caller recomputes immediately afterwards, so this suppresses the duplicate.
        // Cleared unconditionally, including on every early return.
        isReplacing = true
        defer { isReplacing = false }

        // Back to front, and never overlapping. `NoteFindEngine` no longer produces
        // overlapping matches, but this is the one place in the app that writes the note's
        // storage directly, and applying two edits to the same characters is not a wrong
        // result — it is an `NSRangeException` that takes the process down with the note's
        // unsaved text. Cheap to make impossible here rather than trust a caller.
        let text = textView.string as NSString
        let documentLength = text.length
        var ordered: [NSRange] = []
        var alreadyReplaced = 0
        for range in ranges.sorted(by: { $0.location > $1.location }) {
            // Off the end: a range measured against text that has since been shortened.
            guard range.length > 0, NSMaxRange(range) <= documentLength else { continue }
            // Sorted descending, so `last` starts after this one; an end past that start
            // is an overlap.
            if let last = ordered.last, NSMaxRange(range) > last.location { continue }
            // Text that already reads as the replacement is left alone: rewriting it
            // changes nothing on screen, and would register an undo step for the nothing
            // it changed. A Replace All whose replacement is the query itself looked, from
            // the outside, like a button that did not work.
            guard text.substring(with: range) != replacement else {
                alreadyReplaced += 1
                continue
            }
            ordered.append(range)
        }
        guard !ordered.isEmpty else {
            guard alreadyReplaced > 0 else {
                refuseReplace("no match range fits the current text")
                return .refused
            }
            return .unchanged
        }

        let values = Array(repeating: replacement, count: ordered.count)
        let boxed = ordered.map { NSValue(range: $0) }

        guard textView.shouldChangeText(inRanges: boxed, replacementStrings: values) else {
            refuseReplace("the text view declined the change")
            return .refused
        }
        guard let storage = unsafe textView.textStorage else {
            refuseReplace("no text storage")
            return .refused
        }

        storage.beginEditing()
        for range in ordered {
            storage.replaceCharacters(in: range, with: replacement)
        }
        storage.endEditing()
        textView.didChangeText()
        return .changed
    }

    // MARK: Find Pasteboard
    //
    // The system-wide find string: read on ⌘F, written on change, so a query survives
    // switching to another application and back, and ⌘E here means the same as ⌘E
    // elsewhere.

    private func adoptFindPasteboardIfUseful() {
        guard findBar.query.isEmpty else { return }
        let pasteboard = NSPasteboard(name: .find)
        guard let string = pasteboard.string(forType: .string), !string.isEmpty else { return }
        findBar.query = string
    }

    /// Only ever called with a real query; an empty one is a clear, and is
    /// `clearFindPasteboard()` — from `queryChanged()`, where it can be told apart from
    /// "nothing to write".
    private func writeToFindPasteboard(_ string: String) {
        guard !string.isEmpty else { return }
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    /// The person emptied the field: the query is gone system-wide, so it does not come
    /// back on the next ⌘F here or ⌘G elsewhere.
    private func clearFindPasteboard() {
        NSPasteboard(name: .find).clearContents()
    }

    // MARK: NSSearchFieldDelegate

    /// Delegate to both fields in the bar. Escape closes the bar from either; the
    /// stepping keys are the QUERY field's alone — in the replace field, Return is the
    /// field's own action (Replace) and ⇧Tab is ordinary focus movement back to the query.
    func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        let isQueryField = control === findBar.queryField

        switch commandSelector {
        // ⇧Return arrives as `insertNewline:` with the shift flag set, so the direction is
        // read from the event. `insertBacktab:` (⇧Tab) steps backward too.
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertLineBreak(_:)):
            guard isQueryField else { return false }
            let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            // The first Return after the query changes goes TO the match already shown
            // rather than past it: typing only lit it, so Return is the "go there". See
            // `currentMatchIsUnvisited`.
            if !backwards, currentMatchIsUnvisited, currentMatchRange != nil {
                findBar.recordRecentQuery(findBar.query)
                applyCurrentMatch(.step)
                return true
            }
            step(forward: !backwards)
            return true

        case #selector(NSResponder.insertBacktab(_:)):
            guard isQueryField else { return false }
            step(forward: false)
            return true

        case #selector(NSResponder.cancelOperation(_:)):
            hide()
            return true

        default:
            return false
        }
    }
}
