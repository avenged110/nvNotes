// MARK: - NotesListView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The vertically-scrolling notes list on the left side of the window.
//
// Architecture: an NSViewRepresentable owning an NSTableView directly, each row's content
// hosted as SwiftUI inside a reused NSView cell.
//
// NSTableView rather than SwiftUI's List
// ─────────────────────────────────────
// Cell reuse. A SwiftUI List keeps a view per row alive; NSTableView keeps roughly one
// screenful and recycles them, which is the difference between twenty thousand notes
// scrolling and not. It also gives exact row height, which every scroll computation here
// relies on as pure arithmetic over `Preferences.rowHeight`.
//
// Selection is owned by NoteStore, not the table: the table reflects `store.selectedNote`
// and reports clicks back, and the search field's arrow keys drive the same property (see
// 21.00 SearchField.swift), so keyboard and mouse selection stay in step. Rows are
// `NSTableCellView`s whose labels resolve their colors against the row's background style
// at draw time, so a selection change needs no re-render here — see the 22.10
// NoteRow.swift header.

import AppKit
import SwiftUI

// MARK: - NotesListView

struct NotesListView: View {
    @Environment(NoteStore.self) private var store

    /// Read here so changing the setting invalidates this body and reaches
    /// `updateNSView`, which re-badges the rows on screen.
    @AppStorage(Preferences.noteBadgeVisibilityKey)
    private var badgeVisibility: NoteBadgeVisibility = .markdownOnly
    @AppStorage(Preferences.showNoteBadgesKey)
    private var showsBadges = false

    var body: some View {
        NotesTableRepresentable(
            notes: store.filteredNotes,
            contentRevision: store.listContentRevision,
            searchText: store.searchText,
            createdNote: store.lastCreatedNote,
            selectedNote: store.selectedNote,
            badges: badgeVisibility.effective(showing: showsBadges),
            today: CurrentDay.shared.today,
            store: store)
    }
}

// MARK: - NotesTableRepresentable

private struct NotesTableRepresentable: NSViewRepresentable {

    let notes: [Note]
    /// `NoteStore.listContentRevision`. Never read: its changing is what makes SwiftUI
    /// call `updateNSView` when a row's content changed and nothing else here did.
    let contentRevision: Int
    /// The query `notes` was filtered by. A structural change under an unchanged query is
    /// a note being added or removed, and is animated; one that comes with a new query is
    /// the list being refiltered as the person types, and is not. See `updateNSView`.
    let searchText: String
    /// `NoteStore.lastCreatedNote`. Its row is always animated in, even when the same
    /// update refilters the list. See `updateNSView`.
    let createdNote: Note?
    let selectedNote: Note?

    /// Which notes show a file-type badge. See `NoteBadgeVisibility`.
    let badges: NoteBadgeVisibility

    /// `CurrentDay.shared.today`. Read in `NotesListView.body`, so the list is updated when
    /// the day turns — and only then — and `updateNSView` re-dates the rows on screen: a
    /// note from "today" has to go from a time to a date at midnight.
    let today: Date

