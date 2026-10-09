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

    var body: some View {
        NotesTableRepresentable(
            notes: store.filteredNotes,
            selectedNote: store.selectedNote,
            store: store)
    }
}

// MARK: - NotesTableRepresentable

private struct NotesTableRepresentable: NSViewRepresentable {

    let notes: [Note]
    let selectedNote: Note?
    let store: NoteStore

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {

        var notes: [Note] = []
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
            cell.configure(note: note)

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

            // Selecting a different note ends any rename in progress on the old one.
            if editingNoteID != nil, editingNoteID != notes[row].id { endEditing() }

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
        /// — Rename, Reveal in Finder, Close Selected Note, Delete — calling the same store
        /// methods. The key equivalents are shown but unhandled, so the menu teaches them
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
        func syncSelection(to note: Note?) {
            guard let tableView else { return }
            guard let note, let row = notes.firstIndex(where: { $0 === note }) else {
                withSuppressedCallbacks { tableView.deselectAll(nil) }
                return
            }
            guard tableView.selectedRow != row else { return }
            withSuppressedCallbacks {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                tableView.scrollRowToVisible(row)
            }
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

        scrollView.documentView = tableView

        let coordinator = context.coordinator
        coordinator.tableView = tableView
        coordinator.store = store
        coordinator.notes = notes

        coordinator.withSuppressedCallbacks { tableView.reloadData() }
        coordinator.syncSelection(to: selectedNote)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NoteTableView else { return }
        let coordinator = context.coordinator
        coordinator.store = store

        let oldNotes = coordinator.notes
        coordinator.notes = notes

        // Structural change detection by reference identity: the store REUSES Note objects
        // across rescans (see NoteStore.rescan), so identical references mean the same
        // notes in the same order. The O(n) pointer walk is far cheaper than the reloadData
        // it prevents.
        let structureChanged = oldNotes.count != notes.count
            || !zip(oldNotes, notes).allSatisfy { $0 === $1 }

        if structureChanged {
            coordinator.withSuppressedCallbacks { tableView.reloadData() }
            coordinator.syncSelection(to: selectedNote)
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
