// MARK: - NoteStore.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The application's single source of truth: the note library, the active query, the
// filtered result, and the selection. Every view reads from here and every user action
// goes through here. Notes are files; the file layer is an actor; this type owns the
// in-memory view of it.
//
// Concurrency
// ───────────
// @MainActor throughout, deliberately: the two hot operations — filtering on each
// keystroke and configuring list rows during a scroll — must not incur an actor hop,
// because the latency would be visible. Everything slow is already elsewhere: disk I/O on
// the `NoteFileStore` actor, directory watching on the `FolderMonitor`'s private queue.
// Both hand back `Sendable` values this type folds into its main-actor state.

import AppKit
import Observation
import SwiftUI

// MARK: - SourceFolderState

/// What the app currently has for a notes folder. The three cases are exactly the three
/// things the person can be shown, so every empty state in the UI is a switch over this
/// rather than a combination of booleans that could contradict each other.
enum SourceFolderState: Equatable {
    /// No folder has ever been chosen, or the selection was cleared.
    case none
    /// A folder is remembered, but it cannot be found or opened right now — deleted,
    /// moved, on an unmounted volume, or behind a bookmark the sandbox no longer honors.
    case missing
    /// A folder is adopted and readable. The library may still be empty.
    case ready
}

// MARK: - NoteStore

@MainActor
@Observable
final class NoteStore: Loggable {
    nonisolated static let logTag = "[NoteStore]"

    // MARK: - Published State

    /// Every note in the library, sorted by `sortOrder`. The list shows `filteredNotes`;
    /// this is the set the filter draws from.
    private(set) var allNotes: [Note] = []

    /// The notes matching `searchText`, in the same order as `allNotes`. This is what the
    /// list view renders.
    private(set) var filteredNotes: [Note] = []

    /// Bumped when a listed note's row CONTENT changes — its preview, as it is typed into
    /// — while `filteredNotes` itself holds the same notes in the same order. The list
    /// reads it so that such a change reaches its rows: SwiftUI skips updating a view whose
    /// inputs compare the same, and an array of the same note objects does.
    private(set) var listContentRevision = 0

    /// The note `createNote()` most recently made. The list animates this note's row in
    /// even when the same change also refilters the list, because creating from typed text
    /// clears the query (see `NotesListView`'s `RowEdit`). Weak, so it never keeps a
    /// deleted note alive.
    private(set) weak var lastCreatedNote: Note?

    /// A note moved to the Trash by `delete(_:)`, with where it came from, so ⌘Z can put
    /// it back. See `undoLastDeletion()`.
    private struct TrashedNote {
        let id = UUID()
        /// Where the note goes back to. Rewritten when the notes folder is followed to a
        /// new location — see `relocateSourceFolderIfMoved()`.
        var originalURL: URL
        let trashedURL: URL
    }

    /// Deletions ⌘Z can undo, most recent last. Emptied as soon as a note is edited:
    /// from then on ⌘Z belongs to the editor's own undo history. Also emptied when the
    /// library is replaced, whose notes these are not.
    ///
    /// Each deletion is ALSO registered with the main window's undo manager, so Edit ▸
    /// Undo offers "Undo Delete" and ⌘Z reaches it the standard way — from anywhere but
    /// the editor, whose undo history is its own (see 23.00 NoteEditorView.swift). This
    /// stack is what ⌘Z restores from where that does not reach; see
    /// `AppDelegate.undoKeyResponse(to:in:store:)`.
    private var deletionUndoStack: [TrashedNote] = []

    /// Supplies the main window's own undo manager — the one Edit ▸ Undo validates
    /// against — set by the notes list. Resolved at each use rather than captured once,
    /// since the window may not exist yet when the list is built.
    @ObservationIgnored var windowUndoManagerProvider: (() -> UndoManager?)?
    private var windowUndoManager: UndoManager? { windowUndoManagerProvider?() }

    /// Forgets every deletion, in this stack and in the window's undo manager.
    private func discardDeletionUndo() {
        guard !deletionUndoStack.isEmpty else { return }
        deletionUndoStack.removeAll()
        windowUndoManager?.removeAllActions(withTarget: self)
    }

    /// The name a deletion goes by in the window's undo manager — Edit ▸ Undo Delete —
    /// and how a deletion is told apart from the typing that shares that manager. See
    /// `AppDelegate.undoKeyResponse(to:in:store:)`.
    static let deletionUndoActionName = "Delete"

    /// Whether ⌘Z would restore a deleted note rather than undo in the editor.
    var canUndoDeletion: Bool { !deletionUndoStack.isEmpty }

    /// One restoration at a time, as one creation at a time — see `isCreatingNote`.
    private var isRestoringNote = false

    /// Notes whose move to the Trash is in flight. A held ⌘⌫ repeats, and a second
    /// delete of the same note arriving during the first's `await` found its file already
    /// gone and raised a "could not be moved to the Trash" alert for a delete that worked.
    private var notesBeingDeleted: Set<ObjectIdentifier> = []

    /// Whether `note` is still one of the library's — not deleted, and not from a library
    /// since replaced. A menu or row can outlive its note by a run-loop turn.
    private func isInLibrary(_ note: Note) -> Bool {
        notesByURL[NoteFileStore.libraryKey(for: note.url)] === note
    }

    /// Whether the open note is showing its static Markdown view rather than its text.
    /// Mirrored here by the editor (`NoteEditorContainer.setViewMode`) so the View menu
    /// can word and enable its item; the editor owns the state itself.
    var isShowingStaticMarkdown = false

    /// Whether the open note is a Markdown note showing its static view. Unlike
    /// `isShowingStaticMarkdown` alone, false once that note is closed or deleted, or
    /// another kind of note opens: the flag is reset only when the next Markdown note's
    /// editor is built.
    var isStaticMarkdownOnScreen: Bool {
        isShowingStaticMarkdown && selectedNote?.isMarkdown == true
    }

    /// Bumped when a note's file format changes (`convert(_:to:)`). `Note` is not
    /// observable and a conversion keeps the same object selected, so this is what tells
    /// the editor to rebuild — gaining or losing the Markdown view bar — and the File
    /// menu to reword its "Convert to" item.
    private(set) var noteFormatRevision = 0

    /// True while `convert(_:to:)` is waiting on the file layer. See the guard there.
    private var isConvertingNote = false

    /// The note whose body is shown in the editor. Nil when nothing is selected, which is
    /// the state that shows the empty body placeholder.
    private(set) var selectedNote: Note?