    let store: NoteStore

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {

        var notes: [Note] = []

        /// The query the current `notes` were filtered by. See `searchText`.
        var searchText = ""

        /// The created note whose row has already been animated in, so it animates once.
        weak var animatedCreatedNote: Note?

        /// Mirrors the badge preference, for the rows `tableView(_:viewFor:row:)` builds.
        var badges: NoteBadgeVisibility = .off

        /// The day the rows on screen were dated against. See `NotesTableRepresentable.today`.
        var today: Date = .distantPast
        var store: NoteStore?
        weak var tableView: NoteTableView?

        /// The note whose title is currently being renamed inline. Held here rather than
        /// on the cell because cells are recycled: a row scrolled out of view and back
        /// gets a different cell, and this is what tells the new one to resume the edit.
        var editingNoteID: UUID?

        /// Suppresses `tableViewSelectionDidChange` while the table is being reloaded or
        /// programmatically re-selected. Without it, a reload's transient empty selection
        /// would be reported back to the store as the person deselecting everything.
        private var isSuppressingSelectionCallback = false

        func withSuppressedCallbacks(_ body: () -> Void) {
            isSuppressingSelectionCallback = true
            body()
            isSuppressingSelectionCallback = false
        }

        override init() {
            super.init()
            // File ▸ Rename. Observed here, not read as a view input — a view input only
            // arrives on a SwiftUI update pass, which a menu command cannot force. See
            // `Notification.Name.nvNotesToggleRename`. Registered with `self` as the
            // observer so it is torn down automatically.
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleToggleRename),
                name: .nvNotesToggleRename, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleScrollToTop),
                name: .nvNotesScrollToTop, object: nil)
        }

        /// View ▸ Scroll to Top with no note open: the list glides to its top. With a note
        /// open the note's body is the one that scrolls (see `NoteEditorContainer`).
        @objc private func handleScrollToTop() {
            guard let tableView, unsafe tableView.window?.isKeyWindow == true,
                  store?.selectedNote == nil else { return }
            tableView.enclosingScrollView?.glideToTop()
        }

        /// Watches the list's height and its viewport's, which together decide whether
        /// Scroll to Top has anywhere to go. See `NoteStore.isNotesListScrollable`.
        func observeListScrollability(of scrollView: NSScrollView) {
            guard let tableView else { return }
            for view in [tableView, scrollView.contentView] as [NSView] {
                view.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(updateListScrollability),
                    name: NSView.frameDidChangeNotification, object: view)
            }
            updateListScrollability()
        }

        /// Deferred a turn when it changes: frame changes arrive inside layout and SwiftUI
        /// updates, where writing observable store state is a write during a read.
        @objc func updateListScrollability() {
            guard let tableView, let clipView = tableView.enclosingScrollView?.contentView else { return }
            let scrollable = tableView.frame.height > clipView.bounds.height + 0.5
            guard store?.isNotesListScrollable != scrollable else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let store = self?.store, store.isNotesListScrollable != scrollable else { return }
                    store.isNotesListScrollable = scrollable
                }
            }
        }

        @objc private func handleToggleRename() {
            // Scoped to the main window, which is the only one with a list in it. The
            // Settings window is a separate NSWindow, and ⌘R while it is key belongs to
            // nobody.
            guard unsafe tableView?.window?.isKeyWindow == true else { return }
            toggleRenameOfSelectedNote()
        }

        /// Enters inline edit mode on the selected note's row, or leaves it if that row is
        /// already editing.
        ///
        /// Leaving COMMITS, as clicking away and Return both do — exiting by the entry key
        /// should not be the one route that discards what was typed.
        func toggleRenameOfSelectedNote() {
            if editingNoteID != nil {
                commitEditingInProgress()
                return
            }
            guard let store, let selected = store.selectedNote,
                  let row = notes.firstIndex(where: { $0 === selected }) else { return }
            beginEditing(row: row)
        }

        /// Ends the edit in progress the way Return does: the field's text is committed and
        /// the row goes back to being a label.
        private func commitEditingInProgress() {
            guard let editingID = editingNoteID, let tableView,
                  let row = notes.firstIndex(where: { $0.id == editingID }),
                  let cell = tableView.view(atColumn: 0, row: row,
                                            makeIfNecessary: false) as? NoteRowCell else {
                // No live cell to read the typed text from — the row was recycled out from
                // under the edit. Nothing to commit, so this is just an exit.
                endEditing()
                return
            }
            cell.commitEditing()
        }

        // MARK: Data Source

        func numberOfRows(in tableView: NSTableView) -> Int { notes.count }

        func tableView(_ tableView: NSTableView,
                       viewFor tableColumn: NSTableColumn?,
                       row: Int) -> NSView? {
            guard row >= 0, row < notes.count else { return nil }
            let note = notes[row]

            let cell = (tableView.makeView(withIdentifier: NoteRowCell.reuseIdentifier,
                                           owner: self) as? NoteRowCell)
                ?? {
                    let fresh = NoteRowCell()
                    fresh.identifier = NoteRowCell.reuseIdentifier
                    return fresh
                }()

            cell.onCommitTitle = { [weak self] newTitle in
                self?.commitRename(of: note, to: newTitle)
            }
            cell.onCancelTitle = { [weak self] in
                self?.endEditing()
            }
            cell.configure(note: note, badges: badges)

            // A row that was being renamed when it got reconfigured — recycled back into
            // view, or refreshed by a rescan — resumes its edit. `beginEditing` is a no-op
            // on a cell already editing, so this is safe on every pass.
            if editingNoteID == note.id { cell.beginEditing() }

            return cell
        }

        // MARK: Delegate

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            Preferences.rowHeight
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSuppressingSelectionCallback else { return }
            guard let tableView else { return }
            selectNote(at: tableView.selectedRow)
        }

        /// Opens the note at `row` — the one path every selection takes, whether from the
        /// table's own selection change (keyboard, or a click on release) or from
        /// `NoteTableView.onPrimaryClick` on the press. Re-entry with the note already
        /// selected is a no-op in the store, which is what makes the press and the release
        /// safe to both report the same click.
        func selectNote(at row: Int) {
            guard let store, row >= 0, row < notes.count else { return }

            // Selecting a different note ends any rename in progress on the old one — by
            // COMMITTING it, as clicking anywhere else does and as Finder does. Ending it
            // bare threw the typed name away: the press reaches here before the field
            // editor resigns, so the deferred commit then found no edit left to commit.
            if editingNoteID != nil, editingNoteID != notes[row].id { commitEditingInProgress() }

            store.select(notes[row])
        }

        // MARK: Inline Renaming

        /// Begins editing the title of the row at `row`. Driven by the table's
        /// double-click action and by the contextual menu's Rename item.
        ///
        /// The live cell is asked to begin editing directly rather than reloaded into an
        /// editing state, so the existing label turns into a field in place rather than
        /// the row's views being destroyed and rebuilt.
        func beginEditing(row: Int) {
            guard row >= 0, row < notes.count else { return }
            let note = notes[row]
            guard editingNoteID != note.id else { return }
            guard let tableView else { return }

            endEditing()
            // An off-screen row has no cell to take the keyboard, so scroll it into view
            // first — otherwise the rename works only when the selected row is visible.
            tableView.scrollRowToVisible(row)
            editingNoteID = note.id
            (tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NoteRowCell)?
                .beginEditing()
        }

        func endEditing() {
            guard let editingID = editingNoteID else { return }
            editingNoteID = nil

            // A click that dismisses the rename field is still a click AppKit counts
            // toward the next: a following click within the double-click interval arrives
            // as clickCount 2 and would open edit mode on one visible click. Double-click
            // actions are suppressed for that interval.
            tableView?.suppressDoubleClickAfterEdit()

            if let tableView, let row = notes.firstIndex(where: { $0.id == editingID }),
               let cell = tableView.view(atColumn: 0, row: row,
                                         makeIfNecessary: false) as? NoteRowCell {
                cell.endEditing()
            }

            // Editing ended, so the keyboard belongs back to the table rather than to a
            // field that has just stopped being one — but ONLY when the keyboard has not
            // already gone somewhere outside the list.
            //
            // An edit ends by Return, Escape and ⌘R, where the keyboard is still on the
            // row and the table is where it should land. It also ends because the person
            // CLICKED somewhere else entirely — into the note body, or into the search
            // field. That click has already moved the first responder, and
            // `controlTextDidEndEditing` only arrives a run-loop turn later (it is
            // deferred; see `NoteRowCell.controlTextDidEndEditing`) and commits through
            // here. Reclaiming unconditionally yanked the keyboard back to the list one
            // turn after the person had deliberately put it somewhere else.
            if let tableView, let window = unsafe tableView.window,
               Self.keyboardIsStillInTheList(window: window, tableView: tableView) {
                window.makeFirstResponder(tableView)
            }
        }

        /// Whether the window's first responder is still the list, something inside it, or
        /// nothing at all — as opposed to a control elsewhere that has just taken the
        /// keyboard for itself.
        private static func keyboardIsStillInTheList(window: NSWindow,
                                                     tableView: NSTableView) -> Bool {
            guard let responder = window.firstResponder else { return true }
            // The window itself is what holds the keyboard when nothing else does.
            if responder === window { return true }
            guard let view = responder as? NSView else { return false }
            if view.isDescendant(of: tableView) { return true }
            // The shared field editor is owned by the WINDOW, not by the control it is
            // serving, so it is never a descendant of the row. Its delegate is that
            // control, which is — for the row being renamed.
            if let fieldEditor = view as? NSTextView, fieldEditor.isFieldEditor {
                return (fieldEditor.delegate as? NSView)?.isDescendant(of: tableView) ?? false
            }
            return false
        }

        /// Closes the note and hands the keyboard back to the search field. Raised by
        /// Escape on the list — see `NoteTableView.cancelOperation`.
        func closeSelectedNote() {
            // Only with a note open: Escape on a list that merely has a query typed is
            // left alone, rather than clearing the query out from under the person.
            guard let store, store.selectedNote != nil else { return }
            store.closeSelectedNoteAndFocusSearchField()
        }

        private func commitRename(of note: Note, to newTitle: String) {
            endEditing()
            let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != note.title else { return }
            guard let store else { return }
            Task { await store.rename(note, to: trimmed) }
        }

        // MARK: Contextual Menu

        /// Builds the menu for a secondary click on the row at `row`.
        ///
        /// The items, order, and key equivalents are the File menu's note actions verbatim
        /// — Rename, Reveal in Finder, Edit With, Convert to…, Close Selected Note, Delete —
        /// calling the same store methods. The key equivalents are shown but unhandled, so the menu teaches them
        /// rather than competing for them.
        ///
        /// The clicked row is selected first, so every item acts on the note under the
        /// pointer. Selecting through the table routes back through
        /// `tableViewSelectionDidChange`, so store, editor, and list move together as for
        /// a left click.
        func contextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < notes.count, let store else { return nil }
            let note = notes[row]

            if let tableView, tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }

            let menu = NSMenu()

            menu.addItem(NoteActionMenuItem(title: "Rename",
                                            keyEquivalent: "r",
                                            keyEquivalentModifierMask: .command) { [weak self] in
                // The row was selected above, so this and File ▸ Rename act on the same
                // note and are the same toggle.
                self?.toggleRenameOfSelectedNote()
            })

            menu.addItem(NoteActionMenuItem(title: "Reveal in Finder",
                                            keyEquivalent: "r",
                                            keyEquivalentModifierMask: [.command, .shift]) {
                NSWorkspace.shared.activateFileViewerSelecting([note.url])
            })

            menu.addItem(EditWithMenuItem(store: store, note: { note }))

            // Worded from the note's format now; the menu is built afresh on every
            // showing, so it is never stale.
            let convertTarget = note.format.other
            menu.addItem(NoteActionMenuItem(title: convertTarget.convertMenuTitle,
                                            keyEquivalent: "c",
                                            keyEquivalentModifierMask: [.command, .option]) {
                Task { await store.convert(note, to: convertTarget) }
            })

            menu.addItem(NoteActionMenuItem(title: "Close Selected Note",
                                            keyEquivalent: "d",
                                            keyEquivalentModifierMask: .command) { [weak self] in
                self?.closeSelectedNote()
            })

            menu.addItem(NoteActionMenuItem(title: "Delete",
                                            keyEquivalent: "\u{7F}",
                                            keyEquivalentModifierMask: .command) {
                Task { await store.delete(note) }
            })

            return menu
        }

        // MARK: Selection Appearance

        /// Moves the table's selection to `note` without reporting the change back to the
        /// store — used when the store is the one that changed the selection.
        ///
        /// `animatedScroll` glides the list to the row over `scrollDuration` instead of
        /// jumping there. Used for a new note that joined the list off screen.
        func syncSelection(to note: Note?, animatedScroll: Bool = false) {
            guard let tableView else { return }
            guard let note, let row = notes.firstIndex(where: { $0 === note }) else {
                withSuppressedCallbacks { tableView.deselectAll(nil) }
                return
            }
            guard tableView.selectedRow != row else { return }
            withSuppressedCallbacks {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                scrollToReveal(row: row, animated: animatedScroll)
            }
        }

        /// How long the glide to an off-screen new note takes. Fixed rather than scaled by
        /// distance: from far down a long list, a distance-scaled glide would drag on, and
        /// the content it passes over is a blur either way.
        static let scrollDuration: TimeInterval = 0.2

        /// Whether any part of the first row, or the padding above it, is on screen.
        var isFirstRowShowing: Bool {
            guard let tableView, !notes.isEmpty else { return false }
            return tableView.visibleRect.minY < tableView.rect(ofRow: 0).maxY
        }

        /// Scrolls the least distance that brings `row` fully into view, as
        /// `scrollRowToVisible` does — except that the first row is revealed together with
        /// the padding above it, all the way to the top of the list. `scrollRowToVisible`
        /// stops at the row's own edge, leaving the inset style's top padding cut off.
        func scrollToReveal(row: Int, animated: Bool) {
            guard let tableView, let scrollView = tableView.enclosingScrollView else { return }
            let clipView = scrollView.contentView
            let rowRect = tableView.rect(ofRow: row)
            let visible = clipView.bounds
            var origin = visible.origin
            if row == 0 || rowRect.minY < visible.minY {
                origin.y = row == 0 ? 0 : rowRect.minY
            } else if rowRect.maxY > visible.maxY {
                origin.y = rowRect.maxY - visible.height
            } else {
                return
            }
            // Clamped to the document, so the glide never overshoots into the elastic band.
            let maxY = max(0, tableView.frame.height - visible.height)
            origin.y = min(max(origin.y, 0), maxY)
            guard origin.y != visible.origin.y else { return }

            guard animated else {
                clipView.setBoundsOrigin(origin)
                scrollView.reflectScrolledClipView(clipView)
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.scrollDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(origin)
            }
            // Keeps the overlay scroller in step with the glide.
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // MARK: - NSViewRepresentable

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.scrollerStyle = .overlay
        // Prevent macOS from overwriting contentInsets with its own safe-area values,
        // which would double the gap below the titlebar band.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
        // Layer-backed rendering for smooth compositing.
        scrollView.wantsLayer = true
        scrollView.layerContentsRedrawPolicy = .onSetNeedsDisplay

        let tableView = NoteTableView()
        // Do NOT set wantsLayer on the table view: layer-backed, reloadData does not
        // synchronously repaint the bitmap, so stale row backgrounds show below the new
        // content boundary after a deletion. The scroll view's own layer is enough for
        // compositing.
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = true
        // NSTableView fills its whole frame with row backgrounds, including the band below
        // the last row. Matching the table background to the first stripe color makes that
        // band invisible.
        tableView.backgroundColor = NSColor.alternatingContentBackgroundColors[0]
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.headerView = nil
        tableView.rowHeight = Preferences.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = []
        tableView.rowSizeStyle = .custom
        tableView.floatsGroupRows = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("note"))
        column.isEditable = false
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator

        // Double-click begins an inline rename, wired through the table's own doubleAction:
        // NSTableView runs a blocking event-tracking loop in mouseDown and consumes the
        // follow-up events, so a gesture-recognizer double-click never fires.
        tableView.target = tableView
        tableView.doubleAction = #selector(NoteTableView.handleDoubleClick(_:))
        tableView.onDoubleClick = { [weak coordinator = context.coordinator] row in
            coordinator?.beginEditing(row: row)
        }
        tableView.onContextMenu = { [weak coordinator = context.coordinator] row in
            coordinator?.contextMenu(forRow: row)
        }
        tableView.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.closeSelectedNote()
        }
        tableView.onPrimaryClick = { [weak coordinator = context.coordinator] row in
            coordinator?.selectNote(at: row)
        }
        // The WINDOW's undo manager, asked of the window itself. A view's `undoManager`
        // walks the responder chain, and the SwiftUI hosting view on that chain can answer
        // with a manager of its own — one Edit ▸ Undo never looks at.
        store.windowUndoManagerProvider = { [weak tableView] in
            unsafe tableView?.window?.undoManager
        }

        scrollView.documentView = tableView

        let coordinator = context.coordinator
        coordinator.tableView = tableView
        coordinator.store = store
        coordinator.notes = notes
        coordinator.searchText = searchText
        coordinator.animatedCreatedNote = createdNote
        coordinator.badges = badges
        coordinator.today = today

        coordinator.withSuppressedCallbacks { tableView.reloadData() }
        coordinator.syncSelection(to: selectedNote)
        coordinator.observeListScrollability(of: scrollView)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NoteTableView else { return }
        let coordinator = context.coordinator
        coordinator.store = store

        // The badge preference changed. The rows on screen are re-badged in place — no
        // reload, so a rename in progress is undisturbed — and rows built later read the
        // coordinator's copy. Done against the rows as they are NOW, before the note list
        // below is replaced; a structural change reloads them all anyway.
        if coordinator.badges != badges {
            coordinator.badges = badges
            let current = coordinator.notes
            tableView.enumerateAvailableRowViews { rowView, row in
                guard row >= 0, row < current.count else { return }
                (rowView.view(atColumn: 0) as? NoteRowCell)?
                    .applyBadge(for: current[row], badges: badges)
            }
        }

        // The day turned. Only the rows on screen are re-dated, in place — no reload, so a
        // rename in progress is undisturbed (`configure` leaves an editing title alone) —
        // and a row scrolled in later is dated as it is built. `configure` assigns only a
        // stamp that actually changed, so most rows here do nothing at all.
        if coordinator.today != today {
            coordinator.today = today
            let current = coordinator.notes
            let badges = coordinator.badges
            tableView.enumerateAvailableRowViews { rowView, row in
                guard row >= 0, row < current.count else { return }
                (rowView.view(atColumn: 0) as? NoteRowCell)?
                    .configure(note: current[row], badges: badges)
            }
        }

        let oldNotes = coordinator.notes
        coordinator.notes = notes

        // Structural change detection by reference identity: the store REUSES Note objects
        // across rescans (see NoteStore.rescan), so identical references mean the same
        // notes in the same order. The O(n) pointer walk is far cheaper than the reloadData
        // it prevents.
        let structureChanged = oldNotes.count != notes.count
            || !zip(oldNotes, notes).allSatisfy { $0 === $1 }

        let queryChanged = coordinator.searchText != searchText
        coordinator.searchText = searchText

        // A note just created. Creating from typed text also clears the query, so the same
        // update usually swaps a filtered list for the full one, which reloads instantly.
        // The new note is held out of that, then animated in on its own.
        var arrival: (note: Note, row: Int)?
        if let createdNote, coordinator.animatedCreatedNote !== createdNote,
           let row = notes.firstIndex(where: { $0 === createdNote }) {
            coordinator.animatedCreatedNote = createdNote
            arrival = (createdNote, row)
        }

        if structureChanged {
            // The note being renamed left the list — deleted, or gone from disk. Its row is
            // about to go, so the edit goes with it; left set, it would block every later
            // content refresh below.
            if let editingID = coordinator.editingNoteID,
               !notes.contains(where: { $0.id == editingID }) {
                coordinator.editingNoteID = nil
            }

            var base = notes
            if let arrival { base.remove(at: arrival.row) }

            coordinator.notes = base
            coordinator.withSuppressedCallbacks {
                if base.count == oldNotes.count, zip(oldNotes, base).allSatisfy({ $0 === $1 }) {
                    // Only the arrival changed; nothing to do before it.
                } else if !queryChanged, let edit = RowEdit(from: oldNotes, to: base) {
                    edit.apply(to: tableView)
                } else {
                    tableView.reloadData()
                }
            }
            coordinator.notes = notes
            // A row that left from the top of the list — or the first row arriving — would
            // otherwise leave the list resting on the new first row's edge, with the
            // padding above it scrolled out of view. Only when the top was already showing.
            if arrival == nil, coordinator.isFirstRowShowing {
                coordinator.scrollToReveal(row: 0, animated: true)
            }
            if let arrival {
                // Animated only where the person can see it land. Off screen — typically
                // the list scrolled down while the note joins at the top — a row animation
                // running under the scroll reads as the list emptying and sliding back, so
                // the note appears in place and the scroll is animated instead.
                // Measured from the table's own row rects, which include the inset style's
                // top padding: where the row now at that index starts, or where the last
                // row ends when the note joins at the bottom.
                let landing: CGFloat
                if arrival.row < base.count {
                    landing = tableView.rect(ofRow: arrival.row).minY
                } else if let last = base.indices.last {
                    landing = tableView.rect(ofRow: last).maxY
                } else {
                    landing = 0
                }
                let visible = tableView.visibleRect
                let isOnScreen = landing >= visible.minY && landing < visible.maxY
                coordinator.withSuppressedCallbacks {
                    tableView.insertRows(at: IndexSet(integer: arrival.row),
                                         withAnimation: isOnScreen ? [.effectFade, .slideDown] : [])
                }
                // Off screen, the note is already in place and the list glides to it, rather
                // than jumping there.
                coordinator.syncSelection(to: selectedNote, animatedScroll: !isOnScreen)
            } else {
                coordinator.syncSelection(to: selectedNote)
            }
        } else {
            // Same rows, so only their CONTENT may have changed. Refreshing just the
            // visible rows preserves scroll position and selection. Skipped while a rename
            // is in progress: a reload would tear the field editor out from under whoever
            // is typing.
            guard coordinator.editingNoteID == nil else { return }

            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                let range = visible.location..<(visible.location + visible.length)
                coordinator.withSuppressedCallbacks {
                    tableView.reloadData(forRowIndexes: IndexSet(integersIn: range),
                                         columnIndexes: IndexSet(integer: 0))
                }
            }
            coordinator.syncSelection(to: selectedNote)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let tableView = scrollView.documentView as? NoteTableView {
            tableView.onDoubleClick = nil
            tableView.onContextMenu = nil
            tableView.onCancel = nil
            tableView.onPrimaryClick = nil
        }
        coordinator.tableView = nil
        coordinator.store = nil
        coordinator.notes = []
    }
}

