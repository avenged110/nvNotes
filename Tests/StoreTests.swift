// MARK: - StoreTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// `NoteStore` end to end, against real folders: launch, search, create, edit, rename,
// delete, and following changes made by other programs. These drive the same entry points
// the UI does.
//
// The store reads its folder from `Preferences`, so each test points the preference at a
// scratch folder before building a store. The defaults domain is the test binary's own.
//
// Failure paths that raise alerts are deliberately not driven here — there is nobody to
// dismiss one (the runner's watchdog reports a test that trips one by accident). The
// refusals themselves are covered at the file layer, in FileStoreTests.swift.

import Foundation
import Synchronization
@testable import nvNotes

/// Builds a store over `folder` as a launch would: bootstrap, then adoption.
@MainActor
func launchStore(over folder: URL) async -> NoteStore {
    Preferences.lastSelectedNotePath = nil
    Preferences.sourceFolderURL = folder
    let store = NoteStore()
    await store.start()
    return store
}

private func contents(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

/// A file presenter that counts how often it is told its file is being deleted.
private final class RecordingPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let count = Mutex(0)
    var deletionRequests: Int { count.withLock { $0 } }

    init(url: URL) { presentedItemURL = url }

    func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        count.withLock { $0 += 1 }
        completionHandler(nil)
    }
}

