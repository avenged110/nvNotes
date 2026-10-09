// MARK: - SearchField.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The unified search-and-title field, and the window toolbar that carries it.
//
// ONE field, one place to type: typing filters the list; typing a title that matches
// nothing and pressing Return creates that note; arrow keys move through the results
// without leaving the keyboard; Escape clears back to the full library.
//
// In the TITLEBAR
// ───────────────
// A custom-view `NSToolbarItem` hosting an `NSSearchField`, in a window using
// `NSWindow.ToolbarStyle.unified` with its title hidden — the macOS arrangement for a
// single-row title-and-toolbar band, which puts the field on the traffic lights' line
// rather than a strip below. Not an `NSTitlebarAccessoryViewController` (a separate second
// band) and not a hand-tinted content-view bar (guesses at the material, does not track
// key state, not vibrant). The window is pinned by CONTENT size (see
// MainWindowConfigurator), so `Preferences.windowHeight` describes the content area
// exactly.
//
// AppKit, not SwiftUI's TextField
// ───────────────────────────────
// The field must intercept ↑/↓ (move the list selection, not the insertion point), Return
// (create or open), and Escape (clear) while staying first responder. SwiftUI has no
// supported hook for this on a text field; `control(_:textView:doCommandBy:)` is the
// first-party AppKit mechanism for exactly it.

import AppKit
import Observation
import SwiftUI

// MARK: - MainWindowToolbar

/// Owns the main window's toolbar and the search field inside it.
///
/// One object rather than two: the toolbar exists solely to carry the field. Held for the
/// window's lifetime by MainWindowConfigurator's coordinator — `NSToolbar.delegate` is
/// unowned, so something must retain this.
@MainActor
final class MainWindowToolbar: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {

    private static let toolbarIdentifier = NSToolbar.Identifier("app.nvNotes.mainToolbar")
    private static let searchItemIdentifier = NSToolbarItem.Identifier("app.nvNotes.search")

    private let store: NoteStore
    private weak var field: NSSearchField?

    /// True while the store's value is being pushed INTO the field, so the resulting
    /// `controlTextDidChange` is not fed back into the store as if it were typed.
    private var isProgrammaticallyUpdating = false

    /// Set for the duration of one edit that REMOVES text, so the completion is not put
    /// straight back after being deleted. The rule: complete when characters were
    /// inserted, never when taken away. Deleting the highlighted remainder is how one
    /// refuses a suggestion, and it stays refused until something is typed again.
    private var isDeletingText = false

    /// Set when the text being deleted IS a live suggestion, rather than a character the
    /// person typed. Distinguishes refusing a completion from ordinary backspacing, which
    /// look identical by the time `controlTextDidChange` runs.
    private var isRefusingCompletion = false

    /// The SF Symbol currently in the field's search button, so the glyph is only swapped
    /// when it actually changes. See `updateActionGlyph()`.
    private var currentGlyphName = ""

    /// The last `store.explicitSelectionToken` this object acted on. Compared rather than
    /// merely observed, because the observation below fires for either of two properties
    /// and the response to them differs — see `applyDisplayText()`.
    private var lastSelectionToken: Int