// MARK: - RowEdit

/// A change to the list that is only rows leaving and rows arriving, every other note keeping
/// its order — a note created, deleted, or appearing or disappearing on disk — applied as an
/// animated edit rather than a reload.
///
/// A row that leaves fades out while it collapses, and the rows below slide up through the
/// space it vacated, in one movement (`.slideUp` with `.effectFade`); a row that arrives fades
/// in as the rows below slide down to make room for it. This is the same coordinated
/// fade-and-reflow the Film Tracker Imports list uses for a removed card, done with
/// NSTableView's own row animation, which already animates the rows around the change
/// together and keeps the selection and alternating stripes correct throughout.
///
/// Anything else — a reorder, or a change too large to read as individual rows — is not an
/// edit and returns nil, so the caller reloads instead. A wholesale rescan that animated
/// dozens of rows at once would look like noise, not like a note being added or removed.
@MainActor
private struct RowEdit {
    /// Row indexes in the OLD list.
    let removed: IndexSet
    /// Row indexes in the NEW list.
    let inserted: IndexSet

    /// The most rows one edit animates. Past this, the change reloads instantly.
    private static let maximumAnimatedRows = 8

    init?(from old: [Note], to new: [Note]) {
        let difference = new.map(ObjectIdentifier.init)
            .difference(from: old.map(ObjectIdentifier.init))
        guard !difference.isEmpty,
              difference.count <= Self.maximumAnimatedRows else { return nil }

        var removed = IndexSet()
        var inserted = IndexSet()
        for change in difference {
            switch change {
            case let .remove(offset, _, associatedWith):
                // An associated pair is a MOVE — a note that changed place, e.g. re-sorted
                // after an edit. Not an add or a remove; reload.
                guard associatedWith == nil else { return nil }
                removed.insert(offset)
            case let .insert(offset, _, associatedWith):
                guard associatedWith == nil else { return nil }
                inserted.insert(offset)
            }
        }
        // `difference(from:)` reports a reorder as an unrelated remove and insert of the
        // same note unless asked to infer moves; a note on both sides is one.
        let removedIDs = Set(removed.map { ObjectIdentifier(old[$0]) })
        if inserted.contains(where: { removedIDs.contains(ObjectIdentifier(new[$0])) }) {
            return nil
        }
        self.removed = removed
        self.inserted = inserted
    }

