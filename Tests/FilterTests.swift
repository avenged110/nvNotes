// MARK: - FilterTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The search filter. Its incremental path — narrowing the previous result as a query is
// typed, resuming each note from where the last keystroke matched — is an optimization of
// a much simpler rule, so it is tested against that rule: every token of the query appears
// somewhere in the title or the body, case-insensitively.

import Foundation
@testable import nvNotes

@MainActor
private func makeNote(_ title: String, _ body: String, modified: TimeInterval = 0,
                      fileExtension: String = "txt") -> Note {
    Note(record: NoteFileRecord(
        url: URL(fileURLWithPath: "/notes/\(title).\(fileExtension)"),
        title: title, body: body,
        modificationDate: Date(timeIntervalSince1970: modified), fileSize: body.utf8.count))
}

/// The rule the filter implements, written the slow, obvious way.
private func referenceMatch(title: String, body: String, query: String) -> Bool {
    let lowered = query.lowercased()
    let tokens: [Substring]
    if lowered.contains("\"") {
        tokens = lowered.split(separator: "\"")
    } else {
        tokens = lowered.split(whereSeparator: { " :\t\r\n".contains($0) })
    }
    let title = title.lowercased(), body = body.lowercased()
    return tokens.allSatisfy { title.contains($0) || body.contains($0) }
}

@MainActor
let filterTests: [TestCase] = [

    ("Filter: typing, deleting, and retyping always equals a full search", { run, _ in
        var generator = SeededGenerator(seed: 42)
        let words = ["alpha", "beta", "gamma", "delta", "Alphabet", "BETAMAX", "caf\u{E9}", "na\u{EF}ve",
                     "note", "notes", "markdown", "plain", "a", "ab", "abc", "to do", "x:y"]
        func phrase(_ count: Int) -> String {
            (0..<count).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ")
        }
        let notes = (0..<300).map { index in
            makeNote("\(phrase(Int.random(in: 1...3, using: &generator))) \(index)",
                     phrase(Int.random(in: 0...12, using: &generator)),
                     modified: TimeInterval(index))
        }

        let filter = NoteFilter()
        var previous: [Note] = notes
        var query = ""
        var mismatches = 0
        let alphabet = Array("abcdeglmnoptx \":\u{E9}")

        for step in 0..<1500 {
            // Mostly typing, sometimes deleting, occasionally starting over.
            let roll = Int.random(in: 0..<10, using: &generator)
            if roll < 6 || query.isEmpty {
                query.append(alphabet.randomElement(using: &generator)!)
            } else if roll < 9 {
                query.removeLast()
            } else {
                query = ""
            }

            let result = filter.filter(query: query, allNotes: notes,
                                       previousResults: previous, forceUncached: false)
            previous = result
            let expected = notes.filter { referenceMatch(title: $0.title, body: $0.body, query: query) }
            if result.count != expected.count || !zip(result, expected).allSatisfy({ $0 === $1 }) {
                mismatches += 1
                if mismatches <= 3 {
                    run.fail("step \(step), query \(query.debugDescription): "
                             + "filter returned \(result.count) notes, a full search finds \(expected.count)")
                }
            }
            // The store's one-note check must agree with the list filter.
            if let probe = notes.randomElement(using: &generator) {
                let listed = result.contains { $0 === probe }
                if NoteFilter.matches(probe, query: query) != listed {
                    mismatches += 1
                    if mismatches <= 3 {
                        run.fail("step \(step), query \(query.debugDescription): "
                                 + "matches(_:query:) disagrees with the filtered list")
                    }
                }
            }
        }
        run.expectEqual(mismatches, 0, "incremental results diverged from a full search")
    }),

    ("Filter: an edited note is searched by its new text", { run, _ in
        let note = makeNote("Shopping", "milk and eggs")
        let other = makeNote("Other", "nothing relevant")
        let filter = NoteFilter()
        var result = filter.filter(query: "mil", allNotes: [note, other], previousResults: [], forceUncached: true)
        run.expect(result.count == 1 && result[0] === note, "found by its body")

        note.updateBodyFromEditor("bread only")
        result = filter.filter(query: "milk", allNotes: [note, other], previousResults: result, forceUncached: false)
        run.expectEqual(result.count, 0, "no longer found once the word is gone, even when narrowing")
        result = filter.filter(query: "bread", allNotes: [note, other], previousResults: result, forceUncached: false)
        run.expect(result.count == 1 && result[0] === note, "and found by what replaced it")
    }),

    ("Filter: autocomplete picks the shortest title the query begins", { run, _ in
        let notes = [makeNote("Planning 2026", ""), makeNote("Plan", ""), makeNote("Plants", ""),
                     makeNote("Unrelated", "plan")]
        run.expectEqual(NoteFilter.autocompleteIndex(in: notes, query: "pla"), 1, "shortest prefix match")
        run.expectEqual(NoteFilter.autocompleteIndex(in: notes, query: "PLANT"), 2, "case-insensitively")
        run.expectEqual(NoteFilter.autocompleteIndex(in: notes, query: "lan"), nil, "prefix only, not substring")
        run.expectEqual(NoteFilter.autocompleteIndex(in: notes, query: ""), nil, "nothing for an empty query")
    }),

    ("Note: format, preview, and read-only guard", { run, _ in
        run.expect(makeNote("A", "", fileExtension: "md").isMarkdown, ".md is Markdown")
        run.expect(makeNote("A", "", fileExtension: "MD").isMarkdown, ".MD is Markdown")
        run.expect(!makeNote("A", "", fileExtension: "txt").isMarkdown, ".txt is not")
        run.expect(!makeNote("readme.md", "", fileExtension: "txt").isMarkdown, "\"readme.md.txt\" is not")

        run.expectEqual(makeNote("A", "\n\n  first\tline\n\nsecond   line").preview, "first line second line",
                        "the preview collapses whitespace and skips leading blank lines")

        // A record carries its key and preview so the main thread need not derive them;
        // both must be exactly what deriving them would give.
        let odd = URL(fileURLWithPath: "/notes/./sub/../Cafe\u{301} #1?.md")
        let record = NoteFileRecord(url: odd, title: "t", body: "b", modificationDate: .distantPast, fileSize: 1)
        run.expectEqual(record.libraryKey, NoteFileStore.libraryKey(for: odd), "a record's key is the store's key for its URL")
        let supplied = Note(record: NoteFileRecord(url: odd, title: "t", body: "the real body", modificationDate: .distantPast,
                                                   fileSize: 1, preview: "supplied preview"))
        run.expectEqual(supplied.preview, "supplied preview", "a note takes the preview its record brings")
        supplied.updateBodyFromEditor("typed since")
        run.expectEqual(supplied.preview, "typed since", "and recomputes it when edited")

        let locked = Note(record: NoteFileRecord(
            url: URL(fileURLWithPath: "/notes/Locked.txt"), title: "Locked", body: "original",
            modificationDate: .distantPast, fileSize: 8, readOnlyReason: .notText))
        locked.updateBodyFromEditor("typed over")
        run.expectEqual(locked.body, "original", "a read-only note does not accept an edit")
    }),
]
