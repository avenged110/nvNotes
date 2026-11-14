// MARK: - PiecewiseRenderingTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Rendering a large note in pieces at once (`NoteMarkdownRenderer.renderNote`) must give
// exactly what rendering it whole gives. Checked by comparing the two attribute by
// attribute — boxes by which paragraphs share them — over a corpus built to put every
// construct that carries state across blocks on both sides of every possible cut.

import AppKit
@testable import nvNotes

// MARK: - Helpers

/// Everything about `text` that shows: its characters, and for each run of attributes a
/// description in which boxes are numbered by first appearance — so two renderings match
/// when they share boxes among the same paragraphs, whatever the boxes' identities.
private func canonicalDescription(of text: NSAttributedString) -> [String] {
    var blockNumbers: [ObjectIdentifier: Int] = [:]
    var tableNumbers: [ObjectIdentifier: Int] = [:]
    var noticeNumbers: [AnyHashable: Int] = [:]
    func number(_ block: NSTextBlock) -> String {
        let id = ObjectIdentifier(block)
        let number = blockNumbers[id] ?? { blockNumbers[id] = blockNumbers.count; return blockNumbers.count - 1 }()
        var description = "\(type(of: block))#\(number)"
        description += " w\(block.width(for: .border, edge: .minX)),\(block.width(for: .margin, edge: .minX))"
        description += " bg\(String(describing: block.backgroundColor))"
        if let cell = block as? NSTextTableBlock {
            let tableID = ObjectIdentifier(cell.table)
            let table = tableNumbers[tableID] ?? { tableNumbers[tableID] = tableNumbers.count; return tableNumbers.count - 1 }()
            description += " t\(table)[\(cell.startingRow),\(cell.startingColumn) \(cell.rowSpan)x\(cell.columnSpan)]"
        }
        return description
    }
    var runs: [String] = [text.string]
    unsafe text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
        var parts = ["\(range.location)+\(range.length)"]
        for key in attributes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let value = attributes[key]!
            switch value {
            case let style as NSParagraphStyle:
                parts.append("ps: a\(style.alignment.rawValue) h\(style.headIndent) f\(style.firstLineHeadIndent)"
                    + " s\(style.paragraphSpacing) b\(style.paragraphSpacingBefore) l\(style.lineBreakMode.rawValue)"
                    + " tabs\(style.tabStops.map(\.location)) [\(style.textBlocks.map(number).joined(separator: "; "))]")
            case let font as NSFont:
                parts.append("font: \(font.fontName) \(font.pointSize)")
            case let attachment as NSTextAttachment:
                parts.append("attachment: \(attachment.bounds) \(attachment.image?.size ?? .zero)")
            case let uuid as UUID:
                // Random per notice: numbered by first appearance instead.
                let number = noticeNumbers[uuid] ?? { noticeNumbers[uuid] = noticeNumbers.count; return noticeNumbers.count - 1 }()
                parts.append("\(key.rawValue): #\(number)")
            case let url as URL:
                parts.append("\(key.rawValue): \(url.absoluteString)")
            default:
                parts.append("\(key.rawValue): \(value)")
            }
        }
        runs.append(parts.joined(separator: " | "))
    }
    return runs
}

private let pieceOptions = NoteMarkdownRenderer.Options(fontSize: 13, fillCornerRadius: 3)

/// `markdown` rendered whole, and in as many as `count` pieces as `renderPieces` renders
/// them, without falling back to the whole: nil when the splitter made no cut, and
/// `rejected` when the checks refused one.
private func renderBothWays(_ markdown: String, pieces count: Int)
    -> (whole: NSAttributedString, pieces: NSAttributedString?, pieceCount: Int, rejected: Bool) {
    let source = NoteMarkdownRenderer.frontMatterAsCodeBlock(markdown) ?? markdown
    let whole = NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(markdown), options: pieceOptions)
    guard let split = NoteMarkdownSplitter.split(source, into: count) else { return (whole, nil, 1, false) }
    let pieces = NoteMarkdownRenderer.renderPieces(split, options: pieceOptions)
    return (whole, pieces, split.pieces.count, pieces == nil)
}