    func apply(to tableView: NSTableView) {
        tableView.beginUpdates()
        // Removals are given in old indexes and insertions in new ones, which is exactly
        // how NSTableView interprets them inside one update block.
        if !removed.isEmpty {
            tableView.removeRows(at: removed, withAnimation: [.effectFade, .slideUp])
        }
        if !inserted.isEmpty {
            tableView.insertRows(at: inserted, withAnimation: [.effectFade, .slideDown])
        }
        tableView.endUpdates()
    }
}

// MARK: - NoteTableView

/// NSTableView subclass carrying the double-click and contextual-menu hooks.
///
/// The action target is the table itself so the row index can be resolved from
/// `clickedRow` at the click — `selectedRow` is unreliable, since a double-click on an
/// already-selected row produces no selection change.
final class NoteTableView: NSTableView {

    var onDoubleClick: ((Int) -> Void)?

    /// Called when Escape is pressed with the list focused. See `cancelOperation`.
    var onCancel: (() -> Void)?
    /// Called with the row under an unmodified left click, on the PRESS. See `mouseDown`.
    var onPrimaryClick: ((Int) -> Void)?
    /// Vends the menu for a secondary click on a given row, or nil for no menu.
    var onContextMenu: ((Int) -> NSMenu?)?

    /// System uptime before which `doubleAction` is ignored. See
    /// `suppressDoubleClickAfterEdit()`.
    private var doubleClickSuppressedUntil: TimeInterval = 0