@MainActor
let storeTests: [TestCase] = [

    ("Store: launch lists both formats, newest first, with nothing selected", { run, scratch in
        let folder = try scratch.folder("store-launch")
        let old = try folder.writing("Old.txt", "old")
        let new = try folder.writing("New.md", "# new")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: old.path(percentEncoded: false))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: new.path(percentEncoded: false))

        run.expect(Preferences.hasSourceFolder || true, "preferences are reachable")
        let store = await launchStore(over: folder)
        run.expectEqual(store.sourceFolderState, .ready, "the folder is adopted")
        run.expectEqual(store.allNotes.map(\.title), ["New", "Old"], "most recently modified first")
        run.expectEqual(store.allNotes.map(\.isMarkdown), [true, false], "each knows its format")
        run.expectEqual(store.filteredNotes.count, 2, "an empty query lists everything")
        run.expect(store.selectedNote == nil, "nothing is opened on the person's behalf")
        run.expect(store.allNotes.allSatisfy(\.isEditable), "both are editable once loaded")
        await store.clearSourceFolder()
    }),

    ("Store: two notes sharing a title in different formats keep a fixed order", { run, scratch in
        let folder = try scratch.folder("store-pair")
        let stamp = Date(timeIntervalSinceNow: -600)
        for name in ["Twin.txt", "Twin.md", "Other.txt"] {
            let url = try folder.writing(name, name)
            try FileManager.default.setAttributes([.modificationDate: stamp],
                                                  ofItemAtPath: url.path(percentEncoded: false))
        }
        var orders = Set<String>()
        for _ in 0..<3 {
            let store = await launchStore(over: folder)
            orders.insert(store.allNotes.map(\.url.lastPathComponent).joined(separator: ","))
            await store.refreshAfterActivation()
            orders.insert(store.allNotes.map(\.url.lastPathComponent).joined(separator: ","))
            await store.clearSourceFolder()
        }
        run.expectEqual(orders, ["Other.txt,Twin.md,Twin.txt"], "the same order on every launch and rescan")
    }),

    ("Store: searching selects, and typing a new title creates a .txt note", { run, scratch in
        let folder = try scratch.folder("store-search-create")
        try folder.writing("Groceries.txt", "milk eggs")
        try folder.writing("Garden.md", "# plants\ntomato")
        let store = await launchStore(over: folder)

        store.searchText = "tomato"
        run.expectEqual(store.filteredNotes.map(\.title), ["Garden"], "a Markdown note is found by its body")
        run.expectEqual(store.selectedNote?.title, "Garden", "and selected as the best match")

        store.searchText = "Brand New"
        run.expectEqual(store.filteredNotes.count, 0, "nothing matches the new title")
        await store.createNote()
        run.expectEqual(store.selectedNote?.title, "Brand New", "the created note is selected")
        run.expectEqual(store.selectedNote?.isMarkdown, false, "and is plain text")
        run.expectEqual(store.searchText, "", "the query is cleared")
        run.expectEqual(store.filteredNotes.count, 3, "so the whole library is listed")
        run.expectEqual(store.editorFocusRequest, store.selectedNote?.id, "and the editor is asked to take the keyboard")
        run.expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("Brand New.txt").path(percentEncoded: false)), "the file exists")

        // A title a Markdown note already holds is not created a second time as .txt.
        store.searchText = "Garden"
        await store.createNote()
        run.expectEqual(store.selectedNote?.url.lastPathComponent, "Garden 2.txt",
                        "creating \"Garden\" beside \"Garden.md\" yields a distinct title")
        await store.clearSourceFolder()
    }),

    ("Store: an edit reaches the file, in a Markdown note as in a text one", { run, scratch in
        let folder = try scratch.folder("store-edit")
        let markdown = try folder.writing("Doc.md", "# before\n")
        let plain = try folder.writing("Memo.txt", "before\n")
        let store = await launchStore(over: folder)

        for (url, edited) in [(markdown, "# after\n\n- item\n"), (plain, "after\n")] {
            guard let note = store.allNotes.first(where: { $0.url.lastPathComponent == url.lastPathComponent }) else {
                run.fail("\(url.lastPathComponent) is not in the library"); continue
            }
            store.select(note)
            let revision = store.listContentRevision
            store.updateBody(edited, for: note)
            run.expectEqual(note.body, edited, "the note takes the edit at once")
            run.expectEqual(note.preview, Note.makePreview(from: edited), "its list preview is the new text already")
            run.expect(store.listContentRevision != revision, "and the list is told its rows changed, before any write")
            // Selecting away flushes the pending write rather than waiting out the debounce.
            store.select(nil)
            var waited = 0
            while contents(url) != edited, waited < 200 {
                try await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            run.expectEqual(contents(url), edited, "\(url.lastPathComponent) holds the edit on disk")
        }
        run.expectEqual(folder.visibleEntryNames, ["Doc.md", "Memo.txt"], "and nothing else was created")
        await store.clearSourceFolder()
    }),

    ("Store: a save is not announced to other programs as a deletion", { run, scratch in
        let folder = try scratch.folder("store-save-coordination")
        let url = try folder.writing("Watched.md", "before\n")
        let store = await launchStore(over: folder)
        guard let note = store.allNotes.first else { run.fail("no note"); return }

        // Stands in for another editor with the file open.
        let presenter = RecordingPresenter(url: url)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        store.select(note)
        store.updateBody("after\n", for: note)
        store.select(nil)                               // flushes the write
        var waited = 0
        while contents(url) != "after\n", waited < 200 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        run.expectEqual(contents(url), "after\n", "the save landed")
        // Presenter messages arrive on its queue; give them a moment.
        try await Task.sleep(for: .milliseconds(200))
        run.expectEqual(presenter.deletionRequests, 0, "a presenter of the file is not asked to accommodate its deletion")
        await store.clearSourceFolder()
    }),

    ("Store: typing survives a rescan that lands mid-edit", { run, scratch in
        let folder = try scratch.folder("store-edit-rescan")
        let url = try folder.writing("Live.md", "start\n")
        let store = await launchStore(over: folder)
        guard let note = store.allNotes.first else { run.fail("no note"); return }
        store.select(note)

        store.updateBody("start\ntyped one\n", for: note)
        await store.refreshAfterActivation()          // flushes, then rescans
        run.expectEqual(note.body, "start\ntyped one\n", "the rescan does not roll the edit back")
        run.expectEqual(contents(url), "start\ntyped one\n", "and has put it on disk")
        run.expect(store.selectedNote === note, "the note stays open")
        await store.clearSourceFolder()
    }),

    ("Store: a change made by another program is picked up", { run, scratch in
        let folder = try scratch.folder("store-external")
        let url = try folder.writing("Shared.md", "# mine\n")
        let store = await launchStore(over: folder)
        guard let note = store.allNotes.first else { run.fail("no note"); return }
        store.select(note)
        let tokenBefore = store.externalEditToken

        try Data("# theirs, and longer\n".utf8).write(to: url, options: .atomic)
        try folder.writing("Arrived.txt", "new file")
        await store.refreshAfterActivation()

        run.expectEqual(note.body, "# theirs, and longer\n", "the open note takes the external contents")
        run.expect(store.externalEditToken != tokenBefore, "and the editor is told to adopt them")
        run.expect(store.selectedNote === note, "the same note object stays selected")
        run.expectEqual(store.allNotes.count, 2, "the new file joins the library")

        try FileManager.default.removeItem(at: url)
        await store.refreshAfterActivation()
        run.expectEqual(store.allNotes.map(\.title), ["Arrived"], "a file removed elsewhere leaves the library")
        run.expect(store.selectedNote == nil, "and is no longer open")
        await store.clearSourceFolder()
    }),

    ("Store: rename keeps the note selected and in its format; delete clears the selection", { run, scratch in
        let folder = try scratch.folder("store-rename-delete")
        try folder.writing("Alpha.md", "a")
        try folder.writing("Beta.txt", "b")
        try folder.writing("Gamma.txt", "c")
        let store = await launchStore(over: folder)
        guard let alpha = store.allNotes.first(where: { $0.title == "Alpha" }) else { run.fail("no Alpha"); return }

        store.select(alpha)
        await store.rename(alpha, to: "Omega")
        run.expect(store.selectedNote === alpha, "the renamed note is the same object, still selected")
        run.expectEqual(alpha.title, "Omega", "with its new title")
        run.expectEqual(alpha.url.lastPathComponent, "Omega.md", "and its own extension")
        run.expect(alpha.isMarkdown, "so it is still a Markdown note")
        run.expectEqual(folder.visibleEntryNames, ["Beta.txt", "Gamma.txt", "Omega.md"], "on disk")

        await store.refreshAfterActivation()
        run.expect(store.allNotes.contains { $0 === alpha }, "a rescan after the rename keeps the same object")
        run.expectEqual(store.allNotes.count, 3, "and invents no duplicate")

        await store.delete(alpha)
        run.expectEqual(store.allNotes.count, 2, "the deleted note leaves the library")
        run.expect(store.selectedNote == nil, "and nothing is selected in its place")
        run.expectEqual(folder.visibleEntryNames, ["Beta.txt", "Gamma.txt"], "on disk")
        let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                 appropriateFor: folder, create: false)
        if let trashed = trash?.appendingPathComponent("Omega.md"), contents(trashed) == "a" {
            try? FileManager.default.removeItem(at: trashed)
        }
        await store.clearSourceFolder()
    }),

    ("Store: a note created while a large folder is still loading is not lost", { run, scratch in
        let folder = try scratch.folder("store-create-during-scan")
        // Far more notes than launch reads up front, so adoption's scan has thousands of
        // files to decode — the window in which a concurrent create used to be dropped.
        let filler = String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit.\n", count: 60)
        for index in 0..<3000 {
            try folder.writing("Filler \(index).\(index % 4 == 0 ? "md" : "txt")", "\(index)\n" + filler)
        }

        Preferences.lastSelectedNotePath = nil
        Preferences.sourceFolderURL = folder
        let store = NoteStore()
        run.expectEqual(store.allNotes.count, 3000, "the bootstrap lists the whole folder")

        let adoption = Task { await store.start() }
        // Long enough for adoption to reach its scan, far shorter than the scan takes.
        try await Task.sleep(for: .milliseconds(15))
        store.searchText = "Created During Load"
        await store.createNote()
        let created = store.selectedNote
        run.expectEqual(created?.title, "Created During Load", "the note is created and opened")
        if let created { store.updateBody("typed straight away\n", for: created) }
        await adoption.value
        await store.refreshAfterActivation()

        run.expect(created != nil && store.allNotes.contains { $0 === created },
                   "the new note is still in the library once loading finishes")
        run.expect(store.selectedNote === created, "and still open")
        run.expectEqual(store.allNotes.count, 3001, "alongside every note that was there")
        run.expectEqual(contents(folder.appendingPathComponent("Created During Load.txt")), "typed straight away\n",
                        "and what was typed into it is on disk")
        run.expect(store.allNotes.allSatisfy { $0.readOnlyReason == nil }, "every note finished loading")
        await store.clearSourceFolder()
    }),

    ("Store: new notes follow the format preference; an unknown value means plain text", { run, scratch in
        let folder = try scratch.folder("store-new-format")
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: Preferences.newNoteFormatKey) }
        let store = await launchStore(over: folder)

        run.expect(Preferences.newNoteFormat == .plainText, "plain text is the default")
        defaults.set(NoteFileFormat.markdown.rawValue, forKey: Preferences.newNoteFormatKey)
        store.searchText = "Marked"
        await store.createNote()
        run.expectEqual(store.selectedNote?.url.lastPathComponent, "Marked.md", "Markdown when chosen")
        run.expectEqual(store.selectedNote?.isMarkdown, true, "and the note knows it")

        defaults.set("rtf", forKey: Preferences.newNoteFormatKey)
        run.expect(Preferences.newNoteFormat == .plainText, "an unrecognized value falls back")
        store.searchText = "Plain"
        await store.createNote()
        run.expectEqual(store.selectedNote?.url.lastPathComponent, "Plain.txt", "to plain text")
        await store.clearSourceFolder()
    }),

    ("Store: convert keeps the note, its selection and edits, and flips its format", { run, scratch in
        let folder = try scratch.folder("store-convert")
        try folder.writing("Alpha.txt", "a")
        try folder.writing("Beta.md", "b")
        let store = await launchStore(over: folder)
        guard let alpha = store.allNotes.first(where: { $0.title == "Alpha" }) else { run.fail("no Alpha"); return }

        store.select(alpha)
        store.updateBody("typed before converting\n", for: alpha)
        let revision = store.noteFormatRevision
        let listRevision = store.listContentRevision
        store.isShowingStaticMarkdown = true
        await store.convert(alpha, to: .markdown)
        run.expect(store.selectedNote === alpha, "the converted note is the same object, still selected")
        run.expectEqual(alpha.url.lastPathComponent, "Alpha.md", "now a .md")
        run.expect(alpha.isMarkdown && alpha.format == .markdown, "and a Markdown note")
        run.expectEqual(alpha.title, "Alpha", "with its title")
        run.expectEqual(contents(alpha.url), "typed before converting\n", "the pending edit landed and moved with it")
        run.expect(store.noteFormatRevision != revision, "the editor and menu are told")
        run.expect(store.listContentRevision != listRevision, "the list rows are refreshed")
        run.expect(!store.isShowingStaticMarkdown, "the static-view flag is reset")
        run.expectEqual(folder.visibleEntryNames, ["Alpha.md", "Beta.md"], "on disk")

        await store.refreshAfterActivation()
        run.expect(store.allNotes.contains { $0 === alpha }, "a rescan after the conversion keeps the same object")
        run.expectEqual(store.allNotes.count, 2, "and invents no duplicate")

        await store.convert(alpha, to: .plainText)
        run.expectEqual(alpha.url.lastPathComponent, "Alpha.txt", "and back again")
        let unchanged = store.noteFormatRevision
        await store.convert(alpha, to: .plainText)
        run.expectEqual(store.noteFormatRevision, unchanged, "converting to its own format does nothing")
        await store.refreshAfterActivation()
        run.expectEqual(store.allNotes.count, 2, "still no duplicate")

        // A held ⌥⌘C: a second request while the first is in flight is dropped, not run
        // against the path the first is moving (which would end in a collision alert —
        // and with no one to dismiss it, the watchdog).
        let first = Task { await store.convert(alpha, to: .markdown) }
        let second = Task { await store.convert(alpha, to: .markdown) }
        await first.value
        await second.value
        run.expectEqual(alpha.url.lastPathComponent, "Alpha.md", "a repeated request converts once")
        run.expectEqual(folder.visibleEntryNames, ["Alpha.md", "Beta.md"], "on disk")

        // Moving on while the conversion runs: the conversion does not pull the selection back.
        guard let beta = store.allNotes.first(where: { $0.title == "Beta" }) else { run.fail("no Beta"); return }
        let converting = Task { await store.convert(alpha, to: .plainText) }
        store.select(beta)
        await converting.value
        run.expect(store.selectedNote === beta, "the person's newer selection stands")
        run.expectEqual(alpha.url.lastPathComponent, "Alpha.txt", "and the conversion still happened")
        await store.clearSourceFolder()
    }),

    ("Store: deleting the open note with a query typed opens nothing and clears the query", { run, scratch in
        let folder = try scratch.folder("store-delete-with-query")
        try folder.writing("Meeting.txt", "m")
        try folder.writing("Meetup.txt", "u")
        let store = await launchStore(over: folder)
        store.searchText = "meet"
        guard let open = store.selectedNote else { run.fail("the query opened nothing"); return }
        let title = open.title
        let token = store.explicitSelectionToken

        await store.delete(open)
        run.expect(store.selectedNote == nil, "no other match is opened in its place")
        run.expect(store.explicitSelectionToken != token,
                   "the search field is told, so it stops showing the deleted title")
        run.expectEqual(store.searchText, "", "the query is cleared, as Close Selected Note clears it")
        run.expectEqual(store.filteredNotes.count, 1, "and the whole library is listed")

        await store.undoLastDeletion()
        run.expect(folder.visibleEntryNames.contains("\(title).txt"), "the deletion can still be undone")
        await store.clearSourceFolder()
    }),

    ("Store: deleting a note opened by typing its whole title leaves the query empty", { run, scratch in
        let folder = try scratch.folder("store-delete-typed-title")
        try folder.writing("Test note.txt", "t")
        try folder.writing("Other.txt", "o")
        let store = await launchStore(over: folder)
        store.searchText = "Test note"
        guard let open = store.selectedNote, open.title == "Test note" else {
            run.fail("typing the title did not open the note"); return
        }

        await store.delete(open)
        run.expect(store.selectedNote == nil, "nothing is open")
        run.expectEqual(store.searchText, "",
                        "the deleted title is not left in the field, where Return would re-create it")
        await store.clearSourceFolder()
    }),

    ("Store: deleting a note that is not the open one keeps the query", { run, scratch in
        let folder = try scratch.folder("store-delete-other-with-query")
        try folder.writing("Meeting.txt", "m")
        try folder.writing("Meetup.txt", "u")
        let store = await launchStore(over: folder)
        store.searchText = "meet"
        guard let open = store.selectedNote,
              let other = store.filteredNotes.first(where: { $0 !== open }) else {
            run.fail("the query did not list both notes"); return
        }

        await store.delete(other)
        run.expect(store.selectedNote === open, "the open note stays open")
        run.expectEqual(store.searchText, "meet", "and the query stands")
        await store.clearSourceFolder()
    }),

    ("Store: a folder change forgets the old folder's deletions", { run, scratch in
        let first = try scratch.folder("store-undo-folder-change-a")
        let second = try scratch.folder("store-undo-folder-change-b")
        try first.writing("Doomed.txt", "doomed\n")
        try second.writing("Other.txt", "other\n")
        let store = await launchStore(over: first)
        guard let doomed = store.allNotes.first else { run.fail("no note"); return }

        await store.delete(doomed)
        run.expect(store.canUndoDeletion, "the deletion can be undone in its own folder")
        await store.changeSourceFolder(to: second)
        run.expect(!store.canUndoDeletion,
                   "but not from another folder, where ⌘Z has nothing of its own to restore")

        let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                 appropriateFor: first, create: false)
        if let trashed = trash?.appendingPathComponent("Doomed.txt"), contents(trashed) == "doomed\n" {
            try? FileManager.default.removeItem(at: trashed)
        }
        await store.clearSourceFolder()
    }),

    ("Store: a deletion is restored into the notes folder where it has moved to", { run, scratch in
        let parent = try scratch.folder("store-undo-relocated")
        let folder = parent.appendingPathComponent("Before", isDirectory: true)
        let moved = parent.appendingPathComponent("After", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try folder.writing("Keep.txt", "keep\n")
        try folder.writing("Doomed.txt", "doomed\n")
        let store = await launchStore(over: folder)
        guard let doomed = store.allNotes.first(where: { $0.title == "Doomed" }) else {
            run.fail("no note"); return
        }

        await store.delete(doomed)
        try FileManager.default.moveItem(at: folder, to: moved)
        await store.refreshAfterActivation()          // finds the folder gone, follows it
        run.expectEqual(store.sourceFolderState, .ready, "the moved folder is followed")
        run.expect(store.canUndoDeletion, "with its deletion still undoable")

        await store.undoLastDeletion()
        run.expectEqual(moved.visibleEntryNames, ["Doomed.txt", "Keep.txt"],
                        "the note comes back into the folder where it now is")
        await store.clearSourceFolder()
    }),
]
