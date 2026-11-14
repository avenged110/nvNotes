// MARK: - FileStoreTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The disk layer: which files are notes, how they are named, and — above all — that a
// file is written back as the bytes it arrived in. Runs `NoteFileStore` against real
// files in Tests/Scratch/.

import Foundation
@testable import nvNotes

@MainActor
let fileStoreTests: [TestCase] = [

    ("Scan: .txt and .md are notes in any case; nothing else is", { run, scratch in
        let folder = try scratch.folder("scan-kinds")
        try folder.writing("Plain.txt", "plain")
        try folder.writing("Shouty.TXT", "shouty")
        try folder.writing("Mark.md", "# mark")
        try folder.writing("Loud.MD", "# loud")
        try folder.writing("Other.markdown", "no")
        try folder.writing("Rich.rtf", "no")
        try folder.writing("NoExtension", "no")
        try folder.writing(".hidden.txt", "no")
        // A DIRECTORY with a note's extension is not a note.
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Folder.md"), withIntermediateDirectories: true)
        try folder.appendingPathComponent("Folder.md").writing("Inner.txt", "no")

        let store = NoteFileStore()
        let adopted = await store.setSourceFolder(folder)
        run.expect(adopted, "the scratch folder is adopted")
        let records = try await store.scan(unchanged: [:])
        run.expectEqual(records.map(\.title).sorted(), ["Loud", "Mark", "Plain", "Shouty"],
                        "exactly the four note files are listed, by title")
        run.expectEqual(records.first { $0.title == "Mark" }?.body, "# mark",
                        "a Markdown note's body is its raw text")
        run.expect(records.allSatisfy { $0.readOnlyReason == nil }, "all four are editable")
        run.expect(records.allSatisfy { $0.libraryKey == NoteFileStore.libraryKey(for: $0.url) },
                   "each record carries the key the store would compute for it")
        run.expect(records.allSatisfy { $0.preview == Note.makePreview(from: $0.body) },
                   "and the preview the list would compute for it")
    }),

    ("Scan: an unchanged file is not re-read; a changed one is", { run, scratch in
        let folder = try scratch.folder("scan-unchanged")
        let kept = try folder.writing("Kept.txt", "kept")
        let edited = try folder.writing("Edited.md", "before")

        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        let first = try await store.scan(unchanged: [:])
        var stamps: [URL: NoteFileRecord.ChangeStamp] = [:]
        for record in first { stamps[NoteFileStore.libraryKey(for: record.url)] = record.changeStamp }

        try Data("after, and longer".utf8).write(to: edited)
        let second = try await store.scan(unchanged: stamps)
        let keptRecord = second.first { $0.url.lastPathComponent == kept.lastPathComponent }
        let editedRecord = second.first { $0.url.lastPathComponent == edited.lastPathComponent }
        run.expectEqual(keptRecord?.isMetadataOnly, true, "the untouched file is reported by stamp alone")
        run.expectEqual(editedRecord?.isMetadataOnly, false, "the rewritten file is read")
        run.expectEqual(editedRecord?.body, "after, and longer", "…and its new contents returned")
    }),

    ("Scan: a folder larger than one chunk returns every note exactly once", { run, scratch in
        let folder = try scratch.folder("scan-large")
        // Above the 256-file chunk size, so the concurrent decode path runs.
        for index in 0..<700 {
            try folder.writing("Note \(index).\(index % 3 == 0 ? "md" : "txt")", "body \(index)")
        }
        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        let records = try await store.scan(unchanged: [:])
        run.expectEqual(records.count, 700, "every file is reported")
        run.expectEqual(Set(records.map(\.url.lastPathComponent)).count, 700, "none twice")
        run.expect(records.allSatisfy { record in
            record.body == "body " + record.title.dropFirst("Note ".count)
        }, "each record carries its own file's contents")
    }),

    ("Create: new notes are .txt, and a taken title gets a numbered name", { run, scratch in
        let folder = try scratch.folder("create")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let first = try await store.createNote(title: "Ideas")
        let second = try await store.createNote(title: "Ideas")
        run.expectEqual(first.url.lastPathComponent, "Ideas.txt", "a new note is plain text")
        run.expectEqual(second.url.lastPathComponent, "Ideas 2.txt", "a second gets a suffix")
        run.expectEqual(try Data(contentsOf: first.url).count, 0, "and starts empty")
    }),

    ("Create: a title held by a Markdown note counts as taken", { run, scratch in
        let folder = try scratch.folder("create-cross-format")
        try folder.writing("Plan.md", "# plan")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let created = try await store.createNote(title: "Plan")
        run.expectEqual(created.url.lastPathComponent, "Plan 2.txt",
                        "no \"Plan.txt\" is created beside \"Plan.md\"")
        run.expectEqual(folder.visibleEntryNames, ["Plan 2.txt", "Plan.md"], "the folder holds both")
        run.expectEqual(try String(contentsOf: folder.appendingPathComponent("Plan.md"), encoding: .utf8),
                        "# plan", "the Markdown note is untouched")
    }),

    ("Rename: a note keeps its own format", { run, scratch in
        let folder = try scratch.folder("rename-format")
        let markdown = try folder.writing("Draft.md", "# draft")
        let plain = try folder.writing("Memo.txt", "memo")
        let shouty = try folder.writing("LOUD.TXT", "loud")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let renamedMarkdown = try await store.rename(url: markdown, to: "Final")
        let renamedPlain = try await store.rename(url: plain, to: "Letter")
        let renamedShouty = try await store.rename(url: shouty, to: "Quiet")
        run.expectEqual(renamedMarkdown.url.lastPathComponent, "Final.md", ".md stays .md")
        run.expectEqual(renamedMarkdown.body, "# draft", "with its contents")
        run.expectEqual(renamedPlain.url.lastPathComponent, "Letter.txt", ".txt stays .txt")
        run.expectEqual(renamedShouty.url.lastPathComponent, "Quiet.txt",
                        "an upper-case extension is normalized, as it always was")
        run.expectEqual(folder.visibleEntryNames, ["Final.md", "Letter.txt", "Quiet.txt"],
                        "nothing is left under an old name")
    }),

    ("Rename: collisions are refused, within a format and across formats", { run, scratch in
        let folder = try scratch.folder("rename-collision")
        let a = try folder.writing("A.txt", "a")
        try folder.writing("B.txt", "b")
        try folder.writing("C.md", "c")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        for target in ["B", "C"] {
            do {
                _ = try await store.rename(url: a, to: target)
                run.fail("renaming A to \(target) should have been refused")
            } catch NoteFileStoreError.nameAlreadyExists {
                // expected
            } catch {
                run.fail("renaming A to \(target) failed with the wrong error: \(error)")
            }
        }
        run.expectEqual(folder.visibleEntryNames, ["A.txt", "B.txt", "C.md"], "nothing moved")
        run.expectEqual(try String(contentsOf: folder.appendingPathComponent("C.md"), encoding: .utf8),
                        "c", "and nothing was overwritten")
    }),

    ("Rename: a case-only change works, even for a title shared across formats", { run, scratch in
        let folder = try scratch.folder("rename-case")
        let solo = try folder.writing("solo.md", "s")
        // A pair that already shares a title — put there by something other than the app.
        let paired = try folder.writing("pair.txt", "p")
        try folder.writing("pair.md", "q")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let renamedSolo = try await store.rename(url: solo, to: "Solo")
        let renamedPair = try await store.rename(url: paired, to: "Pair")
        run.expectEqual(renamedSolo.url.lastPathComponent, "Solo.md", "case-only rename of a Markdown note")
        run.expectEqual(renamedPair.url.lastPathComponent, "Pair.txt", "case-only rename within a pair")
        run.expectEqual(folder.visibleEntryNames, ["Pair.txt", "Solo.md", "pair.md"], "on disk")
    }),

    ("Write: a file is written back in the encoding and line endings it arrived in", { run, scratch in
        let folder = try scratch.folder("write-roundtrip")
        var utf16 = Data([0xFF, 0xFE])
        utf16.append("one\r\ntwo\r\n".data(using: .utf16LittleEndian)!)
        var utf8BOM = Data([0xEF, 0xBB, 0xBF])
        utf8BOM.append(Data("caf\u{E9}\nnext\n".utf8))
        let fixtures: [(name: String, bytes: Data)] = [
            ("Unix.txt", Data("alpha\nbeta\n".utf8)),
            ("Windows.md", Data("# alpha\r\nbeta\r\n".utf8)),
            ("ClassicMac.txt", Data("alpha\rbeta\r".utf8)),
            ("Mixed.txt", Data("alpha\r\nbeta\ngamma\r".utf8)),
            ("UTF16.txt", utf16),
            ("BOM.md", utf8BOM),
            ("Emoji.md", Data("# \u{1F600} caf\u{E9}\n- item\n".utf8)),
            ("Empty.txt", Data()),
        ]
        for fixture in fixtures { try folder.writing(fixture.name, bytes: fixture.bytes) }

        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        let records = try await store.scan(unchanged: [:])

        for fixture in fixtures {
            guard let record = records.first(where: { $0.url.lastPathComponent == fixture.name }) else {
                run.fail("\(fixture.name) was not scanned"); continue
            }
            run.expect(record.readOnlyReason == nil, "\(fixture.name) is editable")

            // Writing the body back unchanged must reproduce the file byte for byte.
            try await store.write(body: record.body, to: record.url,
                                  encoding: record.encoding, readOnlyReason: record.readOnlyReason)
            run.expectEqual(try Data(contentsOf: record.url), fixture.bytes,
                            "\(fixture.name) survives an unchanged save byte for byte")

            // An edit must come back as the edit, still in the file's own encoding.
            let edited = record.body + "added"
            try await store.write(body: edited, to: record.url,
                                  encoding: record.encoding, readOnlyReason: nil)
            let reread = await store.reread(url: record.url)
            run.expectEqual(reread?.body, edited, "\(fixture.name) reads back with the edit")
            run.expectEqual(reread?.encoding.encoding, record.encoding.encoding,
                            "\(fixture.name) keeps its encoding")
            run.expectEqual(reread?.encoding.hasByteOrderMark, record.encoding.hasByteOrderMark,
                            "\(fixture.name) keeps its byte-order mark")
        }
        run.expectEqual(folder.visibleEntryNames, fixtures.map(\.name).sorted(),
                        "saving leaves no extra files behind")
        let hidden = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .filter { $0.hasPrefix(".nvNotes-") }
        run.expectEqual(hidden, [], "nor any staging files")
    }),

    ("Write: refused rather than made lossy, misdirected, or forced", { run, scratch in
        let folder = try scratch.folder("write-refusals")
        let elsewhere = try scratch.folder("write-refusals-elsewhere")
        let latin = try folder.writing("Latin.txt", bytes: Data([0x63, 0x61, 0x66, 0xE9, 0x0A]))   // "café\n", Latin-1
        let outside = try elsewhere.writing("Outside.txt", "outside")

        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        guard let record = await store.reread(url: latin) else { run.fail("Latin.txt was not read"); return }
        run.expectEqual(record.body, "caf\u{E9}\n", "the legacy file decodes to the right text")
        run.expect(record.encoding.encoding != .utf8, "and is not mistaken for UTF-8")

        @MainActor func expectRefusal(_ label: String, _ attempt: @MainActor () async throws -> Void) async {
            do { try await attempt(); run.fail("\(label): the write should have been refused") }
            catch is NoteFileStoreError { /* expected */ }
            catch { run.fail("\(label): refused with the wrong error: \(error)") }
        }
        await expectRefusal("a character the file's encoding cannot hold") {
            try await store.write(body: "caf\u{E9} \u{1F600}\n", to: latin,
                                  encoding: record.encoding, readOnlyReason: nil)
        }
        await expectRefusal("a target outside the notes folder") {
            try await store.write(body: "overwritten", to: outside, encoding: .utf8, readOnlyReason: nil)
        }
        await expectRefusal("a read-only note") {
            try await store.write(body: "x", to: latin, encoding: record.encoding, readOnlyReason: .notText)
        }
        run.expectEqual(try Data(contentsOf: latin), Data([0x63, 0x61, 0x66, 0xE9, 0x0A]),
                        "the legacy file is untouched by the refused writes")
        run.expectEqual(try String(contentsOf: outside, encoding: .utf8), "outside",
                        "the file outside the folder is untouched")
    }),

    ("Decode: files that are not editable text are opened read-only", { run, scratch in
        let folder = try scratch.folder("decode-readonly")
        var generator = SeededGenerator(seed: 7)
        let binary = Data((0..<4096).map { _ in UInt8.random(in: 0...255, using: &generator) })
        try folder.writing("Binary.md", bytes: binary)
        try folder.writing("Nul.txt", bytes: Data([0x61, 0x00, 0x62, 0x00, 0x00, 0x00, 0x63]))
        // Sparse, so it costs no disk: one byte past the size limit.
        let huge = folder.appendingPathComponent("Huge.txt")
        FileManager.default.createFile(atPath: huge.path(percentEncoded: false), contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(Preferences.maximumNoteByteSize + 1))
        try handle.close()

        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        let records = try await store.scan(unchanged: [:])
        func reason(_ name: String) -> NoteReadOnlyReason? {
            records.first { $0.url.lastPathComponent == name }?.readOnlyReason
        }
        run.expectEqual(reason("Binary.md"), .notText, "random bytes named .md")
        run.expectEqual(reason("Nul.txt"), .notText, "text with NUL in it")
        run.expectEqual(reason("Huge.txt"), .tooLarge(Preferences.maximumNoteByteSize + 1), "an oversized file")
        run.expectEqual(try Data(contentsOf: folder.appendingPathComponent("Binary.md")), binary,
                        "scanning changes nothing on disk")
    }),

    ("Delete: the file leaves the folder", { run, scratch in
        let folder = try scratch.folder("delete")
        let doomed = try folder.writing("Doomed.md", "bye")
        try folder.writing("Kept.txt", "stay")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        try await store.delete(url: doomed)
        run.expectEqual(folder.visibleEntryNames, ["Kept.txt"], "only the other note remains")
        // Tidy the Trash: the file was moved there, as the app does for the person.
        let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                 appropriateFor: folder, create: false)
        if let trashed = trash?.appendingPathComponent("Doomed.md"),
           (try? String(contentsOf: trashed, encoding: .utf8)) == "bye" {
            try? FileManager.default.removeItem(at: trashed)
        }
    }),

    ("Titles: what is typed becomes a safe filename", { run, _ in
        run.expectEqual(NoteFileStore.sanitize(title: "a/b:c"), "a-b-c", "path separators")
        run.expectEqual(NoteFileStore.sanitize(title: "../../etc"), "-..-etc", "traversal cannot be expressed")
        run.expectEqual(NoteFileStore.sanitize(title: "line\none\ttwo"), "line one two", "newlines and tabs")
        run.expectEqual(NoteFileStore.sanitize(title: "  padded  "), "padded", "surrounding space")
        run.expect(!NoteFileStore.sanitize(title: ".hidden").hasPrefix("."), "no leading dot")
        run.expectEqual(NoteFileStore.sanitize(title: "..."), "", "dots alone are not a name")
        let long = NoteFileStore.sanitize(title: String(repeating: "\u{E9}", count: 400))
        run.expect(long.utf8.count + ".txt".utf8.count + " 99".utf8.count <= Preferences.maximumFilenameByteLength,
                   "a long title fits a filename with its extension and suffix")
        run.expect(!long.isEmpty, "…without being emptied")
    }),

    ("Create: a note is created in the format asked for, and a title stays one name", { run, scratch in
        let folder = try scratch.folder("create-format")
        try folder.writing("Plan.txt", "plan")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let fresh = try await store.createNote(title: "Fresh", format: .markdown)
        run.expectEqual(fresh.url.lastPathComponent, "Fresh.md", "a Markdown note is created as .md")
        let plan = try await store.createNote(title: "Plan", format: .markdown)
        run.expectEqual(plan.url.lastPathComponent, "Plan 2.md",
                        "no \"Plan.md\" is created beside \"Plan.txt\"")
        let plain = try await store.createNote(title: "Fresh", format: .plainText)
        run.expectEqual(plain.url.lastPathComponent, "Fresh 2.txt", "and the reverse holds for .txt")
    }),

    ("Convert: only the extension changes — bytes, encoding, and title are kept", { run, scratch in
        let folder = try scratch.folder("convert")
        let latinBytes = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])   // "café\n", Latin-1
        let latin = try folder.writing("Latin.txt", bytes: latinBytes)
        let markdown = try folder.writing("Doc.md", "# doc\r\n")
        let shouty = try folder.writing("LOUD.TXT", "loud")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        let before = await store.reread(url: latin)
        let toMarkdown = try await store.convert(url: latin, to: .markdown)
        run.expectEqual(toMarkdown.url.lastPathComponent, "Latin.md", ".txt becomes .md")
        run.expectEqual(toMarkdown.title, "Latin", "under the same title")
        run.expectEqual(try Data(contentsOf: toMarkdown.url), latinBytes, "byte for byte")
        run.expect(before?.encoding == toMarkdown.encoding, "in the same encoding")

        let toPlain = try await store.convert(url: markdown, to: .plainText)
        run.expectEqual(toPlain.url.lastPathComponent, "Doc.txt", ".md becomes .txt")
        run.expectEqual(toPlain.body, "# doc\r\n", "with its contents and line endings")

        let fromShouty = try await store.convert(url: shouty, to: .markdown)
        run.expectEqual(fromShouty.url.lastPathComponent, "LOUD.md", "an upper-case .TXT converts too")

        let unchanged = try await store.convert(url: fromShouty.url, to: .markdown)
        run.expectEqual(unchanged.url, fromShouty.url, "converting to the format a note has is a no-op")
        run.expectEqual(folder.visibleEntryNames, ["Doc.txt", "LOUD.md", "Latin.md"],
                        "nothing is left under an old name")
    }),

    ("Convert: a note is never converted onto an existing file", { run, scratch in
        let folder = try scratch.folder("convert-collision")
        let plain = try folder.writing("Twin.txt", "plain")
        try folder.writing("Twin.md", "markdown")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)

        do {
            _ = try await store.convert(url: plain, to: .markdown)
            run.fail("converting onto Twin.md should have been refused")
        } catch NoteFileStoreError.convertedNameExists(let name, let format) {
            run.expectEqual(name, "Twin", "the error names the title")
            run.expect(format == .markdown, "and the format converted to")
        } catch {
            run.fail("failed with the wrong error: \(error)")
        }
        run.expectEqual(folder.visibleEntryNames, ["Twin.md", "Twin.txt"], "nothing moved")
        run.expectEqual(try String(contentsOf: folder.appendingPathComponent("Twin.md"), encoding: .utf8),
                        "markdown", "and nothing was overwritten")
    }),

    ("Convert: a URL outside the notes folder is refused", { run, scratch in
        let folder = try scratch.folder("convert-outside")
        let elsewhere = try scratch.folder("convert-outside-elsewhere")
        let stray = try elsewhere.writing("Stray.txt", "stray")
        let store = NoteFileStore()
        await store.setSourceFolder(folder)
        do {
            _ = try await store.convert(url: stray, to: .markdown)
            run.fail("a file outside the folder should not be converted")
        } catch NoteFileStoreError.outsideSourceFolder {
            // expected
        } catch {
            run.fail("failed with the wrong error: \(error)")
        }
        run.expectEqual(elsewhere.visibleEntryNames, ["Stray.txt"], "the stray file is untouched")
    }),
]