    /// Ignores double-click actions for one double-click interval from now.
    ///
    /// Called whenever an inline rename ends. Ending one involves a click that AppKit's
    /// click counter does not know was spent dismissing a field editor, so the next click
    /// within the interval is reported as the second of a pair and sends `doubleAction`.
    /// Suppressing the interval keeps edit mode reachable only by an actual double click.
    func suppressDoubleClickAfterEdit() {
        doubleClickSuppressedUntil =
            ProcessInfo.processInfo.systemUptime + NSEvent.doubleClickInterval
    }

    @objc func handleDoubleClick(_ sender: Any?) {
        guard ProcessInfo.processInfo.systemUptime >= doubleClickSuppressedUntil else { return }
        let row = clickedRow
        guard row >= 0 else { return }
        onDoubleClick?(row)
    }

    /// Escape with the keyboard on the list closes the note and returns to the search
    /// field, as Escape does from the note body. On the responder
    /// rather than a menu item for the reason at File ▸ "Close Selected Note" in
    /// 10.00 nvNotesApp.swift. A rename in progress never reaches this — the field editor
    /// has the keyboard and its own Escape cancels the edit.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// Opens the clicked note on the press rather than the release.
    ///
    /// `NSTableView.mouseDown` highlights the row at once but runs a tracking loop until
    /// the button comes up, and only then posts `selectionDidChange` — so left alone, the
    /// editor could not start building until the click was over, and the press itself was
    /// the largest share of the highlight-to-content delay (measured at 75–100 ms of a
    /// 110–185 ms total). A plain click is reported here first; the table's own
    /// notification then re-selects the same note on release, which the store ignores.
    ///
    /// Plain clicks only. A modified click — ⌘ to deselect, ⌃ for the menu — and anything
    /// past the first click of a pair keep their AppKit meaning, and a press that turns
    /// into a sweep across rows still ends on whatever row the release picks.
    override func mouseDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.clickCount == 1, modifiers.isEmpty {
            let row = self.row(at: convert(event.locationInWindow, from: nil))
            if row >= 0 { onPrimaryClick?(row) }
        }
        super.mouseDown(with: event)
    }

    /// Builds the menu fresh for the row actually under the pointer.
    ///
    /// `menu(for:)` rather than `NSTableView.menu` plus `clickedRow`, so a secondary click
    /// on empty space below the last row produces no menu rather than actions with no note.
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0 else { return nil }
        return onContextMenu?(row)
    }
}