/// The first difference between two descriptions, for the failure message.
private func firstDifference(_ a: [String], _ b: [String]) -> String {
    if a.first != b.first {
        let x = Array(a.first ?? ""), y = Array(b.first ?? "")
        let index = zip(x, y).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset ?? min(x.count, y.count)
        let from = max(0, index - 40)
        return "text differs at \(index): …\(String(x[from..<min(x.count, index + 40)]).debugDescription) vs "
            + "…\(String(y[from..<min(y.count, index + 40)]).debugDescription)"
    }
    for (index, (x, y)) in zip(a, b).enumerated() where x != y {
        return "run \(index): \(x)\n      vs \(y)"
    }
    return "run count \(a.count) vs \(b.count)"
}

/// Pieces of note that between them carry every kind of state a cut could break, each
/// set off by blank lines so the corpus puts any two of them next to each other.
private let snippets: [String] = [
    "# Heading at the top or not",
    "Plain paragraph with **bold**, *italic*, `code`, ==highlight==, and a [[Wiki Link]].",
    "Another plain paragraph\nthat runs over two lines.",
    "Setext heading\n==============",
    "- bullet one\n- bullet two\n\n- loose bullet three",
    "1. first\n2. second\n\n   continued under second",
    "1) paren list\n2) next",
    "- item\nlazy continuation line",
    "Paragraph then a list\n- that interrupts it",
    "> A quote\n>\n> with two paragraphs",
    "> [!WARNING]\n> A callout.",
    "> quote one\n\n> quote two, a separate box",
    "```swift\nlet x = 1\n\n\nlet y = 2\n```",
    "~~~\ntilde fence\n\n# not a heading\n~~~",
    "````\n```\nnested fence text\n```\n````",
    "    indented code\n\n    more indented code",
    "| a | b |\n|---|:-:|\n| 1 | 2 |",
    "<!--\ncomment\n\nwith a blank line\n\nPlain-looking text inside\n-->",
    "<pre>\npre text\n\nPlain-looking text in pre\n</pre>",
    "<div align=\"center\">\n\n**centered**\n\n</div>",
    "<table>\n<tr><td>\n\nMarkdown in a cell\n\nMore plain-looking text\n\n</td><td>b</td></tr>\n</table>",
    "<table><tr><th>H</th></tr><tr><td colspan=2>wide</td></tr></table>",
    "A paragraph using a [reference link][ref] and [another][Ref Two].",
    "[ref]: https://example.com/one \"Title\"",
    "[Ref Two]: <https://example.com/two>",
    "[^1]: a footnote-like line, which is ordinary text",
    "Text with a footnote[^1] marker.",
    "---",
    "***",
    "Line with trailing break  \nand the next.",
    "<b>inline bold</b> at the start of a paragraph",
    "Plain text with a stray <table> mention in it",
    "## Second-level heading",
    "Paragraph after which nothing special happens.",
    "Emoji and accents: café ☕️ 日本語",
    "* star list\n\n  * nested\n\n    deep paragraph",
    "Text\n\n\n\nafter several blank lines",
    "+ plus list",
    "<details><summary>More</summary>\n\nHidden **text**\n\n</details>",
    "Paragraph interrupted\n<table><tr><td>by a table</td></tr></table>",
    "    <table><tr><td>indented: code, or a table's next tags</td></tr></table>",
    "<table>\n<tr><td>never closed</td></tr>",
    "# Heading\n[late]: /after-a-heading",
    "Uses [late] and [ref].",
    "<script>\nvar a = 1;\n\nPlain-looking script line\n</script>",
    "<?php\n\nPlain-looking processing text\n?>",
    "Text with ]: in the middle, and [brackets]: too",
]

/// A seeded generator, so a failure can be reproduced.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Tests