    init(store: NoteStore) {
        self.store = store
        self.lastSelectionToken = store.explicitSelectionToken
        super.init()
        observeStoreText()

        // ⌘L and Escape come from the File menu, which cannot reach the field directly.
        // See `Notification.Name.nvNotesFocusSearchField`. Registered with `self` as the
        // observer so it is torn down automatically — a block token would need removing
        // from `deinit`, which cannot touch main-actor state.
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleFocusRequest),
            name: .nvNotesFocusSearchField, object: nil)
    }

    @objc private func handleFocusRequest() {
        claimKeyboard()
    }

    // MARK: - Installation

    /// Attaches the toolbar to `window` and puts the keyboard in the search field.
    ///
    /// Idempotent: re-running it on a window that already carries this toolbar does
    /// nothing, which matters because `updateNSView` re-applies window configuration on
    /// every SwiftUI update.
    func install(in window: NSWindow) {
        guard window.toolbar?.identifier != Self.toolbarIdentifier else { return }

        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false

        // `.unified` is what collapses the titlebar and the toolbar into a single band.
        // The title is hidden as well: with the field spanning the band there is nowhere
        // for a title to go, and "nvNotes" is already on the menu bar.
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden

        // The field is the app's primary control and should be usable the instant the
        // window opens, so it claims the keyboard once the toolbar has built its items.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let field = self?.field else { return }
                _ = window.makeFirstResponder(field)
            }
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.searchItemIdentifier]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.searchItemIdentifier]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == Self.searchItemIdentifier else { return nil }

        // A plain NSToolbarItem with a custom view, not NSSearchToolbarItem: the latter
        // clamps its field to 327pt regardless of `preferredWidthForSearchField`, and
        // `setMaxSize:` is unavailable on it. A custom view has no such cap — the toolbar
        // honors its Auto Layout width exactly — but it will move an over-wide item to the
        // overflow menu rather than shrink it, so the width is computed to fit. See
        // `Preferences.searchFieldWidth`.
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = ""
        item.paletteLabel = "Search"
        item.isNavigational = false

        let field = NSSearchField()
        configure(field)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(
            equalToConstant: Preferences.searchFieldWidth).isActive = true

        item.view = field
        self.field = field
        updateActionGlyph()
        return item
    }

    // MARK: - Field Configuration

    private func configure(_ field: NSSearchField) {
        field.delegate = self
        field.setAccessibilityLabel("Search or create a note")
        // `focusRingType` and the rest of the field's appearance are left alone: the
        // system draws this control correctly, with the standard focus ring, and attempts
        // to override the bezel fill do not line up with its real silhouette anyway.
        field.placeholderString = "Search or Create"
        field.font = .systemFont(ofSize: Preferences.searchFieldFontSize)
        // Filtering is driven by the delegate's controlTextDidChange, which fires earlier
        // than the field's action.
        field.sendsWholeSearchString = false
        field.sendsSearchStringImmediately = false

        // Remove the "recent searches" menu: it persists queries across launches, state
        // this app does not otherwise keep. The cancel button is LEFT in place — the
        // discoverable way to clear a query with the mouse, mirroring Escape.
        field.searchMenuTemplate = nil

        // Seeded with the SELECTED NOTE'S TITLE when the bootstrap already restored one,
        // not merely with the query.
        //
        // `NoteStore.bootstrap()` restores the last selection synchronously, before the
        // first frame, but it does not bump `explicitSelectionToken` — so the title used to
        // arrive only when `adopt()` bumped it a few frames later, and the field visibly
        // filled in behind an already-painted window. Reading the store here puts the same
        // string in before the first paint, and the later bump then finds the field already
        // correct and returns at `applyDisplayText`'s equality guard.
        field.stringValue = displayText
    }

    /// What the field should be showing right now: the open note's title, or the query when
    /// nothing is open.
    ///
    /// The field shows what is open when something is, and what is being looked for when
    /// nothing is. Shared by `configure` and `applyDisplayText` so the string the field
    /// starts life with and the string it is later corrected to cannot disagree.
    private var displayText: String {
        store.selectedNote?.title ?? store.searchText
    }

    // MARK: - Store → Field

    /// Mirrors the store into the field whenever something OTHER than typing changes what
    /// the field should say.
    ///
    /// Two properties are watched:
    ///
    /// * `searchText`, because creating or closing a note clears the query.
    /// * `explicitSelectionToken`, because a note selected on purpose puts its TITLE in the
    ///   field — the field shows what is open when something is, and what is being looked
    ///   for when nothing is.
    ///
    /// Observation's tracking is one-shot, so the registration is renewed on each
    /// delivery. `onChange` runs *before* the value is written, hence the hop before the
    /// read.
    private func observeStoreText() {
        withObservationTracking {
            _ = store.searchText
            _ = store.explicitSelectionToken
        } onChange: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyDisplayText()
                self.observeStoreText()
            }
        }
    }

    /// Puts the right string in the field: the selected note's title, or the query when
    /// nothing is selected.
    ///
    /// The token comparison keeps typing safe. Every keystroke re-runs the filter, which
    /// moves `selectedNote` onto whichever note the query now matches — so an
    /// unconditional "show the selected note's title" would overwrite what is being typed.
    /// The title is pushed in only when the person changed the selection: a click, an
    /// arrow key, a rename, a creation.
    private func applyDisplayText() {
        guard let field else { return }

        let token = store.explicitSelectionToken
        let selectionChanged = token != lastSelectionToken
        lastSelectionToken = token

        let text: String
        if selectionChanged, let title = store.selectedNote?.title {
            text = title
        } else if store.selectedNote == nil {
            // Nothing is open, so the field is a search box again and shows the query —
            // which is empty after a note is closed, leaving the placeholder.
            text = store.searchText
        } else {
            // A selection that did not change on purpose: leave the field alone.
            return
        }

        // Pushed in only when it differs: assigning stringValue resets the insertion point
        // to the end, which would disturb ordinary typing.
        guard field.stringValue != text else {
            updateActionGlyph()
            return
        }
        isProgrammaticallyUpdating = true
        field.stringValue = text
        isProgrammaticallyUpdating = false
        // The field's text just changed without a keystroke — a note was opened, created,
        // or closed — and the glyph is a function of that text.
        updateActionGlyph()
    }

    /// Puts the keyboard in the field and selects what is in it, so the next keystroke
    /// replaces the displayed title rather than appending to it.
    ///
    /// Behind ⌘L and Escape-from-the-body. Selecting the contents is what makes the
    /// gesture "search or create" rather than merely "focus the field": with a title
    /// showing, an insertion point at the end would continue that title instead of
    /// starting a new search.
    private func claimKeyboard() {
        guard let field, let window = unsafe field.window else { return }

        // Applied synchronously BEFORE the keyboard is taken. ⌘L leaves a note open, so
        // the field holds its title and selecting it is the point. Close Selected Note has
        // emptied the store, but the observation that clears the field runs a turn later —
        // so without this the closed note's title would flash highlighted and then vanish.
        applyDisplayText()
        window.makeFirstResponder(field)
        guard !field.stringValue.isEmpty else { return }
        field.currentEditor()?.selectAll(nil)
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard !isProgrammaticallyUpdating else { return }
        guard let field = obj.object as? NSSearchField else { return }

        // Emptying the field closes the note — covers the cancel button (which posts this
        // with an empty string) and deleting the last character by hand.
        // `closeSelectedNote()` rather than an empty query because closing also flushes
        // the pending body write and forgets the remembered note. The deletion flag is set
        // by `doCommandBy` just before AppKit performs the delete, and consumed here.
        let wasDeleting = isDeletingText
        let wasRefusing = isRefusingCompletion
        isDeletingText = false
        isRefusingCompletion = false

        guard !field.stringValue.isEmpty else {
            store.closeSelectedNote()
            updateActionGlyph()
            return
        }

        // Assigning `searchText` runs the filter synchronously (see NoteStore's class
        // comment), so results appear on the keystroke's own frame. The filter gets the
        // TYPED text, not the completed title — the completion below is chosen from the
        // filter's result, so it must run first.
        let typed = field.stringValue
        store.searchText = typed

        if !wasDeleting {
            applyCompletion(typed: typed, to: field)
        } else if wasRefusing {
            // The suggestion was turned down, so deselect — otherwise Return would mean
            // "go to this note" while the glyph says it would create one. After the
            // assignment above, since `searchText` re-runs the filter and it re-selects
            // the prefix match on its way through.
            store.select(nil)
        }
        updateActionGlyph()
    }

    // MARK: - Autocomplete
    //
    // Typing a prefix of a note's title fills the rest in behind the cursor, selected — so
    // ⌫/⌦ takes it away and → accepts it. This is what lets one field mean both "find
    // this" and "create this": the suggestion stands unless refused, and refusing is one
    // keystroke.

    /// Completes `typed` to the title of the note the filter settled on, leaving the added
    /// characters selected.
    ///
    /// The note is not chosen here: `store.searchText` was just assigned, running the
    /// filter, which already selected the prefix match (see
    /// `NoteFilter.autocompleteIndex`). The remainder keeps the title's own
    /// capitalization, and what was typed is left as typed — "emptyt" shows
    /// "emptytestNote1", not re-cased characters under the cursor.
    private func applyCompletion(typed: String, to field: NSSearchField) {
        guard let editor = field.currentEditor() else { return }

        // Only when the insertion point is at the very end with nothing selected — which is
        // what typing forward leaves behind. Editing in the middle of the query, or typing
        // over a selection that does not reach the end, is not a request to be completed.
        let typedLength = (typed as NSString).length
        let selection = editor.selectedRange
        guard selection.length == 0, selection.location == typedLength else { return }

        guard let title = store.selectedNote?.title else { return }
        let titleLength = (title as NSString).length
        guard titleLength > typedLength,
              title.lowercased().hasPrefix(typed.lowercased()) else { return }

        let remainder = (title as NSString).substring(from: typedLength)

        // `replaceCharacters(in:with:)` rather than assigning `stringValue`: a programmatic
        // field-editor edit posts no change notification, so this cannot re-enter and
        // re-filter on the completed title. The flag is set as a belt-and-braces measure.
        isProgrammaticallyUpdating = true
        editor.replaceCharacters(in: NSRange(location: typedLength, length: 0),
                                 with: remainder)
        editor.selectedRange = NSRange(location: typedLength,
                                       length: (remainder as NSString).length)
        isProgrammaticallyUpdating = false
    }

    /// Accepts the suggestion: the highlighted remainder becomes ordinary text with the
    /// insertion point after it. Behind →.
    ///
    /// The query is widened to the whole title, so the list narrows to the note that was
    /// being suggested — accepting a completion is the same as having typed it.
    private func acceptCompletion() -> Bool {
        guard let field, let editor = field.currentEditor() else { return false }
        guard editor.selectedRange.length > 0 else { return false }

        let full = field.stringValue
        editor.selectedRange = NSRange(location: (full as NSString).length, length: 0)
        store.searchText = full
        updateActionGlyph()
        return true
    }

    // MARK: - The Action Glyph
    //
    // The magnifying glass becomes a pencil exactly when Return would create a note rather
    // than open one, so the glyph is never a beat behind the key.

    /// Whether Return, right now, would create a note.
    ///
    /// Read from the FIELD, not the query: with a suggestion showing those differ, and the
    /// field is what the person is about to commit. `allNotes`, not `filteredNotes`: a
    /// title that already exists must not be created again whether or not the query shows
    /// it.
    ///
    /// Compared as the filename the title would become, since that is what creation
    /// actually checks: "a/b" is stored as "a-b", so with "a-b" in the library it would
    /// otherwise have created "a-b 2". A title that sanitizes to nothing ("...") cannot be
    /// created at all.
    private var wouldCreateNote: Bool {
        guard store.sourceFolderState == .ready else { return false }
        let title = NoteFileStore.sanitize(title: field?.stringValue ?? "")
        guard !title.isEmpty else { return false }
        return !store.allNotes.contains {
            $0.title.compare(title, options: .caseInsensitive) == .orderedSame
        }
    }

    /// Puts the right symbol in the field's search button.
    ///
    /// `NSSearchFieldCell.searchButtonCell` is the supported way to reach the glyph;
    /// replacing its image is all this needs, since the gesture it advertises is Return.
    /// The image is a template, so AppKit tints it for the current appearance.
    private func updateActionGlyph() {
        guard let field,
              let button = (field.cell as? NSSearchFieldCell)?.searchButtonCell else { return }

        let creating = wouldCreateNote
        let name = creating ? "note.text.badge.plus" : "magnifyingglass"
        guard name != currentGlyphName else { return }
        currentGlyphName = name

        let image = NSImage(systemSymbolName: name,
                            accessibilityDescription: creating ? "Create note" : "Search")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(
                pointSize: Preferences.searchGlyphPointSize, weight: .regular))
        image?.isTemplate = true
        button.image = image
        // Set for both states so the glyph does not revert to the stock magnifier for as
        // long as the button is held down.
        button.alternateImage = image

        // On current macOS the glyph is drawn by a real NSButton subview, which copies the
        // cell's image only when it next rebuilds — for an existing field, on a window key
        // change. Without writing through to that subview, the pencil appeared only after
        // switching away and back.
        if let searchButton = liveSearchButton(in: field) {
            searchButton.image = image
            searchButton.alternateImage = image
            searchButton.needsDisplay = true
        }

        field.needsDisplay = true
    }

    /// The NSButton subview currently drawing the field's search glyph, if the field has
    /// one.
    ///
    /// Located by GEOMETRY, not name: `searchButtonRect(forBounds:)` says where the button
    /// goes, and the subview in that rect is the one to write to. Nothing private is
    /// touched; a future layout without a subview finds nothing here and the cell draws.
    private func liveSearchButton(in field: NSSearchField) -> NSButton? {
        guard let cell = field.cell as? NSSearchFieldCell else { return nil }
        let target = cell.searchButtonRect(forBounds: field.bounds)
        guard !target.isEmpty else { return nil }

        return field.subviews.compactMap { $0 as? NSButton }.first {
            $0.frame.intersects(target.insetBy(dx: 1, dy: 1))
        }
    }

    func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {

        switch commandSelector {

        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true

        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true

        case #selector(NSResponder.moveRight(_:)):
            // → accepts the suggestion, but only when there is one; otherwise it falls
            // through to the field's own cursor movement.
            return acceptCompletion()

        case #selector(NSResponder.deleteBackward(_:)),
             #selector(NSResponder.deleteForward(_:)):
            // Not handled — only noted. AppKit's delete removes the highlighted remainder
            // and leaves what was typed; the flag stops `controlTextDidChange` suggesting
            // it again. See `isDeletingText`.
            isDeletingText = true
            // A delete on the highlighted remainder is a refusal, not a query edit. Noted
            // before AppKit performs the delete — afterwards the two are indistinguishable.
            isRefusingCompletion = (field?.currentEditor()?.selectedRange.length ?? 0) > 0
            return false

        case #selector(NSResponder.insertNewline(_:)):
            // Return on a title that does not exist creates it; on one that does, it moves
            // the keyboard into the body. The test is `wouldCreateNote` — the same
            // property the glyph is drawn from, so pencil and key never disagree — which
            // is false when there is no folder to create into, so Return then falls
            // through to the body rather than failing at the filesystem.
            if wouldCreateNote {
                // What gets created is what is ON SCREEN. The store creates from
                // `searchText`, so square the two up first.
                store.searchText = field?.stringValue ?? store.searchText
                Task { await store.createNote() }
            } else {
                focusEditor()
            }
            return true

        case #selector(NSResponder.cancelOperation(_:)):
            // Escape clears the field, closing whatever note is open — the same as the
            // cancel button and File ▸ Close Selected Note. The field's text is checked
            // alongside the query because with a note open the field shows its TITLE while
            // the query may be empty. With nothing in either, the key is passed through.
            guard !store.searchText.isEmpty || !(field?.stringValue.isEmpty ?? true) else {
                return false
            }
            store.closeSelectedNote()
            field?.stringValue = ""
            updateActionGlyph()
            return true

        case #selector(NSResponder.insertTab(_:)):
            focusEditor()
            return true

        default:
            return false
        }
    }

    /// Moves the store's selection `offset` rows through the filtered list, clamped to its
    /// bounds — holding ↓ comes to rest at the end rather than cycling.
    private func moveSelection(by offset: Int) {
        let notes = store.filteredNotes
        guard !notes.isEmpty else { return }

        let currentIndex = store.selectedNote.flatMap { selected in
            notes.firstIndex { $0 === selected }
        }
        // With nothing selected, ↓ enters at the top and ↑ at the bottom.
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + offset, 0), notes.count - 1)
        } else {
            nextIndex = offset > 0 ? 0 : notes.count - 1
        }
        store.select(notes[nextIndex])
    }

    /// Moves the keyboard into the note body.
    ///
    /// The editor is found by walking the window's view tree for the app's own NSTextView
    /// subclass: SwiftUI creates and destroys it as the selection changes, so a stored
    /// reference would routinely be stale.
    private func focusEditor() {
        guard let window = unsafe field?.window else { return }
        guard let editor = Self.findEditor(in: window.contentView) else { return }
        window.makeFirstResponder(editor)
    }

    private static func findEditor(in view: NSView?) -> NoteTextView? {
        guard let view else { return nil }
        if let editor = view as? NoteTextView { return editor }
        for subview in view.subviews {
            if let found = findEditor(in: subview) { return found }
        }
        return nil
    }
}