// MARK: - NoteActionMenuItem

/// An `NSMenuItem` that runs a closure.
///
/// Main-actor isolated (`NSMenuItem` is not) because a menu action is only sent from the
/// main run loop while the menu tracks, and the handlers touch the store and table.
///
/// Each item carries its own closure rather than a shared selector, because it acts on
/// the row that was clicked, known only when the menu is built. The item is its own
/// target, and menus own their items, so the closure lives as long as the menu.
@MainActor
final class NoteActionMenuItem: NSMenuItem {

    private let handler: @MainActor () -> Void

    init(title: String,
         keyEquivalent: String,
         keyEquivalentModifierMask: NSEvent.ModifierFlags = [],
         handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        self.keyEquivalentModifierMask = keyEquivalentModifierMask
        self.target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func invoke() { handler() }
}

// MARK: - Scroll to Top

extension NSScrollView {
    /// Glides the document to its top over the list's own scroll duration, the glide a new
    /// note off screen gets — View ▸ Scroll to Top, for the list and the note body alike.
    func glideToTop() {
        let clipView = contentView
        guard clipView.bounds.origin.y != 0 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NotesTableRepresentable.Coordinator.scrollDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clipView.animator().setBoundsOrigin(NSPoint(x: clipView.bounds.origin.x, y: 0))
        }
        reflectScrolledClipView(clipView)
    }
}