    /// The current query, as typed into the unified search field.
    ///
    /// Assigning this runs the filter synchronously — see the class comment for why that
    /// is not dispatched. The setter is the single entry point for search; nothing else
    /// writes `filteredNotes`.
    var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            applyFilter(queryChanged: true)
        }
    }

    /// The state of the notes folder. Drives which placeholder the body area shows and
    /// whether note creation is available at all.
    private(set) var sourceFolderState: SourceFolderState = .none

    /// The folder currently adopted, or the one that is missing. Mirrored here as plain
    /// observable state because `Preferences.sourceFolderURL` resolves a security-scoped
    /// bookmark on every read and nothing invalidates a view when it changes.
    private(set) var sourceFolderURL: URL?

    /// Bumped each time the folder is newly discovered to be missing. The main window
    /// observes this rather than `sourceFolderState` so that a second disappearance —
    /// re-adding a folder that then vanishes again — re-presents the alert instead of
    /// being swallowed as "already missing".
    private(set) var missingFolderAlertToken: Int = 0

    /// The note whose editor should take the keyboard as soon as that editor exists.
    ///
    /// Set by `createNote()`, because creating a note is a request to start WRITING it —
    /// the person has just typed a title and pressed Return, and leaving the keyboard in
    /// the search field means their next keystroke filters the library instead of
    /// beginning the note.
    ///
    /// A request rather than a direct `makeFirstResponder` call because the new note's
    /// editor does not exist yet: the body area is keyed by the selected note's identity,
    /// so SwiftUI tears the old editor down and builds a new one. The new editor claims the
    /// keyboard itself when it appears and clears this. See
    /// `NoteEditorRepresentable.makeNSView`.
    var editorFocusRequest: UUID?

    /// Whether the notes list holds more than its viewport shows, so View ▸ Scroll to Top
    /// has somewhere to go with no note open. Kept by the list — see
    /// `NotesTableRepresentable.Coordinator.updateListScrollability`.
    var isNotesListScrollable = false

    /// Whether the main window is the key window — false while Settings is in front.
    /// The menu's note commands act on the main window's note, so they are disabled
    /// while it is not the window being worked in. Kept by `AppDelegate`.
    var isMainWindowKey = true

    /// The note the menu's note commands act on: the open one, while its window is key.
    var noteForCommands: Note? { isMainWindowKey ? selectedNote : nil }

    /// Bumped every time the person selects a note DELIBERATELY — by clicking a row, by
    /// arrowing through the list, or by creating one — as opposed to the selection moving
    /// on its own because the filter narrowed underneath it.
    ///
    /// The search field mirrors the selected note's title, and this tells it when to. Only
    /// the deliberate cases qualify: `applyFilter` also assigns `selectedNote` on every
    /// keystroke, and pushing those titles into the field would overwrite the query as it
    /// was being typed.
    private(set) var explicitSelectionToken: Int = 0

    /// Bumped whenever a rescan applies a file's NEW CONTENTS to a `Note` that already
    /// existed — that is, whenever an edit made outside nvNotes lands on a note the app is
    /// already holding.
    ///
    /// `Note` is a plain class, not `@Observable` (its search cursors are mutated on every
    /// keystroke — see the type comment on `Note`), so changing a note's `body` in place
    /// changes nothing SwiftUI can see, and the open note's editor is built from
    /// `selectedNote`, which does not change when its contents do.
    ///
    /// `NoteEditorRepresentable.updateNSView` already knows how to adopt a new body
    /// (comparing `textView.string` against `note.body`, preserving the insertion point);
    /// it was just never asked to run. `NoteEditorView` reads this token, so a bump
    /// schedules that pass.
    ///
    /// A store-wide counter, not a per-note flag: the editor's own string comparison
    /// decides whether there is anything to do, so this only signals that SOMETHING moved.
    /// Bumped once per rescan, so a folder-wide change costs one update pass.
    private(set) var externalEditToken: Int = 0

    /// Paths of the notes with spell checking as you type turned off. Observable, so the
    /// menu's checkmark and the open editor follow a change at once. See
    /// `Preferences.spellCheckingDisabledNotePaths`.
    private(set) var spellCheckingDisabledPaths: Set<String> =
        Preferences.spellCheckingDisabledNotePaths

    // MARK: - Collaborators

    private let fileStore = NoteFileStore()
    private let monitor = FolderMonitor()
    private let filter = NoteFilter()

    /// The selected note kept in `filteredNotes` even though it no longer matches the
    /// query, or nil when the visible list is exactly the filter's result.
    ///
    /// The note being typed into can stop matching the query — the person searched for a
    /// word and then deleted it from the body — and the write that follows can re-sort the
    /// library and refilter. Left to the filter alone, either event pulled the note out of
    /// the list and `applyFilter` moved the selection to the best remaining match, tearing
    /// the editor down mid-keystroke and sending the next keystroke nowhere. So a note the
    /// person is sitting on stays listed and selected until the QUERY changes; only a
    /// query change may move the selection off it. See `applyFilter(forceUncached:
    /// queryChanged:)`.
    ///
    /// The cost of a pin is that `filteredNotes` then holds a note the filter did not
    /// produce, so `NoteFilter` must not narrow from it: while this is non-nil every pass
    /// is uncached. Cleared by `applyFilter`, when the filter next produces the selected
    /// note itself or the selection moves on, and wherever the library is emptied — a
    /// stale pin therefore costs one full pass, never a wrong result.
    private var pinnedNote: Note?

    /// Notes keyed by `NoteFileStore.libraryKey(for:)` (the on-disk location, normalized so
    /// the same file matches whichever Unicode composition the volume reported), so a
    /// rescan can match each record to its `Note` in O(1). Rebuilt whenever `allNotes`
    /// changes.
    private var notesByURL: [URL: Note] = [:]

    /// Change stamps from the last completed scan, handed to the next one so unchanged
    /// files are not re-read. Keyed the same way as `notesByURL`.
    /// See `NoteFileStore.scan(unchanged:)`.
    private var lastScanStamps: [URL: NoteFileRecord.ChangeStamp] = [:]

    /// The folder `bootstrap()` successfully loaded synchronously at launch, if any.
    /// `start()` adopts this one rather than re-resolving the bookmark, and adopts it
    /// WITHOUT clearing the library the bootstrap already built.
    private var bootstrappedFolder: URL?

    /// The pending debounced write for the note currently being edited. Canceled and
    /// replaced on each keystroke, so a burst of typing produces one write.
    private var pendingWrite: Task<Void, Never>?
    /// The note `pendingWrite` will flush. Held so a selection change can flush the
    /// outgoing note immediately rather than waiting out its debounce.
    private var pendingWriteNote: Note?

    /// Filesystem changes this app made itself, each stamped with when it was made, so
    /// the event it produces can be recognized and not turned into a rescan.
    ///
    /// Without this, every keystroke's debounced write fires the folder watch, which
    /// rescans and re-reads the file the person is actively typing into.
    ///
    /// Two properties matter:
    ///
    ///   • Entries EXPIRE. A write made while the monitor was stopped, or one whose event
    ///     was coalesced away, otherwise leaves an entry behind forever that swallows the
    ///     next genuine external change. An unclaimed entry stops counting after
    ///     `Preferences.selfWriteAttributionWindow`.
    ///   • Exactly ONE entry is consumed per event, so a burst of self-writes (or a rename,
    ///     which records two URLs) cannot hide an unrelated change.
    ///
    /// Only an optimization, never a correctness mechanism: a rescan that does happen is
    /// harmless, since `lastScanStamps` already carries each write's resulting on-disk
    /// stamp, so the file is reported unchanged and not re-read.
    private var selfInflictedWrites: [URL: Date] = [:]

    /// The error from the most recent write that failed, cleared by the next one that
    /// succeeds. Kept so the termination path can say WHY a note could not be saved rather
    /// than only that it could not — the refusals this layer raises are specific and
    /// actionable, and "the note could not be saved" on its own is not.
    private var lastWriteError: (any Error)?

    /// True from the moment `shutdown()` begins until either the process exits or the quit
    /// is called off. Suppresses the ordinary window-modal failure sheet, which cannot be
    /// seen during termination; see the catch in `write(_:generation:)`.
    private var isTerminating = false

    /// Incremented for every debounced write scheduled. A write clears the pending slot
    /// only if the slot still describes the generation it was itself scheduled under — see
    /// `write(_:generation:)` for the lost-edit this prevents.
    private var writeGeneration: Int = 0

    /// Identifies the current folder watch. Bumped whenever the watch is stopped or
    /// replaced, so an event from an earlier watch that was already on its way to the main
    /// actor — raised just before a folder change, a clear, or a missing-folder transition
    /// — is recognized as stale and dropped rather than acted on against the folder that
    /// replaced it. See `stopMonitor()` and `handleFolderEvent(_:generation:)`.
    private var monitorGeneration: Int = 0

    /// True while `createNote()` is waiting on the file layer. See the guard there.
    private var isCreatingNote = false

    // MARK: - Lifecycle

    init() {
        bootstrap()
    }

    // MARK: - Launch Bootstrap

    /// Determines the final folder state and builds the visible library SYNCHRONOUSLY,
    /// during `nvNotesApp.init()`, before the window is drawn once.
    ///
    /// Anything asynchronous resolves AFTER the first frame, so with the folder state
    /// defaulting to `.none` the first frame showed "No Folder Selected" and then swapped
    /// in the real state on every launch. Doing the work here is the only way the first
    /// frame is right.
    ///
    /// The directory enumeration is done in full — one batched read producing every note's
    /// title, size, and modification date, so the sort order and status bar count are final
    /// on the first frame. Note BODIES are read only for the first
    /// `Preferences.bootstrapBodyBudget` rows plus the restored note, keeping launch to a
    /// bounded number of reads.
    ///
    /// Notes whose body was not read get NO entry in `lastScanStamps`, which is what makes
    /// the follow-up async scan read them (a stamped note is reported unchanged and
    /// skipped). They fill into the SAME `Note` objects, so nothing on screen moves when
    /// the scan lands.
    private func bootstrap() {
        guard Preferences.hasSourceFolder else {
            sourceFolderState = .none
            Self.log("No source folder configured at launch")
            return
        }
        guard let folder = Preferences.sourceFolderURL else {
            // A bookmark is stored but no longer resolves to anything — the folder was
            // deleted between launches. There is no URL to report, so the missing state is
            // entered without one.
            enterMissingState(folder: nil)
            return
        }

        // A folder that resolved into the Trash is missing, not ready. The bookmark
        // follows the folder's inode there and would otherwise resolve happily, leaving
        // the app reading and writing notes inside a folder already thrown away. See
        // `NoteFileStore.isInTrash(_:)`.
        guard !NoteFileStore.isInTrash(folder) else {
            enterMissingState(folder: folder)
            return
        }

        // A short, self-balancing scope for the duration of this function only. The
        // NoteFileStore actor opens its own long-lived scope when `start()` adopts the
        // folder; these two do not overlap and must not be confused for one another.
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        guard let entries = try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: NoteFileStore.scanResourceKeys,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else {
            enterMissingState(folder: folder)
            return
        }

        // Pass one: metadata only, no file reads. The "is this a note" rule is
        // `NoteFileStore`'s, shared with the scan that follows this — see
        // `NoteFileStore.noteStub(at:)`.
        var stubs = entries.compactMap(NoteFileStore.noteStub(at:))

        // Sorted before bodies are read, so "the first N" means the first N ROWS — the
        // ones that will actually be on screen — rather than an arbitrary directory order.
        // The same order as `precedes(_:_:)`, on stubs. Change one and change the other.
        stubs.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            let byTitle = lhs.title.localizedStandardCompare(rhs.title)
            if byTitle != .orderedSame { return byTitle == .orderedAscending }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        // Pass two: bodies for the visible rows, plus whichever note is about to be
        // restored into the editor even if it sits below the budget.
        // Nil when the restore is switched off, so the exemption below costs nothing: with
        // no note to reopen there is no off-budget body worth reading.
        let restoredPath = Preferences.rememberLastSelectedAtLaunch
            ? Preferences.lastSelectedNotePath
            : nil
        var rebuilt: [Note] = []
        rebuilt.reserveCapacity(stubs.count)

        // The note `restoreLastSelection()` would go looking for, captured as it is built.
        // The loop below already compares every note's path against the remembered one to
        // decide whether to read its body off budget, so answering the selection question
        // from that same comparison saves a second full pass over the library — and a
        // freshly allocated path string per note — on the pre-first-frame path.
        var restoredNote: Note?

        for (index, stub) in stubs.enumerated() {
            let isRestored = restoredPath == stub.url.path(percentEncoded: false)

            // Decoded now, or left for the scan. An oversized file is decided here as
            // well, whatever its row: `decodeText` settles it from the size alone without
            // opening it, so its final state is known before the first frame and it need
            // never be re-decided by a later scan.
            let decodesNow = index < Preferences.bootstrapBodyBudget || isRestored
                || stub.size > Preferences.maximumNoteByteSize
            let decoded = decodesNow
                ? NoteFileStore.decodeText(at: stub.url, knownSize: stub.size)
                : nil

            // An unread note's empty body is a PLACEHOLDER; marking it `.contentsNotLoaded`
            // keeps it read-only until the scan below delivers the file, so a keystroke
            // into it cannot debounce into an atomic write that replaces the file's real
            // contents. See `NoteReadOnlyReason.contentsNotLoaded`.
            let record = stub.record(decoded: decoded ?? .contentsNotLoaded)
            let note = Note(record: record)
            rebuilt.append(note)
            if isRestored { restoredNote = note }

            // Computed ONCE, when the stub was built. `libraryKey(for:)` standardizes the
            // URL and re-composes its last component, so asking for it again per note
            // doubled that work across the whole library before the first frame.
            let key = stub.key
            notesByURL[key] = note
            // Only a note whose final state is genuinely known may claim to be up to
            // date — an unread one must be left for the scan to fill in.
            if decoded != nil {
                lastScanStamps[key] = record.changeStamp
            }
        }

        allNotes = rebuilt
        sourceFolderURL = folder
        sourceFolderState = .ready
        bootstrappedFolder = folder

        // The same rule `restoreLastSelection()` applies, answered from the loop above
        // rather than by searching the library again. `restoredNote` is nil unless a note's
        // path matched, and `restoredPath` is nil when the setting is off — so the setting
        // is honored here exactly as it is there.
        selectedNote = restoredNote
        applyFilter(forceUncached: true)

        Self.log("Bootstrapped \(allNotes.count) note(s) synchronously at launch")
    }

    /// Adopts the folder the bootstrap loaded, opening the actor's security scope and
    /// starting the folder watch. Called once, from the main window's `.task`.
    ///
    /// By this point the library is already on screen; this pass exists to hand the folder
    /// to `NoteFileStore`, to fill in the bodies the bootstrap did not read, and to begin
    /// watching. It reuses the bootstrap's `Note` objects rather than rebuilding, so it
    /// changes nothing the person can see.
    func start() async {
        guard let folder = bootstrappedFolder else {
            // `.none` or `.missing`, both already determined synchronously in `bootstrap()`.
            return
        }
        await adopt(folder: folder, isInitialLoad: true, preservingLibrary: true)
    }

    /// Switches the library to `folder`, persisting it as the new source folder.
    /// Called from the Settings General tab after the person chooses a folder.
    func changeSourceFolder(to folder: URL) async {
        // Flush anything outstanding for the OLD folder before its security scope is
        // released, or the edit is lost.
        await flushPendingWrite()
        Preferences.sourceFolderURL = folder
        await adopt(folder: folder, isInitialLoad: false)
    }

    /// Re-scans the folder. Called when the app is activated, to catch an editor that
    /// rewrote a note in place rather than atomically — the one change a directory vnode
    /// watch cannot see. See the FolderMonitor header.
    func refreshAfterActivation() async {
        guard sourceFolderState == .ready else { return }
        await rescan()
    }

    /// Flushes any pending edit and shuts the monitor down. Called from the app delegate
    /// on termination, before the log is flushed.
    ///
    /// - Returns: True when it is safe to exit. False means an edit could not be written
    ///   and would be lost with the process — the delegate must ask before proceeding. See
    ///   `confirmQuitDiscardingUnsavedNote()`.
    func shutdown() async -> Bool {
        isTerminating = true
        let saved = await flushPendingWrite()

        if saved {
            stopMonitor()
        } else {
            // The quit may yet be called off, so neither the watch nor the terminating
            // flag is torn down: the app has to go on noticing external changes, and a
            // later write failure has to go on raising its ordinary sheet.
            isTerminating = false
        }
        return saved
    }

    /// Asks whether to quit even though the open note's text could not be written to disk.
    ///
    /// Blocking — `runModal()`, not `beginSheetModal`. A sheet returns immediately, so on
    /// the termination path it is posted onto a window being torn down and the process
    /// exits before it draws. This stops the quit until the person answers.
    ///
    /// The failures that reach here are ones the text can be rescued from — most often a
    /// character the file's legacy encoding cannot represent — so staying open lets it be
    /// copied out or the character removed.
    ///
    /// - Returns: True if the person chose to quit anyway.
    func confirmQuitDiscardingUnsavedNote() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = pendingWriteNote.map { "“\($0.title)” could not be saved." }
            ?? "A note could not be saved."
        alert.informativeText = ((lastWriteError as? any LocalizedError)?.errorDescription
            ?? lastWriteError?.localizedDescription ?? "")
            + "\n\nQuitting now will discard the changes that are not on disk."

        // "Cancel" is FIRST, so Return and Escape both reach it rather than the
        // destructive answer.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")

        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Folder Adoption

    private func adopt(folder: URL, isInitialLoad: Bool, preservingLibrary: Bool = false) async {
        stopMonitor()

        let granted = await fileStore.setSourceFolder(folder)
        guard granted else {
            // Unreadable and unreachable are the same situation from where the person
            // sits — the notes are not there and the folder has to be re-added — so both
            // land in `.missing` rather than being distinguished in the UI.
            enterMissingState(folder: folder)
            Self.log("Failed to adopt folder \(folder.path(percentEncoded: false))")
            return
        }

        sourceFolderState = .ready
        sourceFolderURL = folder
        // A folder change invalidates every incremental-search assumption: different
        // notes, different cursors.
        filter.invalidate()

        // Clearing is skipped when this is the launch pass over the folder the bootstrap
        // already loaded, or a relocation of the folder the library already describes.
        // Emptying the arrays here would publish an empty library across the `await`
        // below and blank the window that has just finished drawing it.
        selfInflictedWrites.removeAll()

        if !preservingLibrary {
            lastScanStamps = [:]
            notesByURL = [:]
            allNotes = []
            // The visible list and the selection go with the library they describe. Left
            // standing, both survived a switch to a folder with NO notes in it: the rescan
            // below found nothing to reconcile — an empty folder against an emptied
            // `allNotes` is "unchanged" — and returned before touching either, so the old
            // folder's rows stayed on screen and its note stayed open in an editor whose
            // every write was then refused as outside the notes folder.
            filteredNotes = []
            selectedNote = nil
            pinnedNote = nil
            // The deletions belong to the old folder. Left standing, ⌘Z after a folder
            // change tried to restore one into a folder no longer in use, and raised a
            // "not inside the chosen notes folder" alert for a key that should do nothing.
            discardDeletionUndo()
        }

        await rescan()

        // The last note is reopened if it still exists, otherwise NOTHING is selected —
        // no "failing that, the first note" fallback, for the same reason `applyFilter`
        // has none.
        if isInitialLoad && !preservingLibrary { restoreLastSelection() }

        // The search field shows the selected note's title, so a launch that restores the
        // last note opens with its name in the field. A folder CHANGE bumps it whether or
        // not anything is selected: the field was showing the old folder's note, and with
        // nothing open it has to fall back to showing the query.
        if selectedNote != nil || !preservingLibrary { explicitSelectionToken += 1 }

        // A restored note was never opened through `select(_:)`, so its read-only status
        // is announced here instead. Done at the END of adoption, never from `bootstrap()`:
        // bootstrap runs before any window exists, where `announceReadOnly` would fall
        // through to a `runModal` alert blocking the app before its first frame. By here
        // the window is on screen and the scan has replaced every `.contentsNotLoaded`
        // placeholder with a real finding.
        announceReadOnly(selectedNote)

        // The scan itself can discover that the folder is gone (see `rescan`), in which
        // case there is nothing left to watch and the missing state is already in effect.
        guard sourceFolderState == .ready else { return }

        // The watch is started only after the first scan completes, so an event cannot
        // arrive against a half-built library.
        monitorGeneration &+= 1
        let generation = monitorGeneration
        monitor.start(url: folder) { [weak self] event in
            Task { @MainActor [weak self] in
                await self?.handleFolderEvent(event, generation: generation)
            }
        }
        Self.log("Adopted folder with \(allNotes.count) note(s)")
    }

    // MARK: - Scanning

    /// Stops the folder watch and retires its generation, so nothing it already sent is
    /// acted on. Every place the watch stops goes through here.
    private func stopMonitor() {
        monitorGeneration &+= 1
        monitor.stop()
    }

    /// Handles a filesystem event from the monitor.
    ///
    /// - Parameter generation: The watch the event came from. An event from a watch that
    ///   has since been stopped describes a folder the app may no longer be using: acted
    ///   on, a late `.folderVanished` from the OLD folder declared the NEW one missing, and a
    ///   late `.contentsChanged` after Clear Selection put the app into "Folder Unavailable"
    ///   instead of its no-folder state.
    private func handleFolderEvent(_ event: FolderMonitorEvent, generation: Int) async {
        guard generation == monitorGeneration else { return }
        switch event {
        case .folderVanished:
            // Not absorbed by `selfInflictedWrites`: this app never deletes its own notes
            // folder, so a vanish is always something that happened outside it.
            await folderBecameUnreachable()

        case .contentsChanged:
            // Events caused by this app's own writes are absorbed here rather than being
            // allowed to rescan. See `selfInflictedWrites`.
            if claimSelfInflictedWrite() { return }
            await rescan()
        }
    }

    /// Records that this app is about to change `url` on disk, so the event that follows
    /// can be recognized as its own.
    ///
    /// One attribution per EVENT, not per change. The monitor coalesces everything inside
    /// `Preferences.folderEventCoalescingWindow` into a single `.contentsChanged`, so a
    /// change made while a younger attribution is outstanding folds into the same event it
    /// is waiting for — recording a second would leave a spare behind to swallow the next
    /// unrelated change. Deriving the rule from the monitor's own window keeps the mapping
    /// one-to-one regardless of how many events a given operation (e.g. a rename, two URLs)
    /// produces.
    private func noteSelfInflictedWrite(_ url: URL) {
        let now = Date()
        let coalescingCutoff = now.addingTimeInterval(-Preferences.folderEventCoalescingWindow)

        // An outstanding attribution younger than the coalescing window already covers
        // this change. Its timestamp is pushed forward because the monitor's debounce
        // timer RESTARTS on each event: a run of changes produces one event at the end of
        // the run, and the attribution has to stay alive that long.
        if let newest = selfInflictedWrites.max(by: { $0.value < $1.value }),
           newest.value > coalescingCutoff {
            selfInflictedWrites[newest.key] = now
            return
        }
        selfInflictedWrites[url] = now
    }

    /// Consumes one unexpired self-write attribution, if there is one.
    ///
    /// - Returns: True when the event just received is accounted for by this app's own
    ///   activity and needs no rescan.
    private func claimSelfInflictedWrite() -> Bool {
        let cutoff = Date().addingTimeInterval(-Preferences.selfWriteAttributionWindow)
        selfInflictedWrites = selfInflictedWrites.filter { $0.value > cutoff }

        // The oldest first, so a burst of writes is matched against its events in order.
        guard let oldest = selfInflictedWrites.min(by: { $0.value < $1.value })?.key else {
            return false
        }
        selfInflictedWrites.removeValue(forKey: oldest)
        return true
    }

    // MARK: - Missing Folder

    /// The folder can no longer be reached at the path the app has for it. Follows it if
    /// it merely moved; declares it missing otherwise.
    private func folderBecameUnreachable() async {
        if await relocateSourceFolderIfMoved() { return }
        enterMissingState(folder: sourceFolderURL)
    }

    /// Follows the notes folder to a new location, keeping the library intact.
    ///
    /// The bookmark the folder is remembered by tracks the folder's identity, not its
    /// path: renamed in the Finder, or dragged somewhere else on the same volume, it still
    /// resolves — to the new place. The directory watch reports both of those as the
    /// folder vanishing, and a rename of an ancestor makes the next rescan find the path
    /// unreachable, so left alone every one of them put the app into "Folder Unavailable"
    /// over a folder that was perfectly fine, and dropped whatever edit was pending on the
    /// way there. Asking the bookmark where the folder is now is the same question the
    /// next launch would have answered.
    ///
    /// Every note's URL is rewritten to the new path BEFORE the folder is re-adopted, so
    /// the `Note` objects, the selection, and any pending write survive: the write lands
    /// at the note's new location, and the rescan that adoption runs finds every file
    /// exactly as it left it. A folder that resolves into the Trash is not followed — it
    /// was thrown away, not moved — and neither is one that no longer resolves at all.
    ///
    /// - Returns: True when the folder was found elsewhere and adopted there.
    private func relocateSourceFolderIfMoved() async -> Bool {
        guard let current = sourceFolderURL, Preferences.hasSourceFolder,
              let relocated = Preferences.sourceFolderURL else { return false }

        let oldPath = current.standardizedFileURL.path(percentEncoded: false)
        let newPath = relocated.standardizedFileURL.path(percentEncoded: false)
        guard newPath != oldPath, !NoteFileStore.isInTrash(relocated) else { return false }
        Self.log("Notes folder moved from \(oldPath) to \(newPath); following it")

        // Rebuilt rather than patched: every by-URL map is keyed by a path that has just
        // changed for all of them at once.
        var relocatedByURL: [URL: Note] = [:]
        relocatedByURL.reserveCapacity(allNotes.count)
        var relocatedStamps: [URL: NoteFileRecord.ChangeStamp] = [:]
        relocatedStamps.reserveCapacity(lastScanStamps.count)
        for note in allNotes {
            let oldKey = NoteFileStore.libraryKey(for: note.url)
            let oldURL = note.url
            note.relocate(to: relocated.appendingPathComponent(note.url.lastPathComponent,
                                                               isDirectory: false))
            moveSpellCheckingChoice(from: oldURL, to: note.url)
            let newKey = NoteFileStore.libraryKey(for: note.url)
            relocatedByURL[newKey] = note
            if let stamp = lastScanStamps[oldKey] { relocatedStamps[newKey] = stamp }
        }
        notesByURL = relocatedByURL
        lastScanStamps = relocatedStamps
        // A trashed note goes back to the folder where it now is, not to the path the
        // folder had — which no longer exists, and is outside the folder adopted below.
        for index in deletionUndoStack.indices {
            let name = deletionUndoStack[index].originalURL.lastPathComponent
            deletionUndoStack[index].originalURL =
                relocated.appendingPathComponent(name, isDirectory: false)
        }
        if let selected = selectedNote {
            Preferences.lastSelectedNotePath = selected.url.path(percentEncoded: false)
        }

        // Adoption opens the new scope, re-runs the scan against the carried-over stamps
        // (which reports every file unchanged), and restarts the watch at the new path.
        // It also takes the missing route itself if the new location cannot be opened.
        await adopt(folder: relocated, isInitialLoad: false, preservingLibrary: true)
        return sourceFolderState == .ready
    }

    /// Moves the app into the "folder is gone" state: empties the library, stops the
    /// watch, and raises the alert token exactly once per disappearance.
    ///
    /// The stored bookmark is NOT cleared: the folder may just be on an unmounted volume,
    /// and discarding the selection would make a temporary condition permanent. Clearing
    /// is an explicit action from the placeholder — see `clearSourceFolder()`.
    private func enterMissingState(folder: URL?) {
        stopMonitor()
        // The pending write is dropped rather than flushed: it has nowhere to land, and
        // attempting it would recreate the folder's contents at an arbitrary moment.
        resetLibrary()
        sourceFolderURL = folder

        // Entering the state from the state re-raises nothing, so an already-missing
        // folder cannot produce a second alert on every rescan attempt.
        guard sourceFolderState != .missing else { return }
        sourceFolderState = .missing
        missingFolderAlertToken &+= 1
        Self.log("Source folder is missing: \(folder?.path(percentEncoded: false) ?? "<unresolvable>")")
    }

    /// Forgets the chosen folder entirely and returns the app to its first-launch state.
    /// Offered from the "Folder Missing" placeholder.
    func clearSourceFolder() async {
        // The folder is still there, so an outstanding edit is written rather than dropped
        // — the same rule `changeSourceFolder` follows, and for the same reason: the write
        // must land before the actor's security scope is released.
        await flushPendingWrite()

        stopMonitor()
        await fileStore.setSourceFolder(nil)

        Preferences.sourceFolderURL = nil
        Preferences.lastSelectedNotePath = nil

        resetLibrary()
        searchText = ""

        sourceFolderURL = nil
        sourceFolderState = .none
        Self.log("Source folder selection cleared")
    }

    /// Empties the in-memory library and every piece of bookkeeping that describes it.
    ///
    /// Shared by the two paths that stop using a folder (going missing, being cleared).
    /// The self-write attributions in particular: left in place after the watch is
    /// stopped, they would absorb the first real event once a folder came back.
    ///
    /// Does NOT touch `sourceFolderState` or `sourceFolderURL` — what replaces the folder
    /// is the caller's to decide.
    private func resetLibrary() {
        allNotes = []
        filteredNotes = []
        discardDeletionUndo()
        notesByURL = [:]
        lastScanStamps = [:]
        selectedNote = nil
        pinnedNote = nil
        filter.invalidate()
        // The search field mirrors the selected note's title and is told to re-read it
        // only by this token, so a note that has just gone with its folder would otherwise
        // leave its title standing in the field over an empty library.
        explicitSelectionToken += 1

        pendingWrite?.cancel()
        pendingWrite = nil
        pendingWriteNote = nil

        selfInflictedWrites.removeAll()
    }

    /// Re-reads the folder and reconciles it against the in-memory library.
    ///
    /// Reconciliation is by URL, and existing `Note` objects are REUSED wherever the file
    /// still exists — that reuse preserves the selection, the list's scroll position, and
    /// each note's search-byte caches across a rescan.
    private func rescan() async {
        // Flushed BEFORE the folder is read: otherwise a rescan overlapping a pending
        // write reads the file as it was before the edit, `apply(record:)` replaces the
        // in-memory body with those older contents, and the pending write then commits that
        // stale body back to disk — the edit lost from both screen and file.
        await flushPendingWrite()

        // Checked before the scan because both conditions are invisible to the scan
        // itself: a folder moved to the Trash enumerates normally, as does one whose
        // bookmark now resolves somewhere the app should not write. One `stat` per rescan.
        guard await fileStore.sourceFolderIsReachable() else {
            await folderBecameUnreachable()
            return
        }

        let stamps = lastScanStamps
        // The folder this scan describes, so its result can be recognized as stale.
        let scannedFolder = sourceFolderURL?.standardizedFileURL
        let records: [NoteFileRecord]
        do {
            records = try await fileStore.scan(unchanged: stamps)
        } catch {
            // A scan that fails because the directory is gone is the folder going missing,
            // not a transient read error. The kqueue watch catches the common case; this
            // covers what a watch on the folder cannot see — an ancestor deleted or
            // renamed, or the volume going away.
            //
            // Unless the folder has ALREADY been dealt with while the scan was out — gone
            // missing, followed to a new path, or swapped for another — in which case
            // this failure describes a folder the app is no longer using.
            guard sourceFolderState == .ready,
                  sourceFolderURL?.standardizedFileURL == scannedFolder else { return }
            if await !fileStore.sourceFolderIsReachable() {
                await folderBecameUnreachable()
            } else {
                Self.log("Scan failed: \(error.localizedDescription)")
            }
            return
        }

        // A scan whose folder was replaced while it was out — the watch reported it gone,
        // or it was followed to a new location, or the person chose another — describes
        // nothing the app still holds. Reconciling its records anyway repopulated the
        // library from a folder that was just declared missing, or rebuilt every `Note`
        // under the old path a relocation had just moved them away from.
        guard sourceFolderState == .ready,
              sourceFolderURL?.standardizedFileURL == scannedFolder else {
            Self.log("Discarding a scan of a folder no longer in use")
            return
        }

        // Whether this scan changed anything. A scan reporting every file unchanged —
        // what `refreshAfterActivation` produces on every app activation — must not pay
        // for reconciliation it does not need. See the skip below `allNotes`.
        var libraryChanged = false

        // Whether any EXISTING note's contents were replaced from disk, as opposed to the
        // note set gaining or losing members. Separate from `libraryChanged`: the array
        // republishing below redraws the LIST for any structural change, while the open
        // note's editor is reached only by `externalEditToken`. A note edited in another
        // app changes no structure, so it sets only this.
        var contentsChanged = false

        var rebuilt: [Note] = []
        rebuilt.reserveCapacity(records.count)
        var rebuiltByURL: [URL: Note] = [:]
        rebuiltByURL.reserveCapacity(records.count)
        var newStamps: [URL: NoteFileRecord.ChangeStamp] = [:]
        newStamps.reserveCapacity(records.count)

        for record in records {
            // Every by-URL map here is keyed canonically, never by raw URL: the same file
            // can be enumerated in one Unicode composition and created in another. See
            // `NoteFileStore.libraryKey(for:)`. The key arrives WITH the record, derived
            // on the file actor: deriving it here cost 325 ms per rescan at twenty
            // thousand notes (measured), on the main thread, on every app activation.
            let key = record.libraryKey
            newStamps[key] = record.changeStamp

            // A metadata-only record with no `Note` to attach to would become a blank
            // editable UTF-8 note. That should be impossible (the scan only reports one
            // for a URL this store stamped, and every stamped URL has a `Note`), but the
            // invariant spans three collections and two files, so it is verified. Re-read
            // as the conservative repair.
            if record.isMetadataOnly, notesByURL[key] == nil {
                Self.log("Scan reported \(record.title) as unchanged with no note to apply it to; re-reading")
                guard let full = await fileStore.reread(url: record.url) else { continue }
                libraryChanged = true
                let note = Note(record: full)
                let fullKey = full.libraryKey
                newStamps[fullKey] = full.changeStamp
                rebuilt.append(note)
                rebuiltByURL[fullKey] = note
                continue
            }

            if let existing = notesByURL[key] {
                // A record whose stamp matches the previous scan carries no body, so
                // applying it would blank the note — only genuinely changed files are
                // applied. The flush at the top should mean no write is pending here, but
                // it is checked anyway: being wrong costs the person's unsaved text, since
                // `apply(record:)` would overwrite the in-memory body and the pending
                // write would then commit that stale text.
                if stamps[key] != record.changeStamp, pendingWriteNote === existing {
                    // Deferred, not discarded. The recorded stamp must stay the one whose
                    // contents the in-memory note holds, or the next scan reports the file
                    // unchanged and never reads it again — the external edit lost for the
                    // session. Reachable despite the flush: a failed flush puts the note
                    // back in the pending slot, and a keystroke during the scan `await`
                    // refills it. Keeping the previous stamp (or none) makes the next scan
                    // re-read and apply.
                    if let previous = stamps[key] {
                        newStamps[key] = previous
                    } else {
                        newStamps.removeValue(forKey: key)
                    }
                } else if stamps[key] != record.changeStamp {
                    existing.apply(record: record)
                    libraryChanged = true
                    contentsChanged = true

                    // The open note can become unreadable underneath the person —
                    // permissions changed, the file replaced with non-text, a sync client
                    // swapping in a placeholder — so it is announced, as when they open
                    // such a note themselves. Only for the OPEN note.
                    if existing === selectedNote { announceReadOnly(existing) }
                }
                rebuilt.append(existing)
                rebuiltByURL[key] = existing
            } else {
                libraryChanged = true
                let note = Note(record: record)
                rebuilt.append(note)
                rebuiltByURL[key] = note
            }
        }

        let reordered = sorted(rebuilt)
        // A note removed from the folder leaves no trace in the loop above — it simply
        // never appears in `records` — so the count is compared as well as the flags.
        libraryChanged = libraryChanged
            || reordered.count != allNotes.count
            || !zip(reordered, allNotes).allSatisfy { $0 === $1 }

        lastScanStamps = newStamps

        // Tells the open note's editor the file under it was rewritten. Ahead of the early
        // return below: `contentsChanged` implies `libraryChanged` today, but this must
        // not stop being delivered if that ceases to be true.
        if contentsChanged { externalEditToken &+= 1 }

        // Assigned whether or not anything changed: the selection check below consults
        // it, and an unchanged library rebuilds it to an equal map either way.
        notesByURL = rebuiltByURL

        // A scan that changed nothing stops here. `refreshAfterActivation()` runs a full
        // rescan on every activation and almost always finds every file as it left it;
        // reconciling that into identical arrays and running
        // `applyFilter(forceUncached: true)` cost 11.6ms at twenty thousand notes and
        // republished both arrays for nothing.
        guard libraryChanged else { return }

        allNotes = reordered

        // The note set changed, so the filter's narrowed state and every per-note cursor
        // describe a library that no longer exists.
        applyFilter(forceUncached: true)

        // A selected note whose file has disappeared must not stay selected. What takes its
        // place is `applyFilter`'s decision rather than this method's: with a query, the
        // best remaining match; without one, nothing at all.
        if let selected = selectedNote,
           notesByURL[NoteFileStore.libraryKey(for: selected.url)] !== selected {
            selectedNote = nil
            applyFilter()
            // Nothing left open: the search field goes back to showing the query rather
            // than the title of a note that no longer exists — which Return would otherwise
            // have re-created. Only when nothing replaced it; a replacement chosen by the
            // query's autocomplete must not overwrite what is being typed.
            if selectedNote == nil { explicitSelectionToken += 1 }
        }
    }

    /// The library's display order: most recently modified first. Ties break on title so
    /// the order is total and stable — otherwise two notes written in the same second
    /// could swap places between scans. Two notes can share a title as well (the same
    /// name in two formats, "Ideas.txt" and "Ideas.md"), so the filename settles what the
    /// title cannot.
    private func sorted(_ notes: [Note]) -> [Note] {
        notes.sorted(by: Self.precedes)
    }

    /// The display order's comparator, named so that `sorted` and `isSorted` cannot drift
    /// apart — an "is it already sorted" test that disagreed with the sort would either
    /// re-sort a settled list forever or leave an unsorted one alone.
    private static func precedes(_ lhs: Note, _ rhs: Note) -> Bool {
        if lhs.modificationDate != rhs.modificationDate {
            return lhs.modificationDate > rhs.modificationDate
        }
        let byTitle = lhs.title.localizedStandardCompare(rhs.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return lhs.url.lastPathComponent < rhs.url.lastPathComponent
    }

    /// Whether `notes` is already in display order.
    ///
    /// One linear pass over adjacent pairs, against 1.6ms for a full `sorted` at twenty
    /// thousand notes. The common case after a write is that nothing moved — the note just
    /// written was already the most recently modified — so this lets the re-sort and the
    /// refilter that follows it be skipped.
    private static func isSorted(_ notes: [Note]) -> Bool {
        guard notes.count > 1 else { return true }
        for index in 1..<notes.count where precedes(notes[index], notes[index - 1]) {
            return false
        }
        return true
    }

    // MARK: - Filtering

    /// Re-runs the search and republishes `filteredNotes`.
    ///
    /// - Parameters:
    ///   - forceUncached: Pass true whenever the note set has changed, so the filter
    ///     discards its narrowing state instead of narrowing from a result computed
    ///     against a library that no longer holds.
    ///   - queryChanged: True only from `searchText`'s setter. A query change is the one
    ///     event allowed to move the selection off a note that no longer matches; every
    ///     other caller — a write's re-sort, a rescan, an edit — keeps the selected note
    ///     listed and selected. See `pinnedNote`.
    private func applyFilter(forceUncached: Bool = false, queryChanged: Bool = false) {
        // A pinned note sits in `filteredNotes` without matching, so that array is not a
        // result the filter may narrow from.
        let uncached = forceUncached || pinnedNote != nil
        if uncached { filter.invalidate() }

        filteredNotes = filter.filter(
            query: searchText,
            allNotes: allNotes,
            previousResults: filteredNotes,
            forceUncached: uncached)

        // Keep the selection inside the visible result set. When the current selection
        // still matches, it is left alone — narrowing a search should not move the
        // selection off a note the person is reading.
        if let selected = selectedNote, filteredNotes.contains(where: { $0 === selected }) {
            pinnedNote = nil
            return
        }

        // The selected note fell out of the results for a reason other than the query
        // changing: its own text was edited, or a save re-sorted the library. It is kept —
        // listed, at its place in the display order, and selected — rather than have the
        // editor pulled out from under the person. Only a note still in the library
        // qualifies; one that was just deleted, or renamed away, has nowhere to sit.
        if !queryChanged, !searchText.isEmpty, let selected = selectedNote,
           allNotes.contains(where: { $0 === selected }) {
            let index = filteredNotes.firstIndex { Self.precedes(selected, $0) }
                ?? filteredNotes.endIndex
            filteredNotes.insert(selected, at: index)
            pinnedNote = selected
            return
        }
        pinnedNote = nil

        // With nothing typed, NOTHING is selected. An empty query means the person is not
        // looking for anything, so opening a note on their behalf answers a question that
        // was not asked.
        //
        // Making this a rule about the query — rather than a flag for the duration of one
        // deselection — is also what makes closing a note stick: clearing the query
        // re-runs the filter, and so do rescans and app activation, all of which would
        // otherwise hand a selection straight back.
        guard !searchText.isEmpty else {
            selectedNote = nil
            return
        }

        // Otherwise select what the query autocompletes to — the note whose title the
        // query is a prefix of — falling back to the first result.
        if let index = NoteFilter.autocompleteIndex(in: filteredNotes, query: searchText) {
            selectedNote = filteredNotes[index]
        } else {
            selectedNote = filteredNotes.first
        }
    }

    // MARK: - Selection

    /// Selects `note` on the person's behalf. Every deliberate selection — a click in the
    /// list, an arrow key in the search field — comes through here; the filter's own
    /// housekeeping assigns `selectedNote` directly instead, and deliberately does not bump
    /// `explicitSelectionToken`.
    func select(_ note: Note?) {
        guard note !== selectedNote else { return }
        // The outgoing note's pending edit is flushed rather than dropped: the debounce
        // is a batching device, not a license to lose the last few characters typed.
        Task { await flushPendingWrite() }
        selectedNote = note
        explicitSelectionToken += 1
        Preferences.lastSelectedNotePath = note?.url.path(percentEncoded: false)

        // Raised here rather than anywhere the editor is built, because opening the note
        // is the moment the person is owed the explanation and this is the one path a
        // deliberate opening takes. See `announceReadOnly(_:)`.
        announceReadOnly(note)
    }

    /// Closes the selected note: nothing is selected, the query is cleared, and the body
    /// area returns to its "nothing selected" placeholder.
    ///
    /// What Escape does from inside the note body, and what File ▸ Close Selected Note
    /// does: back all the way out of a note rather than merely move the keyboard. The
    /// search field follows — no selected note, no title, so it shows its placeholder.
    ///
    /// The pending body edit is flushed, exactly as `select(_:)` flushes it.
    func closeSelectedNote() {
        guard selectedNote != nil || !searchText.isEmpty else { return }
        Task { await flushPendingWrite() }

        // The field is emptied and the list deselected. Order does not matter — with the
        // query empty the filter selects nothing (see `applyFilter`).
        searchText = ""
        selectedNote = nil
        explicitSelectionToken += 1
        Preferences.lastSelectedNotePath = nil
    }

    /// Reselects the note that was selected when the app last quit, if it still exists.
    ///
    /// Used by `adopt(folder:isInitialLoad:)`, which has no library-building loop to
    /// piggyback on. `bootstrap()` deliberately does NOT call this: it captures the
    /// restored note as it builds each one, applying the identical rule without a second
    /// pass over the library. Change one and change the other.
    ///
    /// Does nothing when `Preferences.rememberLastSelectedAtLaunch` is off: the app then
    /// launches with nothing selected, which — the query being empty — is the state
    /// `applyFilter` and `closeSelectedNote` already agree on, so no other code has to know
    /// about the setting. The recorded path is deliberately left in defaults; see the
    /// setting's own documentation.
    private func restoreLastSelection() {
        guard Preferences.rememberLastSelectedAtLaunch else { return }
        guard let path = Preferences.lastSelectedNotePath else { return }
        selectedNote = allNotes.first { $0.url.path(percentEncoded: false) == path }
    }

    // MARK: - Editing

    /// Records an in-editor body change and schedules the debounced write.
    ///
    /// The in-memory note is updated synchronously so that search results and the list
    /// preview reflect the edit immediately; only the disk write is deferred.
    func updateBody(_ body: String, for note: Note) {
        // A note nvNotes will not write back is not one it will accept edits to either.
        // The editor is put into a read-only state for exactly these notes, so this is a
        // backstop against a path that bypasses it — not the primary defense.
        guard note.isEditable else { return }

        note.updateBodyFromEditor(body)

        // An edit starts the editor's undo history; deletions are no longer what ⌘Z undoes.
        discardDeletionUndo()

        // The edit changed searchable text, so a note being typed into can fall into or
        // out of the active query. Only the EDITED note can have changed, so only it is
        // re-evaluated, and never with a full pass over the library.
        if !searchText.isEmpty {
            // Linear and short-circuiting: the list is ordered by modification date, so
            // from its first save the note being typed into sits at index 0 and the scan
            // ends on the first element. Even a full walk of twenty thousand notes is
            // 0.3ms.
            let isListed = filteredNotes.contains { $0 === note }
            let isMatching = NoteFilter.matches(note, query: searchText)
            if isListed, !isMatching {
                // Still listed, no longer matching: the note stays exactly where it is —
                // the person is typing in it — and is recorded as pinned so that the next
                // pass knows the visible list is not the filter's own result. See
                // `pinnedNote`. Nothing is refiltered: the row is already at its place in
                // the display order, and the pin would only put it back there.
                pinnedNote = note
            } else if !isListed, isMatching {
                // Typed back into the results. Reached only through a caller other than
                // the editor — the editor's note is the selected one, which `applyFilter`
                // always keeps listed — but a note that matches belongs in the list, so the
                // full pass is paid here rather than left to whichever event comes next.
                applyFilter(forceUncached: true)
                scheduleWrite(for: note)
                return
            }
        }

        // The note's PREVIEW changed. The list refreshes its visible rows' contents in
        // place when this revision moves — see `NotesTableRepresentable.updateNSView`.
        // Unconditional: typing into a note with an empty search field would otherwise
        // leave its row showing the preview from when it was opened. A revision rather
        // than re-assigning `filteredNotes` to itself: that notifies observers, but the
        // list's inputs then compare identical and SwiftUI never calls `updateNSView`.
        listContentRevision &+= 1

        scheduleWrite(for: note)
    }

    private func scheduleWrite(for note: Note) {
        // A pending write for a DIFFERENT note must be flushed, not canceled — otherwise
        // switching notes mid-debounce discards the previous note's edit. That flush is
        // passed no generation: it is settling an outgoing note and must not clear the
        // pending slot, which by then belongs to the note being typed into.
        if let pendingNote = pendingWriteNote, pendingNote !== note {
            let outgoing = pendingWriteNote
            pendingWrite?.cancel()
            pendingWrite = nil
            pendingWriteNote = nil
            if let outgoing { Task { await self.write(outgoing, generation: nil) } }
        } else {
            pendingWrite?.cancel()
        }

        writeGeneration &+= 1
        let generation = writeGeneration
        pendingWriteNote = note
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: Preferences.noteWriteDebounce)
            guard !Task.isCancelled else { return }
            await self?.write(note, generation: generation)
        }
    }

    /// Writes `note` to disk now and folds the resulting on-disk stamp back into the
    /// in-memory record, so the next rescan does not mistake the app's own write for an
    /// external edit.
    /// - Parameter generation: The scheduling token this write was started under, or nil
    ///   for a write settling a note the pending slot no longer refers to. The slot is
    ///   cleared at the end only if it still describes THIS write — otherwise a keystroke
    ///   during a write in flight schedules a fresh debounce task, the in-flight write
    ///   completes and nils the slot, and `flushPendingWrite` on quit sees nothing
    ///   outstanding while that new task is still pending.
    /// - Returns: True when the note's current text is now on disk. False means it is not,
    ///   and that what is on screen is newer than the file — which the termination path has
    ///   to know about before it lets the process exit.
    @discardableResult
    private func write(_ note: Note, generation: Int?) async -> Bool {
        // Nothing to commit, and nothing that should be: a read-only note's in-memory body
        // is only ever what was read from disk.
        guard note.isEditable else { return true }

        // A note no longer in the library has nothing to be saved to. `delete(_:)` trashes
        // the file across an `await`, and a keystroke into the still-open editor during it
        // schedules a write that would otherwise land after the trash — where
        // `replaceContents` finds no original and re-creates the note just deleted.
        guard notesByURL[NoteFileStore.libraryKey(for: note.url)] === note else { return true }

        // Registered BEFORE the write, so the event it produces is already covered by the
        // time the monitor's debounce fires.
        noteSelfInflictedWrite(note.url)

        // Captured so a failure can tell whether the note was moved out from under the
        // write — its folder followed to a new path while this was in flight.
        let target = note.url

        var failed = false
        do {
            if let record = try await fileStore.write(body: note.body,
                                                      to: target,
                                                      encoding: note.encoding,
                                                      readOnlyReason: note.readOnlyReason) {
                // Only the stamp is taken from the round-trip. Applying the full record
                // would overwrite the body with what was on disk a moment ago and undo
                // anything typed while the write was in flight.
                lastScanStamps[record.libraryKey] = record.changeStamp
                note.applyDiskStamp(modificationDate: record.modificationDate)
                // Saved again, so a future failure is news once more.
                note.hasReportedWriteFailure = false
                lastWriteError = nil
                // A write can move the edited note in the modification-date order, so
                // re-sort — but only when it actually moved. After a note's first save it
                // is already at the head, so an unconditional re-sort plus uncached
                // refilter was 13ms at twenty thousand notes every 600ms while typing.
                if !Self.isSorted(allNotes) {
                    allNotes = sorted(allNotes)
                    applyFilter(forceUncached: true)
                }
            }
        } catch {
            // What is on screen is now newer than the file, so the person must be told
            // rather than left typing into text that is not being saved. The refusals this
            // raises (a character the file's legacy encoding cannot hold, a target outside
            // the notes folder) are all ones they can act on.
            Self.log("Write failed for \(note.title): \(error.localizedDescription)")
            lastWriteError = error
            // Not while terminating: `presentError` puts up a window-modal sheet that
            // returns immediately, so during termination it draws no frame before the
            // process exits. The termination path asks about the failure itself, with a
            // blocking alert that can also call the quit off. See
            // `confirmQuitDiscardingUnsavedNote()`.
            //
            // And not when the FOLDER is what failed: a write that lands in the moment
            // between the notes folder moving and the watch reporting it fails because its
            // parent is gone, and that is the folder's story to tell — either it is
            // followed to its new place and the edit written there (see
            // `relocateSourceFolderIfMoved()`), or the missing-folder alert explains it.
            // A "could not be saved" sheet ahead of either would be wrong or redundant.
            // Recognized two ways, since the relocation can land on either side of this
            // failure: the note has already been moved to the new path (`target` is
            // stale), or the folder the write aimed at is no longer reachable.
            // `hasReportedWriteFailure` is left alone in that case, so the failure is
            // still news if the write fails again on its own account.
            let folderMoved = target != note.url
            if !isTerminating, !folderMoved, await fileStore.sourceFolderIsReachable(),
               !note.hasReportedWriteFailure {
                note.hasReportedWriteFailure = true
                presentError(error)
            }
            failed = true
        }

        // Cleared only on SUCCESS, and only when no newer debounce has been scheduled
        // since. The pending slot is the only record that a note's text is newer than its
        // file, and `flushPendingWrite` consults it on the way out of `shutdown()`.
        // Clearing it after a FAILED write let a quit-after-dismissing-the-sheet find an
        // empty slot, report everything saved, and exit on unwritten text without raising
        // `confirmQuitDiscardingUnsavedNote()`. No retry is scheduled: a timer would only
        // reproduce the failure, and the next keystroke reschedules normally.
        if !failed, let generation, generation == writeGeneration, pendingWriteNote === note {
            pendingWriteNote = nil
            pendingWrite = nil
        }
        return !failed
    }

    /// Runs any outstanding debounced write immediately.
    ///
    /// - Returns: True when there was nothing outstanding, or when what was outstanding
    ///   reached the disk. False when the edit is still only in memory.
    @discardableResult
    private func flushPendingWrite() async -> Bool {
        guard let note = pendingWriteNote else { return true }
        pendingWrite?.cancel()
        pendingWrite = nil
        pendingWriteNote = nil
        // The slot has already been cleared here, and bumping the generation retires any
        // debounce task still in flight for this note so it cannot clear a slot that a
        // later keystroke has since refilled.
        writeGeneration &+= 1
        let saved = await write(note, generation: nil)

        // A failed flush puts the note BACK in the pending slot: the edit is still
        // unwritten and the slot is the only record of that, so a subsequent quit still
        // raises `confirmQuitDiscardingUnsavedNote()`. No retry is scheduled; the next
        // keystroke reschedules normally.
        if !saved { pendingWriteNote = note }
        return saved
    }

    // MARK: - Note Creation, Renaming, Deletion

    /// Creates a new note and selects it.
    ///
    /// The title comes from the search field: typing a title that matches nothing and
    /// pressing Return creates exactly that note. The query is then cleared so the new
    /// note is visible in an unfiltered list.
    func createNote() async {
        // Nothing to create into. The menu item is disabled in these states and the search
        // field's Return handler declines as well, so reaching here means something raced;
        // failing quietly is better than a filesystem error the person cannot act on.
        guard sourceFolderState == .ready else { return }

        // One creation at a time. The new note joins the library only after the `await`
        // below, so a second Return or ⌘N arriving meanwhile — key repeat, a double press
        // — still found the title absent and created "Title 2" beside it.
        guard !isCreatingNote else { return }
        isCreatingNote = true
        defer { isCreatingNote = false }

        let typed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = typed.isEmpty ? "Untitled" : typed

        do {
            let record = try await fileStore.createNote(title: title,
                                                        format: Preferences.newNoteFormat)
            let note = Note(record: record)

            allNotes = sorted(allNotes + [note])
            notesByURL[record.libraryKey] = note
            lastScanStamps[record.libraryKey] = record.changeStamp
            noteSelfInflictedWrite(record.url)

            // The note set has just grown, so the filter's narrowing state and every
            // per-note cursor describe a library that no longer holds. Invalidated BEFORE
            // the query is cleared, because clearing it runs `applyFilter` through
            // `searchText`'s `didSet` — which, left to itself, would filter the new library
            // against the old narrowed state and then be immediately redone by a second,
            // forced pass. One correct filter instead of one wrong one and one right one.
            let queryWasEmpty = searchText.isEmpty
            // Set before the refilter below publishes the new list, so the list sees both in
            // the same update.
            lastCreatedNote = note
            filter.invalidate()
            searchText = ""          // clears the query; triggers applyFilter via didSet

            // `searchText`'s `didSet` guards on the value actually changing, so it does not
            // fire for ⌘N with nothing typed — and the new note would never reach
            // `filteredNotes`. That one case is filtered explicitly.
            if queryWasEmpty { applyFilter(forceUncached: true) }
            selectedNote = note
            // Deliberate as selections get — the person typed the title and pressed
            // Return — so the search field is told to show it.
            explicitSelectionToken += 1
            // The person asked for a note to write in, so the keyboard follows it there.
            editorFocusRequest = note.id
            Preferences.lastSelectedNotePath = record.url.path(percentEncoded: false)
        } catch {
            Self.log("Create failed: \(error.localizedDescription)")
            presentError(error, title: "The note could not be created.")
        }
    }

    /// Opens `note` in another application — File ▸ Edit With and the list's contextual
    /// copy of it.
    ///
    /// The pending edit is flushed first. The debounce otherwise leaves up to
    /// `Preferences.noteWriteDebounce` of typing only in memory, so the other application
    /// opened the file without the last few keystrokes — and the write that followed then
    /// changed the file under it.
    func open(_ note: Note, withApplicationAt application: URL) async {
        await flushPendingWrite()
        ExternalEditors.open(note.url, with: application)
    }

    /// Converts `note` to `format` — File ▸ Convert to… and the list's contextual copy of
    /// it — keeping it selected at its new location. Its title and contents are unchanged;
    /// only its file's extension is. See `NoteFileStore.convert(url:to:)`.
    func convert(_ note: Note, to format: NoteFileFormat) async {
        guard note.format != format else { return }
        guard isInLibrary(note), !notesBeingDeleted.contains(ObjectIdentifier(note)) else { return }

        // One conversion at a time. A held ⌥⌘C repeats, and a second conversion started
        // before the first had moved the note would read the OLD path — then find its
        // destination taken by the first's result and report a collision with itself.
        guard !isConvertingNote else { return }
        isConvertingNote = true
        defer { isConvertingNote = false }

        // Any outstanding body write must land at the OLD path before the file moves.
        await flushPendingWrite()

        let oldURL = note.url
        do {
            let record = try await fileStore.convert(url: oldURL, to: format)

            noteSelfInflictedWrite(oldURL)
            noteSelfInflictedWrite(record.url)

            let oldKey = NoteFileStore.libraryKey(for: oldURL)
            notesByURL.removeValue(forKey: oldKey)
            lastScanStamps.removeValue(forKey: oldKey)

            note.applyRename(newTitle: record.title, newURL: record.url)
            moveSpellCheckingChoice(from: oldURL, to: record.url)
            notesByURL[record.libraryKey] = note
            lastScanStamps[record.libraryKey] = record.changeStamp

            // Only an open note has an editor to rebuild or a view flag to correct.
            let isSelected = selectedNote === note
            if isSelected {
                // A Markdown note's static view goes with its format. The editor rebuilt
                // for the converted note (see `noteFormatRevision`) re-states this itself
                // for a Markdown note; for a plain-text one nothing else would clear it.
                isShowingStaticMarkdown = false
                // The rebuild replaces the text view, so a keyboard that was in it would
                // be left nowhere — ⌥⌘C pressed mid-sentence must not end the typing. The
                // new editor claims it back (see `editorFocusRequest`). The static view's
                // text view goes with the rebuild too, so a keyboard there follows the
                // note into its new editor as well.
                let responder = NSApp.keyWindow?.firstResponder
                if responder is NoteTextView || responder is NoteMarkdownTextView {
                    editorFocusRequest = note.id
                }
            }
            noteFormatRevision &+= 1

            allNotes = sorted(allNotes)
            applyFilter(forceUncached: true)
            // The row's file-type badge follows the format; the rows are the same notes in
            // the same order, so this is what refreshes them.
            listContentRevision &+= 1
            // Unlike a rename, the selection is not reasserted: the note was selected when
            // the conversion was asked for, and if the person has since moved on, pulling
            // them back would be the conversion overriding them.
            if isSelected {
                explicitSelectionToken += 1
                Preferences.lastSelectedNotePath = record.url.path(percentEncoded: false)
            }
        } catch {
            Self.log("Convert failed for \(note.title): \(error.localizedDescription)")
            presentError(error, title: "The note could not be converted.")
        }
    }

    /// Renames `note`, keeping it selected at its new location.
    func rename(_ note: Note, to newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != note.title else { return }
        // A rename committed by a row whose note was deleted under it — the field editor
        // ends as the row leaves, and commits — has no file left to rename.
        guard isInLibrary(note), !notesBeingDeleted.contains(ObjectIdentifier(note)) else { return }

        // Whether the renamed note is the open one, as the rename begins. A rename can be
        // committed BY selecting another note (see `selectNote(at:)` in the list), and
        // must not take the selection back from it when it lands.
        let wasSelected = selectedNote === note

        // Any outstanding body write must land at the OLD path before the file moves.
        await flushPendingWrite()

        let oldURL = note.url
        do {
            let record = try await fileStore.rename(url: oldURL, to: trimmed)

            noteSelfInflictedWrite(oldURL)
            noteSelfInflictedWrite(record.url)

            let oldKey = NoteFileStore.libraryKey(for: oldURL)
            let newKey = record.libraryKey

            notesByURL.removeValue(forKey: oldKey)
            lastScanStamps.removeValue(forKey: oldKey)

            note.applyRename(newTitle: record.title, newURL: record.url)
            moveSpellCheckingChoice(from: oldURL, to: record.url)
            notesByURL[newKey] = note
            lastScanStamps[newKey] = record.changeStamp

            allNotes = sorted(allNotes)
            applyFilter(forceUncached: true)
            if wasSelected, selectedNote == nil || selectedNote === note {
                selectedNote = note
                // The note is the same object with a new title, and `Note` is not
                // observable — so the bump is what tells the search field its displayed
                // name is stale.
                explicitSelectionToken += 1
                Preferences.lastSelectedNotePath = record.url.path(percentEncoded: false)
            }
        } catch {
            Self.log("Rename failed for \(note.title): \(error.localizedDescription)")
            presentError(error, title: "The note could not be renamed.")
        }
    }

    /// Moves `note` to the Trash. If it was the selected note, nothing is selected
    /// afterward; the selection does not move to a neighbor.
    func delete(_ note: Note) async {
        guard isInLibrary(note), !notesBeingDeleted.contains(ObjectIdentifier(note)) else { return }
        notesBeingDeleted.insert(ObjectIdentifier(note))
        defer { notesBeingDeleted.remove(ObjectIdentifier(note)) }

        // Cancel rather than flush: writing a note about to be trashed would recreate it.
        // `hadPendingWrite` is remembered so the catch below can reschedule if the delete
        // fails — otherwise the note stays in the library with unsaved text and nothing to
        // write it.
        let hadPendingWrite = pendingWriteNote === note
        if hadPendingWrite {
            pendingWrite?.cancel()
            pendingWrite = nil
            pendingWriteNote = nil
        }

        do {
            let trashedURL = try await fileStore.delete(url: note.url)
            noteSelfInflictedWrite(note.url)
            if let trashedURL {
                let entry = TrashedNote(originalURL: note.url, trashedURL: trashedURL)
                deletionUndoStack.append(entry)
                if let undoManager = windowUndoManager {
                    let entryID = entry.id
                    undoManager.registerUndo(withTarget: self) { store in
                        Task { @MainActor in await store.undoDeletion(entryID: entryID) }
                    }
                    undoManager.setActionName(Self.deletionUndoActionName)
                }
            }

            // A keystroke during the `await` above refilled the slot for the note just
            // trashed. Dropped, as the cancellation at the top dropped the earlier one.
            if pendingWriteNote === note {
                pendingWrite?.cancel()
                pendingWrite = nil
                pendingWriteNote = nil
            }

            let key = NoteFileStore.libraryKey(for: note.url)
            moveSpellCheckingChoice(from: note.url, to: nil)
            notesByURL.removeValue(forKey: key)
            lastScanStamps.removeValue(forKey: key)
            allNotes.removeAll { $0 === note }

            // Deleting the open note closes it exactly as Close Selected Note does: nothing
            // selected, and the query cleared, so the search field is left empty.
            //
            // The query is cleared, not kept. With nothing selected the field shows the
            // query, and what the query held depended on how the note had been opened:
            // empty after a click or a creation, but the title itself (or a prefix of it)
            // when it was reached by typing. So the same deletion sometimes left the field
            // empty and sometimes left the deleted note's title in it — where Return
            // re-created the note just trashed.
            //
            // Done BEFORE the refilter: with a query still typed, `applyFilter` would
            // replace a selected note that has left the library with the query's best
            // match, opening a different note on its own.
            if selectedNote === note {
                selectedNote = nil
                searchText = ""
                // Bumped so the search field re-reads the store even when the query was
                // already empty and so did not change.
                explicitSelectionToken += 1
                Preferences.lastSelectedNotePath = nil
            }
            applyFilter(forceUncached: true)
        } catch {
            Self.log("Delete failed for \(note.title): \(error.localizedDescription)")
            // The note is still there, so its unwritten text still has somewhere to go.
            // Rescheduling restores exactly the state the cancellation above took away.
            if hadPendingWrite { scheduleWrite(for: note) }
            presentError(error, title: "The note could not be moved to the Trash.")
        }
    }

    /// Undoes the most recent deletion: moves the note back from the Trash to where it was
    /// and selects it, as it was when deleted. Driven by ⌘Z where the standard undo has
    /// nothing to undo — see `AppDelegate.undoKeyResponse(to:in:store:)`.
    func undoLastDeletion() async {
        await undoDeletion(entryID: nil)
    }

    /// Restores the deletion `entryID` names — the window undo manager's action for it —
    /// or the most recent one when nil.
    ///
    /// Also the most recent one when `entryID` names a deletion already restored: by ⌘Z
    /// in the editor, whose own undo history never holds the window's action for it (see
    /// `AppDelegate.undoKeyResponse(to:in:store:)`). That action stays behind in the
    /// window's undo manager, and would otherwise spend the next ⌘Z from the list
    /// restoring nothing.
    private func undoDeletion(entryID: UUID?) async {
        guard sourceFolderState == .ready, !isRestoringNote else { return }
        let index = entryID.flatMap { id in deletionUndoStack.firstIndex { $0.id == id } }
            ?? deletionUndoStack.indices.last
        guard let index else { return }
        let entry = deletionUndoStack.remove(at: index)
        isRestoringNote = true
        defer { isRestoringNote = false }

        do {
            let record = try await fileStore.restore(from: entry.trashedURL,
                                                     to: entry.originalURL)
            noteSelfInflictedWrite(record.url)
            // A rescan during the move may already have found it.
            let note = notesByURL[record.libraryKey] ?? Note(record: record)
            if notesByURL[record.libraryKey] == nil {
                allNotes = sorted(allNotes + [note])
                notesByURL[record.libraryKey] = note
            }
            lastScanStamps[record.libraryKey] = record.changeStamp

            // The note set has grown, so the filter starts over.
            applyFilter(forceUncached: true)
            if filteredNotes.contains(where: { $0 === note }) {
                selectedNote = note
                explicitSelectionToken += 1
                Preferences.lastSelectedNotePath = record.url.path(percentEncoded: false)
            }
        } catch {
            Self.log("Restore failed for \(entry.originalURL.lastPathComponent): \(error.localizedDescription)")
            presentError(error, title: "The note could not be restored from the Trash.")
        }
    }

    // MARK: - Per-Note Spell Checking

    /// Whether spelling is checked as the person types in `note`. On unless turned off for
    /// that note.
    func isSpellCheckingEnabled(for note: Note) -> Bool {
        !spellCheckingDisabledPaths.contains(note.url.path(percentEncoded: false))
    }

    /// Turns spell checking as you type on or off for `note` alone, and remembers it.
    func setSpellChecking(_ enabled: Bool, for note: Note) {
        let path = note.url.path(percentEncoded: false)
        guard enabled == spellCheckingDisabledPaths.contains(path) else { return }
        if enabled {
            spellCheckingDisabledPaths.remove(path)
        } else {
            spellCheckingDisabledPaths.insert(path)
        }
        Preferences.spellCheckingDisabledNotePaths = spellCheckingDisabledPaths
        Self.log("Spell checking \(enabled ? "on" : "off") for \(note.title)")
    }

    /// Carries a note's spell-checking choice from `oldURL` to `newURL` — a rename, or the
    /// notes folder moving — or drops it when `newURL` is nil (a delete).
    private func moveSpellCheckingChoice(from oldURL: URL, to newURL: URL?) {
        let oldPath = oldURL.path(percentEncoded: false)
        guard spellCheckingDisabledPaths.remove(oldPath) != nil else { return }
        if let newURL { spellCheckingDisabledPaths.insert(newURL.path(percentEncoded: false)) }
        Preferences.spellCheckingDisabledNotePaths = spellCheckingDisabledPaths
    }

    // MARK: - Error Presentation

    /// Tells the person why the note they have just opened cannot be edited.
    ///
    /// Without this, a file nvNotes will not write back opens as an empty editor that
    /// silently swallows every keystroke, with nothing on screen to distinguish it from an
    /// empty note.
    ///
    /// Window-modal (it describes one document and must not block a quit — the one alert
    /// that deliberately does block is `confirmQuitDiscardingUnsavedNote()`), and
    /// announced at most once per note. Called only from paths where the person DELIBERATELY opened
    /// the note, plus the rescan when the open note becomes read-only — never from
    /// `applyFilter`'s autocomplete selection, where an alert would steal focus out of the
    /// search field mid-word.
    private func announceReadOnly(_ note: Note?) {
        guard let note else { return }

        guard let reason = note.readOnlyReason else {
            // Editable, so a future failure for this file is worth reporting again.
            note.hasAnnouncedReadOnly = false
            return
        }
        // Still loading. It clears itself, and the person did not cause it.
        guard !reason.isTransient else { return }
        guard !note.hasAnnouncedReadOnly else { return }
        note.hasAnnouncedReadOnly = true

        Self.log("Announced read-only note \(note.title): \(reason.message)")

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(note.title)” cannot be edited."
        alert.informativeText = [reason.message, reason.remedy]
            .compactMap { $0 }
            .joined(separator: "\n\n")
        alert.addButton(withTitle: "OK")
        alert.presentAttached()
    }

    /// Surfaces a file-operation failure the person needs to know about — a name
    /// collision on rename, a folder that became unwritable. These are rare and always
    /// the direct result of an action just taken, so a modal alert is proportionate.
    ///
    /// - Parameter title: What failed, in the alert's headline. Defaults to the save
    ///   failure, the most common caller; create, rename, and delete name their own.
    private func presentError(_ error: any Error, title: String = "The note could not be saved.") {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = (error as? any LocalizedError)?.errorDescription
            ?? error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.presentAttached()
    }
}