@MainActor
let piecewiseRenderingTests: [TestCase] = [
    ("Pieces: link definitions are told apart from text that merely holds \"]:\"", { run, _ in
        let cases: [(String, NoteMarkdownSplitter.DefinitionKind)] = [
            ("[a]: https://x", .definition),
            ("   [a b]: /url \"title\"", .definition),
            ("[a]: <with spaces> 'title'", .definition),
            ("[a]: /url (title)  ", .definition),
            ("[^1]: a footnote", .notDefinition),
            ("[a]: /url \"title\" trailing", .unsure),
            ("[a]: /url bar", .notDefinition),
            ("[a]:", .unsure),
            ("[a]: /url \"unclosed", .unsure),
            ("- [a]: /url", .unsure),
            ("> [a]: /url", .unsure),
            ("    [a]: /url", .unsure),
            ("text with [a]: inside", .notDefinition),
            ("[]: /url", .unsure),
            ("[a\\]b]: /url", .definition),
            ("[a[b]: /url", .notDefinition),
            ("[a]: /u(rl", .unsure),
            ("[a]: /u(r)l", .definition),
            ("[a]: <b", .unsure),
            ("[unfinished label", .unsure),
        ]
        for (line, expected) in cases {
            run.expectEqual(NoteMarkdownSplitter.definitionKind(line), expected, line.debugDescription)
        }
    }),

    ("Pieces: cuts fall only between plain blocks, and only where nothing spans them", { run, _ in
        func pieces(_ markdown: String) -> [String]? {
            NoteMarkdownSplitter.split(markdown, into: 50)?.pieces.map(String.init)
        }
        run.expectEqual(pieces("A\n\nB\n\nC")!, ["A\n\n", "B\n\n", "C"], "between paragraphs")
        run.expect(pieces("- a\n\nB") == nil, "not after a list")
        run.expect(pieces("A\n- b\n\nC") == nil, "not after a list that interrupts a paragraph")
        run.expect(pieces("```\nA\n\nB\n```") == nil, "not inside a fence")
        run.expect(pieces("<!--\n\nA\n\nB\n\n-->") == nil, "not inside a comment")
        run.expect(pieces("<table><tr><td>\n\nA\n\nB\n\n</td></tr></table>") == nil, "not inside an HTML table")
        run.expectEqual(pieces("<table></table>\n\nA\n\nB")!, ["<table></table>\n\nA\n\n", "B"],
                        "but after one closes")
        run.expect(pieces("A\n\n- b\n\nC") == nil, "not on either side of a list")
        run.expect(pieces("A\n\n> [a]: /url\n\nB\n\nC") == nil, "not at all with a definition in a quote")
        run.expect(pieces("A\n[a]: /url\n\nB\n\nC") == nil, "nor with one that may be paragraph text")
        run.expectEqual(NoteMarkdownSplitter.split("# H\n[a]: /url\n\nB\n\nC", into: 50)?.definitions,
                        "[a]: /url", "but one right after a heading is a definition")
        let defined = NoteMarkdownSplitter.split("[x]: /u\n\nA\n\nB\n\n[y]: /v", into: 50)
        run.expectEqual(defined?.definitions, "[x]: /u\n[y]: /v", "definitions are copied to every piece")
        run.expectEqual(defined?.definitionsByPiece ?? [], [["[x]: /u"], ["[y]: /v"]],
                        "and known by the piece each came from")
        run.expect(pieces("[a\nb]: /u\n\nA\n\nB") == nil, "not with a label that may run over two lines")
        run.expectEqual(pieces("A\r\n\r\nB")!, ["A\r\n\r\n", "B"], "CRLF lines")
        run.expectEqual(pieces("A\r\rB")!, ["A\r\r", "B"], "CR lines")
        let text = "A\n\nB\n\nC\n\nD"
        run.expectEqual(NoteMarkdownSplitter.split(text, into: 50)?.pieces.joined(), text,
                        "the pieces join back into the note")
    }),

    ("Pieces: rendering in pieces gives exactly what rendering whole gives", { run, _ in
        var generator = SplitMix64(state: 20261113)
        var compared = 0, totalPieces = 0, rejected = 0
        let trials = Int(ProcessInfo.processInfo.environment["NVNOTES_PIECE_TRIALS"] ?? "") ?? 120
        for trial in 0..<trials {
            let count = Int.random(in: 4...40, using: &generator)
            var parts = (0..<count).map { _ in snippets.randomElement(using: &generator)! }
            // Front matter, sometimes; CRLF, sometimes.
            if trial % 7 == 0 { parts.insert("---\ntitle: Test\ntags: [a, b]\n---", at: 0) }
            var note = parts.joined(separator: "\n\n")
            if trial % 5 == 0 { note = note.replacingOccurrences(of: "\n", with: "\r\n") }
            let (whole, pieces, pieceCount, wasRejected) = renderBothWays(note, pieces: Int.random(in: 2...30, using: &generator))
            if wasRejected { rejected += 1 }
            guard let pieces else { continue }
            compared += 1
            totalPieces += pieceCount
            let a = canonicalDescription(of: whole), b = canonicalDescription(of: pieces)
            if a != b {
                run.fail("trial \(trial), \(pieceCount) pieces: \(firstDifference(a, b))\n--- note ---\n\(note)")
                return
            }
        }
        print("    (\(compared) of \(trials) random notes cut, \(totalPieces) pieces in all, every one identical; "
              + "\(rejected) more cut by the splitter and refused by the checks)")
        run.expect(compared > trials / 3, "many random notes can be cut")
        run.expect(rejected <= compared / 20, "and few refused: each is rendered whole, at the whole's cost")
    }),

    ("Pieces: a large note renders in pieces, identically and faster", { run, _ in
        // A note like a real long one: prose, lists, code, tables, quotes, references.
        var generator = SplitMix64(state: 42)
        var parts: [String] = []
        // Not a table left unclosed: that makes the rest of the note the table, uncuttable.
        let ordinary = snippets.filter { !$0.contains("never closed") }
        while parts.reduce(0, { $0 + $1.utf8.count }) < 600_000 {
            parts.append(ordinary.randomElement(using: &generator)!)
        }
        let note = parts.joined(separator: "\n\n")

        let split = NoteMarkdownSplitter.split(note, into: 14)
        run.expectEqual(split?.pieces.count, 14, "the note is cut as asked")
        if let sizes = split?.pieces.map({ $0.utf8.count }), let largest = sizes.max(), let smallest = sizes.min() {
            run.expect(Double(largest) < Double(smallest) * 1.5, "into pieces of similar size: \(sizes)")
        }
        let wholeStarted = Date()
        let whole = NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(note), options: pieceOptions)
        let wholeTime = Date().timeIntervalSince(wholeStarted)
        let piecesStarted = Date()
        let pieces = NoteMarkdownRenderer.renderNote(note, options: pieceOptions)
        let piecesTime = Date().timeIntervalSince(piecesStarted)
        print(String(format: "    (%d KB: whole %.2f s, in pieces %.2f s — %.1f× on %d cores, unoptimized)",
                     note.utf8.count / 1024, wholeTime, piecesTime, wholeTime / piecesTime,
                     ProcessInfo.processInfo.activeProcessorCount))
        let a = canonicalDescription(of: whole), b = canonicalDescription(of: pieces)
        run.expect(a == b, "identical: \(a == b ? "" : firstDifference(a, b))")
        run.expect(split.map { NoteMarkdownRenderer.renderPieces($0, options: pieceOptions) != nil } == true,
                   "rendered in pieces, not refused and rendered whole")
        if ProcessInfo.processInfo.activeProcessorCount >= 4 {
            run.expect(piecesTime < wholeTime * 0.75, "faster with four or more cores")
        }

        // Small notes, and notes that cannot be cut, take the one-piece path unchanged.
        let small = "# Small\n\nNote."
        run.expect(canonicalDescription(of: NoteMarkdownRenderer.renderNote(small, options: pieceOptions))
                   == canonicalDescription(of: NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(small),
                                                                          options: pieceOptions)),
                   "a small note renders as before")
        let uncuttable = "- " + String(repeating: "list item\n- ", count: 20_000)
        run.expect(NoteMarkdownSplitter.split(uncuttable, into: 8) == nil, "one long list is not cut")
        run.expect(NoteMarkdownRenderer.renderNote(uncuttable, options: pieceOptions).length > 0,
                   "and renders whole")
    }),

    ("Pieces: the checks catch every cut the splitter gets wrong", { run, _ in
        // Each fools the splitter's reading of the lines; see `renderPieces`.
        let fooling: [(String, String)] = [
            ("a fence opened in a list item, then one at the top level",
             "- item\n\n  ```\n\nX\n\n  ```\n\nY\n\nZ\n\nW"),
            ("a comment opened in a list item, then a fence",
             "- a\n\n  <!--\n\n```\n\nX\n\n-->\n\nY\n\nZ\n```"),
            ("\"</table>\" in an attribute value",
             "<table><tr><td title=\"</table>\">x\n\nA\n\nB\n\nC"),
            ("a definition inside a comment the splitter lost track of",
             "- item\n\n  ```\n\nX\n\n<!--\n\n```\n\n[d]: /bogus\n\n-->\n\nA [d]\n\nB [d]\n\nC"),
            ("a definition the splitter skipped as code",
             "- a\n\n  ```\n\n[x]: /u\n\n- b\n\n  ```\n  y\n\nA [x]\n\nB [x]\n\nC [x]"),
        ]
        for (name, note) in fooling {
            let (whole, pieces, _, rejected) = renderBothWays(note, pieces: 50)
            run.expect(rejected, "\(name): refused")
            let rendered = NoteMarkdownRenderer.renderNote(note + String(repeating: "\n\nMore.", count: 30_000),
                                                           options: pieceOptions)
            let expected = NoteMarkdownRenderer.render(
                NoteMarkdownRenderer.parse(note + String(repeating: "\n\nMore.", count: 30_000)), options: pieceOptions)
            run.expect(rendered.string == expected.string, "\(name): rendered whole instead, correctly")
            _ = (whole, pieces)
        }
        // Avoided by the splitter itself.
        let avoided: [(String, String)] = [
            ("a table opened in a quote", "> <table><tr><td>\n\nA\n\nB\n\nC"),
            ("\"</table>\" inside a comment", "<table><tr><td>x <!-- </table> -->\n\nA\n\nB\n\nC"),
            ("a tag that only starts like </table>", "<table><tr><td>x</tablex>\n\nA\n\nB\n\nC"),
            ("a byte-order mark and definitions", "\u{FEFF}# Title\n\n[r]: /u\n\nA [r]\n\nB\n\nC"),
        ]
        for (name, note) in avoided {
            let (whole, pieces, _, rejected) = renderBothWays(note, pieces: 50)
            run.expect(!rejected, "\(name): not refused")
            if let pieces {
                run.expect(canonicalDescription(of: whole) == canonicalDescription(of: pieces), "\(name): identical")
            }
        }
        // And not refused for what only matters to text that follows: a note may end in
        // a list or an unclosed table, or show definition syntax in code.
        let ordinary: [(String, String)] = [
            ("a note that ends in a list", "A\n\nB\n\nC\n\n- x\n- y"),
            ("a note that ends in an unclosed table", "A\n\nB\n\nC\n\n<table><tr><td>x"),
            ("definition syntax in a code block", "A\n\n```\n[x]: /u\n[\n```\n\nB\n\nC"),
        ]
        for (name, note) in ordinary {
            let (whole, pieces, _, rejected) = renderBothWays(note, pieces: 50)
            run.expect(pieces != nil && !rejected, "\(name): rendered in pieces")
            if let pieces {
                run.expect(canonicalDescription(of: whole) == canonicalDescription(of: pieces), "\(name): identical")
            }
        }
    }),

    ("Pieces: the definition reader agrees with Foundation's parser", { run, _ in
        // Every line it calls a definition defines its label for the parser, and every one
        // it calls text does not. "Unsure" is free to go either way.
        let prefixes = ["", " ", "   ", "    ", "\t", "- ", "> ", "1. "]
        let labels: [(String, String)] = [("a", "a"), ("a b", "a b"), (" a ", "a"), ("A", "a"),
                                          ("a\\]", "a\\]"), ("", ""), ("^1", "^1")]
        let destinations = ["/u", "http://x.y/z", "<x y>", "<>", "/u(1)", "/u(", "/u)", "/u\\)", "<a<b>",
                            "<a", "((x))", "x)y("]
        let tails = ["", " ", " \"t\"", " 't'", " (t)", " \"t\" x", " x", " \"t", "\"t\"", " \"a\\\"b\"",
                     "  \"t\"  ", " (t(t))", "\t\"t\""]
        var checked = 0
        for prefix in prefixes { for (label, use) in labels { for destination in destinations { for tail in tails {
            let line = "\(prefix)[\(label)]: \(destination)\(tail)"
            let kind = NoteMarkdownSplitter.definitionKind(line)
            guard kind != .unsure else { continue }
            let parsed = NoteMarkdownRenderer.parse(line + "\n\nuse [\(use)] here")
            let defined = !String(parsed.characters).contains("use [")
            checked += 1
            if (kind == .definition) != defined {
                run.fail("\(line.debugDescription): read as \(kind), but the parser \(defined ? "defines" : "does not define") it")
            }
        }}}}
        run.expect(checked > 500, "enough lines were decided to mean something (\(checked))")
    }),
]
