// MARK: - MarkdownRenderer.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Turns a Markdown note's text into the attributed string its static view displays.
//
// Two steps, split by where each may run
// ──────────────────────────────────────
// PARSING is Foundation's (`AttributedString(markdown:)`), costs about 1.6 s per MB of
// Markdown (measured), and produces a `Sendable` value — so it runs off the main thread.
// STYLING walks that value's runs and builds an `NSAttributedString` out of fonts, colors,
// and paragraph styles. Neither needs the main actor; see "Threading" below and
// `NoteMarkdownPane` for the hand-off.
//
// What Foundation hands back
// ──────────────────────────
// With `.full` syntax the parser REMOVES the block structure from the characters and
// reports it as attributes instead: there is no newline between two paragraphs, no "- "
// before a list item, no "|" in a table. Each run carries a `presentationIntent` — the
// chain of blocks it sits in, innermost first, each with an identity — and an
// `inlinePresentationIntent` for emphasis, code, and the like. So everything that makes
// the result look like a document is put back here:
//
//   - Consecutive runs with the same intent chain are one LEAF block (a paragraph, a
//     heading, a table cell, a code block). Each leaf becomes one or more paragraphs.
//   - List markers are synthesized, once per list item, right-aligned in a tab column so
//     "9." and "10." line up on their periods' side.
//   - Block quotes, code blocks, thematic breaks, and tables are `NSTextBlock`s — TextKit
//     1's box model — which is what gives a quote its bar, a code block its full-width
//     background, and a table real columns that size to their contents.
//   - A cell with nothing in it has no characters and therefore no run; the gaps are
//     filled so later cells stay in their columns.
//
// Lists and boxes, nested either way
// ──────────────────────────────────
// A list's indentation is a paragraph indent; a box's position is the box's own margin.
// The two nest in both orders, and each order needs the other mechanism:
//
//   - A list INSIDE a box (a quote holding bullets) indents its paragraphs within the box.
//   - A box INSIDE a list (a code block under a bullet) is moved right by a left margin
//     equal to the list's indent, so the whole box sits under the item's text. Indenting
//     the paragraphs instead would leave the box full-width with its contents pushed in.
//
// `Shape` therefore splits a leaf's enclosing list items into those outside its outermost
// box and those inside it.
//
// Images
// ──────
// An image whose file is inside the notes folder is loaded and shown, scaled to fit. Any
// other image — on the web, embedded as data, outside the folder, missing, unreadable —
// is replaced by a NOTICE saying which of those it is. See `Builder.image`.
//
// HTML
// ────
// A subset is rendered (the tokenizer is in 23.22 MarkdownHTML.swift):
//
//   - inline: b strong i em u ins s strike del code kbd samp tt sub sup mark a br img
//   - blocks: p div center h1–h6 hr blockquote pre ul ol li details summary, and the
//     `align` attribute
//   - tables: table tr td th caption, with colspan, rowspan, and alignment; see
//     "HTML Tables"
//
// A tag outside the subset is not silently dropped: its text is shown and a notice marks
// where the tag was. Comments are the exception — being invisible is what they are for.
//
// Syntax beyond the parser's
// ──────────────────────────
// Foundation's parser does not know these, and passes them through as text; they are
// picked out of each finished leaf (see "Extensions to the Parser's Syntax"):
//
//   - "==highlight==", drawn as `<mark>` is.
//   - "[[Wiki Link]]", "[[Note|shown]]", "[[#Heading]]" — see `wikiLink(to:)`.
//   - GitHub callouts: a quote opening "[!NOTE]", "[!TIP]", "[!IMPORTANT]",
//     "[!WARNING]", or "[!CAUTION]" gets a colored bar and title.
//
// YAML front matter is the exception: it has to be dealt with BEFORE parsing, which
// would otherwise turn it into a rule and a heading — see `frontMatterAsCodeBlock`.
// (Bare "https://…" and "www." addresses need nothing: the parser links them itself.)
//
// Notices
// ───────
// Anything this file knows it is NOT showing as its author intended gets a notice — a
// tinted box with a warning glyph, reading what was left out and why — so a missing image
// or unstyled HTML is never mistaken for a fault in the note. A notice stands on lines of
// its own at the point where the thing was left out (in a table cell or a code block,
// where a box cannot go, it is tinted in the line instead). Notices carry
// `NoteMarkdownRenderer.noticeKey`.
//
// Threading
// ─────────
// Nothing here is main-actor: the whole pass builds a detached `NSAttributedString` out
// of immutable fonts, colors, and paragraph styles, and reads image files. Styling was
// measured at 2.3 s per MB of Markdown in an unoptimized build, so `NoteMarkdownPane`
// runs it in the background together with the parse.
//
// A large note is also cut into pieces that are parsed and styled concurrently — see
// `renderNote` and `NoteMarkdownSplitter` for where a note may be cut, and `CFText` and
// `concurrentParseLimit` for the two process-wide locks that otherwise serialize the work.
//
// No dependency on the rest of the app, deliberately: everything it needs is passed in.

import AppKit
import ImageIO
import Synchronization

// MARK: - NoteMarkdownRenderer

enum NoteMarkdownRenderer {

    // MARK: Parsing

    /// Parses `markdown`. Safe to call from any thread; never throws — text Foundation
    /// cannot parse at all comes back as itself, unstyled.
    nonisolated static func parse(_ markdown: String) -> AttributedString {
        parseAsIs(frontMatterAsCodeBlock(markdown) ?? markdown)
    }

    /// `parse` without the front-matter step, for text that has had it already.
    nonisolated private static func parseAsIs(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: source, options: options))
            ?? AttributedString(source)
    }

    /// `markdown` with its YAML front matter — a block between "---" lines at the very
    /// top — turned into a fenced code block, or nil when it has none. Left alone, the
    /// parser reads the opening line as a rule and the closing one as underlining the
    /// lines above it into a heading.
    ///
    /// Taken as front matter only if some line inside looks like a YAML key ("title:"),
    /// so a note that merely begins with a rule is not mistaken for one.
    nonisolated static func frontMatterAsCodeBlock(_ markdown: String) -> String? {
        guard markdown.hasPrefix("---") else { return nil }
        var lines: [Substring] = []
        var rest: Substring?
        var remaining = markdown[...]
        var isFirst = true
        while !remaining.isEmpty {
            // `isNewline`, not "\n": a CRLF is ONE Character, which "\n" does not match.
            let lineEnd = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
            let line = remaining[..<lineEnd]
            remaining = lineEnd == remaining.endIndex ? remaining[lineEnd...] : remaining[remaining.index(after: lineEnd)...]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isFirst {
                guard trimmed == "---" else { return nil }
                isFirst = false
            } else if trimmed == "---" || trimmed == "..." {
                rest = remaining
                break
            } else {
                // Checked as soon as it is seen, so a note that opens with a rule is not
                // read to its end looking for a closing line.
                if lines.isEmpty, line.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
                lines.append(line)
            }
        }
        // As in Pandoc, the opening line is followed directly by content: "---" and then a
        // blank line is a rule.
        guard let rest, let firstLine = lines.first,
              !firstLine.trimmingCharacters(in: .whitespaces).isEmpty,
              lines.contains(where: { $0.range(of: #"^\s*[A-Za-z0-9_-]+\s*:"#, options: .regularExpression) != nil })
        else { return nil }

        let body = lines.joined(separator: "\n")
        var longestBackticks = 0, run = 0
        for character in body {
            run = character == "`" ? run + 1 : 0
            longestBackticks = max(longestBackticks, run)
        }
        let fence = String(repeating: "`", count: max(3, longestBackticks + 1))
        return fence + "yaml\n" + body + "\n" + fence + "\n" + rest
    }

    /// The scheme of a wiki link's URL ("[[Note]]"); the URL's path is the target.
    static let wikiLinkScheme = "x-nvnotes-note"

    static func wikiLink(to target: String) -> URL? {
        var components = URLComponents()
        components.scheme = wikiLinkScheme
        components.path = target
        return components.url
    }

    /// The target of a wiki link's URL, or nil when `url` is not one.
    static func wikiLinkTarget(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == wikiLinkScheme else { return nil }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        return path.isEmpty ? nil : path
    }

    // MARK: Styling

    /// Everything about the rendering that is not the note's text.
    struct Options: Sendable {
        /// The body size; every other measure derives from it.
        var fontSize: CGFloat
        /// Corner radius of a code block's background.
        var fillCornerRadius: CGFloat = 0
        /// The widest an image is drawn; a wider one is scaled down to it.
        var maxImageWidth: CGFloat = 480
        /// The notes folder: what a relative image path is relative to, and the only
        /// place an image may be loaded from. Nil means no image can be shown.
        var notesFolder: URL?
    }

    /// Marks an inline notice. The value is the notice's message, a `String`.
    static let noticeKey = NSAttributedString.Key("nvNotes.markdown.notice")

    /// Marks a heading, for links to it within the note ("[see](#setup)"). The value is
    /// the heading's anchor — see `anchor(forHeading:)`.
    static let anchorKey = NSAttributedString.Key("nvNotes.markdown.anchor")

    /// Marks each heading as a whole — its words, and any notice moved out of it — so two
    /// headings with the same anchor can be told apart, even side by side. The value is a
    /// `UUID`, one per heading. See `uniqueAnchor(_:among:)`.
    static let headingKey = NSAttributedString.Key("nvNotes.markdown.heading")

    /// Marks a loaded image. The value is the image file's name, a `String`.
    static let imageKey = NSAttributedString.Key("nvNotes.markdown.image")

    /// Builds the displayable string for a parsed note. Safe to call from any thread.
    ///
    /// `continuesDocument` says the text is a later piece of a note, not its beginning —
    /// see `renderNote`.
    static func render(_ parsed: AttributedString, options: Options,
                       continuesDocument: Bool = false) -> NSAttributedString {
        var builder = Builder(options: options, continuesDocument: continuesDocument)
        builder.append(parsed)
        return builder.finish()
    }

    static func render(_ parsed: AttributedString,
                       fontSize: CGFloat,
                       fillCornerRadius: CGFloat = 0) -> NSAttributedString {
        render(parsed, options: Options(fontSize: fontSize, fillCornerRadius: fillCornerRadius))
    }

    /// The anchor a heading is linked by, GitHub-style: lowercased, punctuation dropped,
    /// spaces turned to hyphens — "Getting Started!" is "getting-started".
    static func anchor(forHeading text: String) -> String {
        var anchor = String()
        for character in text.lowercased() {
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                anchor.append(character)
            } else if character == " " {
                anchor.append("-")
            }
        }
        return anchor
    }

    /// The anchor that links to a heading whose anchor is `anchor`, given the headings
    /// before it — GitHub's rule, so links written for GitHub work here: the first
    /// "Setup" is "setup", the next "setup-1", then "setup-2", skipping any of those a
    /// heading already has. Call once per heading, in order, with the same `occurrences`.
    static func uniqueAnchor(_ anchor: String, among occurrences: inout [String: Int]) -> String {
        var result = anchor
        while occurrences[result] != nil {
            let count = occurrences[anchor, default: 0] + 1
            occurrences[anchor] = count
            result = anchor + "-\(count)"
        }
        occurrences[result] = 0
        return result
    }
}

// MARK: - Rendering in Pieces

extension NoteMarkdownRenderer {

    /// Below this many bytes a note is parsed and styled in one piece: the whole job takes
    /// well under a tenth of a second, less than starting the pieces would save.
    nonisolated static let piecewiseRenderByteThreshold = 96 * 1024

    /// The smallest piece worth a task of its own.
    nonisolated static let minimumPieceByteCount = 48 * 1024

    /// How many pieces are parsed at once, however many cores there are.
    ///
    /// Foundation's parser builds its result out of a structure that takes a random
    /// number, from a generator behind one process-wide lock, at every step. Measured on
    /// a 5 MB note with 14 cores: four parses at once cost about what one does each; at
    /// fourteen, each took six times as long. Styling has no such limit, so the pieces
    /// outnumber the parses and the styling of each finished piece overlaps the parsing
    /// of the next.
    nonisolated static let concurrentParseLimit = 4

    /// Parses and styles a whole note — what the static view shows. Safe to call from any
    /// thread; it blocks until done.
    ///
    /// A large note is cut into pieces that are parsed and styled concurrently, then
    /// joined — in about a third of the time (measured: 5 MB in 3.4 s rather than 10.6 s,
    /// optimized, 14 cores). The result is the same as rendering the note in one piece:
    /// `NoteMarkdownSplitter` proposes the cuts, and `renderPieces` confirms each against
    /// the parse itself, rendering the note whole if any is wrong. The tests compare the
    /// two renderings.
    nonisolated static func renderNote(_ markdown: String, options: Options) -> NSAttributedString {
        // Nil only once cancelled, and with no cancellation nothing cancels it.
        renderNote(markdown, options: options, cancellation: Cancellation())!
    }

    /// `renderNote`, abandoned partway — and nil — once `cancellation` is cancelled.
    nonisolated static func renderNote(_ markdown: String, options: Options,
                                       cancellation: Cancellation) -> NSAttributedString? {
        let source = frontMatterAsCodeBlock(markdown) ?? markdown
        let byteCount = source.utf8.count
        let pieceCount = min(ProcessInfo.processInfo.activeProcessorCount * 2, byteCount / minimumPieceByteCount)
        if byteCount >= piecewiseRenderByteThreshold, pieceCount > 1,
           let split = NoteMarkdownSplitter.split(source, into: pieceCount),
           let pieces = renderPieces(split, options: options, cancellation: cancellation) {
            return pieces
        }
        // Whole: too small to cut, impossible to cut, or a cut was wrong.
        guard !cancellation.isCancelled else { return nil }
        let parsed = parseAsIs(source)
        return render(parsed, options: options, cancellation: cancellation)
    }

    /// `render(_:options:)`, abandoned partway — and nil — once `cancellation` is
    /// cancelled.
    nonisolated static func render(_ parsed: AttributedString, options: Options,
                                   cancellation: Cancellation) -> NSAttributedString? {
        guard !cancellation.isCancelled else { return nil }
        var builder = Builder(options: options, cancellation: cancellation)
        builder.append(parsed)
        return cancellation.isCancelled ? nil : builder.finish()
    }

    /// Tells a render in progress that its result is no longer wanted. Checked between
    /// steps — pieces, a few thousand runs of styling, stretches of layout — so a
    /// cancelled render stops within a fraction of a second, apart from one parse already
    /// under way, which Foundation gives no way to interrupt.
    final class Cancellation: Sendable {
        private let flag = Atomic<Bool>(false)
        nonisolated init() {}
        nonisolated var isCancelled: Bool { flag.load(ordering: .relaxed) }
        nonisolated func cancel() { flag.store(true, ordering: .relaxed) }
    }

    /// Renders the pieces of `split` concurrently and joins them in order — or returns
    /// nil if a cut was not where the note can be cut.
    ///
    /// Confirming the cuts
    /// ───────────────────
    /// The splitter only reads lines, and a line's meaning can depend on any line above
    /// it: a fence opened inside a list item that the splitter took for a top-level one
    /// leaves it out of step with every fence after. So its cuts are proposals, and each
    /// is checked here against what the parser made of the piece before it. A cut is
    /// made after a group of plain lines and a blank line (see the splitter), so it is
    /// sound exactly when the parser made that group top-level text — a paragraph, a
    /// heading, or a table — rather than code, raw HTML, or part of a list or quote:
    /// then the blank line after it closed everything, and the next piece starts as the
    /// note started. By induction from the first piece, whose start is the note's, every
    /// piece is then parsed as it is within the note. Three checks, one per piece:
    ///
    ///   - its parse ends in top-level text (not checked for the last piece, which ends
    ///     where the note does);
    ///   - its styling ended with no HTML table open and not just after a list, the
    ///     builder state that outlives a block (again not for the last piece);
    ///   - no link definition copied from it turns up in its parse as code or HTML text
    ///     (the splitter took it for a definition where it was not one), and every line
    ///     the splitter skipped as code that could otherwise be a definition does (or the
    ///     splitter lost track of where code was, and a definition went uncopied).
    ///
    /// Once one piece is rejected — or the render is cancelled — the pieces not yet
    /// parsed or styled are skipped: their work could no longer be used.
    nonisolated static func renderPieces(_ split: NoteMarkdownSplitter.Split, options: Options,
                                         cancellation: Cancellation? = nil) -> NSAttributedString? {
        let results = RenderedPieces(count: split.pieces.count)
        let parsing = DispatchSemaphore(value: concurrentParseLimit)
        let lastIndex = split.pieces.count - 1
        DispatchQueue.concurrentPerform(iterations: split.pieces.count) { index in
            func abandoned() -> Bool {
                if cancellation?.isCancelled == true { results.reject() }
                return results.isRejected
            }
            // Copied definitions lead each piece, but trail the first: its start is the
            // note's, where a byte-order mark is only skipped as the very first thing.
            var piece = String(split.pieces[index])
            if !split.definitions.isEmpty {
                piece = index == 0 ? piece + split.definitions + "\n" : split.definitions + "\n\n" + piece
            }
            parsing.wait()
            // Checked after the wait, which is where a piece spends longest with nothing
            // done yet.
            guard !abandoned() else { parsing.signal(); return }
            let parsed = parseAsIs(piece)
            parsing.signal()
            guard !abandoned() else { return }
            guard index == lastIndex || endsInTopLevelText(parsed),
                  codeConfirms(definitions: split.definitionsByPiece[index],
                               skipped: split.skippedByPiece[index], in: parsed)
            else { results.reject(); return }
            var builder = Builder(options: options, continuesDocument: index > 0, cancellation: cancellation)
            builder.append(parsed)
            guard !abandoned() else { return }
            guard index == lastIndex || builder.endedWithNothingOpen else { results.reject(); return }
            results.store(builder.finish(), at: index)
        }
        guard let pieces = results.pieces else { return nil }
        // Joined into a Foundation string, not a `CFText` one: the text storage it goes
        // into is Foundation's, and copying into it from this is nearly free.
        let joined = NSMutableAttributedString()
        for piece in pieces { joined.append(piece) }
        return joined
    }

    /// Whether `parsed` ends in a paragraph, heading, or table at the top level.
    nonisolated private static func endsInTopLevelText(_ parsed: AttributedString) -> Bool {
        guard let last = parsed.runs.last, let intent = last.presentationIntent,
              last.inlinePresentationIntent?.contains(.blockHTML) != true
        else { return false }
        return intent.components.allSatisfy { component in
            switch component.kind {
            case .paragraph, .header, .table, .tableHeaderRow, .tableRow, .tableCell: true
            default: false
            }
        }
    }

    /// Whether `parsed` agrees with the splitter about which lines are code: none of
    /// `definitions` is a line of a code block or of raw HTML in it, and every one of
    /// `skipped` is.
    nonisolated private static func codeConfirms(definitions: [String], skipped: [String],
                                                 in parsed: AttributedString) -> Bool {
        guard !definitions.isEmpty || !skipped.isEmpty else { return true }
        var lines: Set<String> = []
        for run in parsed.runs {
            let isCode = run.presentationIntent?.components.contains(where: {
                if case .codeBlock = $0.kind { true } else { false }
            }) == true
            guard isCode || run.inlinePresentationIntent?.contains(.blockHTML) == true else { continue }
            for line in String(parsed[run.range].characters).split(whereSeparator: \.isNewline) {
                lines.insert(line.trimmingCharacters(in: .whitespaces))
            }
        }
        let trimmed = { (line: String) in line.trimmingCharacters(in: .whitespaces) }
        return !definitions.contains { lines.contains(trimmed($0)) }
            && skipped.allSatisfy { lines.contains(trimmed($0)) }
    }

    /// The pieces' renderings, written by the concurrent tasks each into its own slot.
    /// An `NSAttributedString` is not `Sendable`; each is handed over finished, by a task
    /// that keeps no reference to it.
    private final class RenderedPieces: @unchecked Sendable {
        private let lock = NSLock()
        private var slots: [NSAttributedString?]

        init(count: Int) { slots = Array(repeating: nil, count: count) }

        private var rejected = false

        func store(_ piece: NSAttributedString, at index: Int) {
            lock.withLock { slots[index] = piece }
        }

        /// A piece failed its check: the pieces cannot be used.
        func reject() { lock.withLock { rejected = true } }

        var isRejected: Bool { lock.withLock { rejected } }

        /// Every piece in order, or nil if one was rejected.
        var pieces: [NSAttributedString]? {
            lock.withLock { rejected ? nil : slots.map { $0 ?? NSAttributedString() } }
        }
    }
}

// MARK: - NoteMarkdownSplitter

/// Proposes where a note can be cut so that its pieces, parsed and styled separately,
/// come out exactly as the whole note would.
///
/// Proposes: it reads lines, not Markdown, and a line's meaning can depend on any line
/// above it. `NoteMarkdownRenderer.renderPieces` confirms every cut against the parse
/// and renders the note whole if one is wrong, so a misreading here costs time, never
/// correctness. The rules below are what make a wrong cut rare.
///
/// What a cut must not separate
/// ────────────────────────────
/// The parser and the builder both carry state from one block to the next, so a cut is
/// proposed only where none is carried:
///
///   - Containers. Lists, block quotes, and the paragraphs that continue them. A cut is
///     made only between two blank-line-separated GROUPS of lines that are both "plain"
///     — every line of the group before, and the first line of the group after, starts at
///     the margin with something that is not a list marker, ">", "<", a fence, an
///     indentation, a table pipe, or a link definition. After a blank line, a line like
///     that cannot continue a container, and the builder carries nothing past it.
///   - Blocks that run across blank lines: fenced code, and the HTML blocks that end at
///     a terminator rather than a blank line (comments, <pre>, <script>, <style>,
///     <textarea>, "<?", "<!X", CDATA). No cut is made inside one.
///   - HTML tables, which the builder collects across blocks (see "HTML Tables"). No cut
///     is made while more "<table" tags than "</table>" tags have been seen in HTML.
///   - Link reference definitions ("[label]: url"), which apply to the whole note
///     wherever they stand. Every one is copied into every piece; they render as nothing,
///     and as the first definition of a label is the one that counts, the copies, being
///     in the note's order, decide exactly as the note would.
///   - The note's start. A heading at the top has no space above it; later pieces are
///     told they are not the start (`continuesDocument`).
///
/// When a definition might be one the copying cannot reproduce — inside a list or quote,
/// spread over lines, after a line it may be continuing — the note is not cut at all.
/// Front matter is converted before splitting, so it is never in a later piece.
enum NoteMarkdownSplitter {

    /// One line of the note's bytes, indexed from 0 — a view into the scan's array, not a
    /// copy of the line. Every read is checked against the LINE's bounds, not merely the
    /// array's, so a helper that runs off the end of a line traps rather than reading the
    /// next one.
    struct NoteByteLine: RandomAccessCollection {
        private let bytes: [UInt8]
        private let base: Int
        let endIndex: Int
        var startIndex: Int { 0 }

        init(_ bytes: [UInt8], from start: Int, to end: Int) {
            precondition(0 <= start && start <= end && end <= bytes.count)
            self.bytes = bytes
            self.base = start
            self.endIndex = end - start
        }

        subscript(position: Int) -> UInt8 {
            precondition(position >= 0 && position < endIndex, "index out of the line")
            return bytes[base + position]
        }
    }

    struct Split {
        /// The note.
        var source: String
        /// The first definition of each link label in the note, in order, one per line;
        /// empty when there are none.
        var definitions: String
        /// The note, cut into consecutive pieces. Joined, they are the note.
        var pieces: [Substring]
        /// The lines of `definitions`, by the piece each was found in.
        var definitionsByPiece: [[String]]
        /// Lines skipped as code or raw HTML that could otherwise hold or begin a link
        /// definition, by piece. See `NoteMarkdownRenderer.renderPieces`.
        var skippedByPiece: [[String]]
    }

    /// Splits `source` into at most `count` pieces of roughly equal size, or returns nil
    /// when it cannot be split safely at all.
    nonisolated static func split(_ source: String, into count: Int) -> Split? {
        guard count > 1 else { return nil }
        var source = source
        source.makeContiguousUTF8()
        // Scanned as an array of the note's bytes rather than through a buffer pointer, so
        // every read is bounds-checked and nothing here opts out of memory safety. The
        // one copy costs about a millisecond per megabyte; `Span`, which would avoid it,
        // needs macOS 26.
        guard let (boundaries, definitions, skipped) = scan(Array(source.utf8)),
              !boundaries.isEmpty
        else { return nil }

        // The first safe cut at or after each even share of the text.
        let byteCount = source.utf8.count
        var cuts: [Int] = []
        var candidate = 0
        for share in 1..<count {
            let target = byteCount * share / count
            while candidate < boundaries.count,
                  boundaries[candidate] < target || boundaries[candidate] <= (cuts.last ?? 0) {
                candidate += 1
            }
            guard candidate < boundaries.count else { break }
            cuts.append(boundaries[candidate])
        }
        guard !cuts.isEmpty else { return nil }

        let utf8 = source.utf8
        var pieces: [Substring] = []
        var start = utf8.startIndex
        for cut in cuts {
            // A cut is at the start of a line, which is always a Character boundary.
            let end = utf8.index(utf8.startIndex, offsetBy: cut)
            pieces.append(source[start..<end])
            start = end
        }
        pieces.append(source[start...])
        func byPiece(_ lines: [(offset: Int, line: String)]) -> [[String]] {
            var result = Array(repeating: [String](), count: pieces.count)
            for line in lines {
                result[cuts.firstIndex(where: { line.offset < $0 }) ?? cuts.count].append(line.line)
            }
            return result
        }
        return Split(source: source,
                     definitions: definitions.map(\.line).joined(separator: "\n"),
                     pieces: pieces,
                     definitionsByPiece: byPiece(definitions),
                     skippedByPiece: byPiece(skipped))
    }

    // MARK: Scanning

    /// The byte offsets of the lines a piece may start at, and the note's link reference
    /// definitions — or nil when the note must not be cut.
    nonisolated private static func scan(_ bytes: [UInt8])
        -> (boundaries: [Int], definitions: [(offset: Int, line: String)], skipped: [(offset: Int, line: String)])? {
        var boundaries: [Int] = []
        var definitions: [(offset: Int, line: String)] = []
        var skipped: [(offset: Int, line: String)] = []
        var fence: (marker: UInt8, length: Int)?
        var htmlTerminator: [UInt8]?
        var tableDepth = 0
        var inGroup = false
        var groupIsPlain = false
        var groupIsHTML = false
        var previousGroupIsPlain = false
        var previousLineAllowsDefinition = true
        var seenDefinitions: Set<String> = []
        let count = bytes.count

        var lineStart = 0
        while lineStart < count {
            var lineEnd = lineStart
            while lineEnd < count, bytes[lineEnd] != 0x0A, bytes[lineEnd] != 0x0D { lineEnd += 1 }
            var next = lineEnd
            if next < count {
                next += bytes[next] == 0x0D && next + 1 < count && bytes[next + 1] == 0x0A ? 2 : 1
            }
            let line = NoteByteLine(bytes, from: lineStart, to: lineEnd)
            let start = lineStart
            lineStart = next

            // Inside a block that runs across blank lines: only its end matters — and
            // any line that would be a definition if this reading of the note were
            // wrong, so the parse can confirm it is code (see `renderPieces`).
            if fence != nil || htmlTerminator != nil, mayHoldDefinition(line) {
                skipped.append((start, String(decoding: line, as: UTF8.self)))
            }
            if let open = fence {
                if closesFence(line, open) { fence = nil }
                groupIsPlain = false
                previousLineAllowsDefinition = false
                continue
            }
            if let terminator = htmlTerminator {
                if contains(line, terminator, from: 0) { htmlTerminator = nil }
                groupIsPlain = false
                previousLineAllowsDefinition = false
                continue
            }

            if isBlank(line) {
                if inGroup {
                    previousGroupIsPlain = groupIsPlain
                    inGroup = false
                }
                previousLineAllowsDefinition = true
                continue
            }

            let plain = isPlain(line)
            if !inGroup {
                if start > 0, previousGroupIsPlain, plain, tableDepth == 0 {
                    boundaries.append(start)
                }
                inGroup = true
                groupIsPlain = true
                groupIsHTML = false
            }
            if !plain { groupIsPlain = false }
            // An HTML block runs from a line starting with a tag to the next blank line —
            // also when indented, as table markup the builder takes back from a code block.
            if !groupIsHTML, afterContainerMarks(line).first == UInt8(ascii: "<") {
                groupIsHTML = true
            }

            // ── Link reference definitions ────────────────────────────────────────
            // A label can run onto the next line: "[" with no "]" after it may begin one.
            if opensUnfinishedLabel(line) { return nil }
            var isDefinition = false
            if contains(line, Array("]:".utf8), from: 0) {
                let text = String(decoding: line, as: UTF8.self)
                switch definitionKind(text) {
                case .notDefinition:
                    break
                case .unsure:
                    return nil
                case .definition:
                    // Only where a paragraph could start, and not with a title on the
                    // next line, which the copy would leave behind.
                    guard previousLineAllowsDefinition,
                          !nextLineMayBeTitle(bytes, from: next) else { return nil }
                    // Only the first of identical lines need be copied. (Not merely the same
                    // label: what labels match is the parser's to decide.)
                    if seenDefinitions.insert(text).inserted { definitions.append((start, text)) }
                    isDefinition = true
                }
            }
            // A definition may follow another, or a line that is a block on its own: an
            // ATX heading or a thematic break. After anything else it might be text.
            previousLineAllowsDefinition = isDefinition || isHeadingOrBreak(line)

            // ── Blocks that run across blank lines ────────────────────────────────
            if let opened = fenceOpening(line) {
                fence = opened
                continue
            }
            if let terminator = htmlBlockTerminator(line) {
                htmlTerminator = terminator
                continue
            }

            // ── HTML tables ──────────────────────────────────────────────────────
            // Only in HTML blocks: "<table>" within a paragraph is inline HTML, which
            // the builder flags with a notice rather than collecting.
            // Over-counting only costs cuts; `renderPieces` catches what this misses. A
            // line with a comment in it closes nothing here: "</table>" may be inside it.
            if groupIsHTML {
                tableDepth += occurrences(of: Array("<table".utf8), in: line)
                if !contains(line, Array("<!--".utf8), from: 0) {
                    tableDepth = max(0, tableDepth - occurrences(of: Array("</table>".utf8), in: line))
                }
            }
        }
        return (boundaries, definitions, skipped)
    }

    // MARK: Lines

    /// `line` after any leading spaces, tabs, quote marks, and list markers — what could
    /// be containers' marks.
    nonisolated private static func afterContainerMarks(_ line: NoteByteLine) -> Slice<NoteByteLine> {
        var index = 0
        while index < line.count, isContainerMark(line[index]) { index += 1 }
        return line[index...]
    }

    nonisolated private static func isContainerMark(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x20, 0x09, UInt8(ascii: ">"), UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"),
             UInt8(ascii: "."), UInt8(ascii: ")"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            false
        }
    }

    /// Whether `line` could hold a link definition, or begin one: "[" where a definition
    /// could start, followed on the line by "]:" or by no "]" at all.
    nonisolated private static func mayHoldDefinition(_ line: NoteByteLine) -> Bool {
        afterContainerMarks(line).first == UInt8(ascii: "[")
            && (contains(line, Array("]:".utf8), from: 0) || opensUnfinishedLabel(line))
    }

    /// Whether `line` could begin a link definition whose label goes on past the line:
    /// "[" where a definition could start, with no unescaped "]" after it.
    nonisolated private static func opensUnfinishedLabel(_ line: NoteByteLine) -> Bool {
        let rest = afterContainerMarks(line)
        guard rest.first == UInt8(ascii: "[") else { return false }
        var index = rest.startIndex + 1
        while index < rest.endIndex {
            switch rest[index] {
            case UInt8(ascii: "\\"): index += 2; continue
            case UInt8(ascii: "]"): return false
            case UInt8(ascii: "["): return false   // not a label: one cannot hold "["
            default: index += 1
            }
        }
        return true
    }

    nonisolated private static func isBlank(_ line: NoteByteLine) -> Bool {
        line.allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    /// Starts at the margin with text that can only begin a top-level paragraph or a
    /// heading. See "What a cut must not separate".
    nonisolated private static func isPlain(_ line: NoteByteLine) -> Bool {
        guard let first = line.first else { return false }
        switch first {
        case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: ">"), UInt8(ascii: "<"),
             UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "_"),
             UInt8(ascii: "`"), UInt8(ascii: "~"), UInt8(ascii: "|"):
            return false
        case UInt8(ascii: "["):
            return !contains(line, Array("]:".utf8), from: 0)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            // "1." or "1)" begins an ordered list.
            var index = 0
            while index < line.count, index < 10, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(line[index]) {
                index += 1
            }
            return index == line.count || (line[index] != UInt8(ascii: ".") && line[index] != UInt8(ascii: ")"))
        default:
            return true
        }
    }

    /// "# Heading", or a thematic break ("---", "* * *").
    nonisolated private static func isHeadingOrBreak(_ line: NoteByteLine) -> Bool {
        guard let indent = shallowIndent(line), indent < line.count else { return false }
        let rest = line[indent...]
        if rest.first == UInt8(ascii: "#") {
            let hashes = rest.prefix(while: { $0 == UInt8(ascii: "#") }).count
            let after = rest.dropFirst(hashes).first
            return hashes <= 6 && (after == nil || after == 0x20 || after == 0x09)
        }
        guard let marker = rest.first,
              marker == UInt8(ascii: "-") || marker == UInt8(ascii: "*") || marker == UInt8(ascii: "_")
        else { return false }
        let marks = rest.filter { $0 == marker }.count
        return marks >= 3 && rest.allSatisfy { $0 == marker || $0 == 0x20 || $0 == 0x09 }
    }

    /// The indentation of `line`, if it is at most three spaces — the most a block's
    /// opening may have and still be the block's.
    nonisolated private static func shallowIndent(_ line: NoteByteLine) -> Int? {
        var index = 0
        while index < line.count, line[index] == UInt8(ascii: " ") { index += 1 }
        return index <= 3 ? index : nil
    }

    /// The marker and length of a code fence `line` opens, if it opens one.
    nonisolated private static func fenceOpening(_ line: NoteByteLine) -> (marker: UInt8, length: Int)? {
        guard let indent = shallowIndent(line), indent < line.count else { return nil }
        let marker = line[indent]
        guard marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
        var end = indent
        while end < line.count, line[end] == marker { end += 1 }
        let length = end - indent
        guard length >= 3 else { return nil }
        // A backtick fence's info string cannot hold a backtick: that is inline code.
        if marker == UInt8(ascii: "`"), line[end...].contains(marker) { return nil }
        return (marker, length)
    }

    nonisolated private static func closesFence(_ line: NoteByteLine,
                                                _ open: (marker: UInt8, length: Int)) -> Bool {
        guard let indent = shallowIndent(line) else { return false }
        var end = indent
        while end < line.count, line[end] == open.marker { end += 1 }
        return end - indent >= open.length && line[end...].allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    /// What ends the HTML block `line` opens, for the kinds that do not end at a blank
    /// line — nil when it opens none, or one that ends on this same line.
    nonisolated private static func htmlBlockTerminator(_ line: NoteByteLine) -> [UInt8]? {
        guard let indent = shallowIndent(line), indent < line.count,
              line[indent] == UInt8(ascii: "<") else { return nil }
        let rest = String(decoding: line[indent...], as: UTF8.self).lowercased()
        var terminator: String?
        var opener = 1
        for tag in ["script", "pre", "style", "textarea"] where rest.hasPrefix("<" + tag) {
            let after = rest.dropFirst(tag.count + 1).first
            if after == nil || after == " " || after == "\t" || after == ">" {
                terminator = "</" + tag + ">"
                opener = tag.count + 1
                break
            }
        }
        if terminator == nil {
            if rest.hasPrefix("<!--") { terminator = "-->"; opener = 4 }
            else if rest.hasPrefix("<?") { terminator = "?>"; opener = 2 }
            else if rest.hasPrefix("<![cdata[") { terminator = "]]>"; opener = 9 }
            else if rest.hasPrefix("<!"), rest.dropFirst(2).first?.isLetter == true { terminator = ">"; opener = 2 }
        }
        guard let terminator else { return nil }
        // Ends on the line it starts on.
        if rest.dropFirst(opener).contains(terminator) { return nil }
        return Array(terminator.utf8)
    }

    /// Whether `line` holds `needle` at or after `from`, ignoring ASCII case.
    nonisolated private static func contains(_ line: NoteByteLine, _ needle: [UInt8], from: Int) -> Bool {
        occurrences(of: needle, in: line, from: from, stopAtFirst: true) > 0
    }

    nonisolated private static func occurrences(of needle: [UInt8], in line: NoteByteLine,
                                                from: Int = 0, stopAtFirst: Bool = false) -> Int {
        guard needle.count <= line.count - from, let first = needle.first else { return 0 }
        func lower(_ byte: UInt8) -> UInt8 {
            byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
        }
        var found = 0
        var index = from
        while index <= line.count - needle.count {
            if lower(line[index]) == first {
                var matched = 1
                while matched < needle.count, lower(line[index + matched]) == needle[matched] { matched += 1 }
                if matched == needle.count {
                    found += 1
                    if stopAtFirst { return found }
                    index += needle.count
                    continue
                }
            }
            index += 1
        }
        return found
    }

    /// Whether the line starting at `offset` could hold the title of a definition on the
    /// line before it.
    nonisolated private static func nextLineMayBeTitle(_ bytes: [UInt8], from offset: Int) -> Bool {
        var index = offset
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 { index += 1 }
        guard index < bytes.count else { return false }
        return bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'")
            || bytes[index] == UInt8(ascii: "(")
    }

    // MARK: Link Reference Definitions

    enum DefinitionKind: Equatable {
        /// Certainly a whole definition on one line.
        case definition
        /// Certainly not a definition: text that merely holds "]:".
        case notDefinition
        /// Possibly a definition the splitter cannot reproduce in every piece.
        case unsure
    }

    /// What a line holding "]:" is, as far as splitting is concerned. Follows CommonMark's
    /// rules for a definition on one line, and is `.unsure` wherever they could reach
    /// past the line or the splitter's knowledge of where the line stands.
    nonisolated static func definitionKind(_ line: String) -> DefinitionKind {
        // A definition starts a line, after any containers' marks.
        let marks = line.prefix(while: { " \t>-*+.)0123456789".contains($0) })
        let afterMarks = line[marks.endIndex...]
        guard afterMarks.first == "[" else { return .notDefinition }
        // Inside a list item or quote, or indented as code: not one the copy can stand for.
        guard marks.count <= 3, marks.allSatisfy({ $0 == " " }) else { return .unsure }

        // The label: up to the first unescaped "]", holding no unescaped "[".
        var index = afterMarks.index(after: afterMarks.startIndex)
        var labelLength = 0
        var labelHasText = false
        while true {
            guard index < afterMarks.endIndex else { return .unsure }   // runs onto the next line
            let character = afterMarks[index]
            if character == "]" { break }
            if character == "[" { return .notDefinition }
            if character == "\\" {
                index = afterMarks.index(after: index)
                guard index < afterMarks.endIndex else { return .unsure }
            }
            if !character.isWhitespace { labelHasText = true }
            labelLength += 1
            index = afterMarks.index(after: index)
        }
        index = afterMarks.index(after: index)
        guard index < afterMarks.endIndex, afterMarks[index] == ":" else { return .notDefinition }
        guard labelHasText, labelLength <= 999 else { return .unsure }
        let rest = afterMarks[afterMarks.index(after: index)...].drop(while: { $0 == " " || $0 == "\t" })
        // The destination is on the next line.
        guard !rest.isEmpty else { return .unsure }

        // The destination: "<…>", or a run without spaces or control characters whose
        // parentheses balance.
        var afterDestination: Substring
        if rest.first == "<" {
            var position = rest.index(after: rest.startIndex)
            while true {
                guard position < rest.endIndex, rest[position] != "<" else { return .unsure }
                if rest[position] == ">" { break }
                if rest[position] == "\\" {
                    position = rest.index(after: position)
                    guard position < rest.endIndex else { return .unsure }
                }
                position = rest.index(after: position)
            }
            afterDestination = rest[rest.index(after: position)...]
        } else {
            var position = rest.startIndex
            var depth = 0
            while position < rest.endIndex, rest[position] != " ", rest[position] != "\t" {
                let character = rest[position]
                if character.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                    return .unsure
                }
                if character == "\\" {
                    position = rest.index(after: position)
                    guard position < rest.endIndex else { break }
                } else if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth -= 1
                    guard depth >= 0 else { return .unsure }
                }
                position = rest.index(after: position)
            }
            guard depth == 0 else { return .unsure }
            afterDestination = rest[position...]
        }
        let separated = afterDestination.first == " " || afterDestination.first == "\t"
        afterDestination = afterDestination.drop(while: { $0 == " " || $0 == "\t" })
        if afterDestination.isEmpty { return .definition }
        guard separated else { return .unsure }

        // A title, which must end the line — or, spread over lines, cannot be copied.
        if let first = afterDestination.first, first == "\"" || first == "'" || first == "(" {
            if afterDestination.wholeMatch(of: /(?:"[^"\\]*"|'[^'\\]*'|\([^()\\]*\))[ \t]*/) != nil {
                return .definition
            }
            return .unsure
        }
        // Anything else after the destination makes the line ordinary text.
        return .notDefinition
    }
}

// MARK: - NoteMarkdownFillBlock

/// A text block whose background is filled with rounded corners.
///
/// `NSTextBlock` fills its background as a plain rectangle and has no radius to set, so
/// the fill is drawn here instead. Used for code blocks; a block with borders would need
/// those rounded too, and none of the bordered blocks (quotes, rules, table cells) is
/// filled.
final class NoteMarkdownFillBlock: NSTextBlock {

    var cornerRadius: CGFloat = 0

    /// Above zero, the block is a NOTICE: a warning glyph of this point size is drawn at
    /// the fill's leading edge, centered on the fill's full height however many lines the
    /// text beside it runs to. The text is kept clear of it by the block's own leading
    /// padding — see `Builder.noticeBlock`.
    var noticeGlyphPointSize: CGFloat = 0

    /// The gap between the fill's leading edge and a notice's glyph.
    static let noticeGlyphInset: CGFloat = 7

    /// The warning glyph for a notice, at `pointSize`.
    ///
    /// Made once per size and shared: it is asked for every time a notice is styled or
    /// drawn, from styling threads and the main thread alike. Never changed once made,
    /// and its colors are dynamic, resolved wherever it is drawn.
    static func noticeGlyph(pointSize: CGFloat) -> NSImage? {
        noticeGlyphs.glyph(pointSize: pointSize) {
            let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
                // The mark, then the triangle around it.
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, .systemOrange]))
            return NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                           accessibilityDescription: "Warning")?
                .withSymbolConfiguration(configuration)
        }
    }

    private static let noticeGlyphs = GlyphCache()

    /// Glyphs by point size, behind a lock. `NSImage` is not `Sendable`; these are made
    /// once and only ever read after.
    private final class GlyphCache: @unchecked Sendable {
        private let lock = NSLock()
        private var glyphs: [CGFloat: NSImage?] = [:]

        func glyph(pointSize: CGFloat, make: () -> NSImage?) -> NSImage? {
            lock.withLock {
                if let known = glyphs[pointSize] { return known }
                let glyph = make()
                glyphs[pointSize] = .some(glyph)
                return glyph
            }
        }
    }

    override init() { super.init() }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        cornerRadius = CGFloat(coder.decodeDouble(forKey: Self.cornerRadiusKey))
        noticeGlyphPointSize = CGFloat(coder.decodeDouble(forKey: Self.noticeGlyphKey))
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(Double(cornerRadius), forKey: Self.cornerRadiusKey)
        coder.encode(Double(noticeGlyphPointSize), forKey: Self.noticeGlyphKey)
    }

    private static let cornerRadiusKey = "nvNotesCornerRadius"
    private static let noticeGlyphKey = "nvNotesNoticeGlyphPointSize"

    /// A copy has to keep the radius and the glyph, or a paragraph style that copied its
    /// blocks would draw square corners and no glyph.
    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        (copy as? NoteMarkdownFillBlock)?.cornerRadius = cornerRadius
        (copy as? NoteMarkdownFillBlock)?.noticeGlyphPointSize = noticeGlyphPointSize
        return copy
    }

    override func drawBackground(withFrame frameRect: NSRect,
                                 in controlView: NSView,
                                 characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        guard cornerRadius > 0 || noticeGlyphPointSize > 0, let color = backgroundColor else {
            super.drawBackground(withFrame: frameRect, in: controlView,
                                 characterRange: charRange, layoutManager: layoutManager)
            return
        }
        // `frameRect` is the block's outer box, margins included (measured: filling it
        // whole painted the gap beneath a code block and ignored a left margin). The fill
        // belongs inside the margins. Which end `minY` is depends on the drawing context,
        // and a text view's is flipped.
        var box = frameRect
        let left = width(for: .margin, edge: .minX), right = width(for: .margin, edge: .maxX)
        let top = width(for: .margin, edge: .minY), bottom = width(for: .margin, edge: .maxY)
        box.origin.x += left
        box.size.width -= left + right
        box.origin.y += (NSGraphicsContext.current?.isFlipped ?? true) ? top : bottom
        box.size.height -= top + bottom
        guard box.width > 0, box.height > 0 else { return }

        color.setFill()
        NSBezierPath(roundedRect: box, xRadius: cornerRadius, yRadius: cornerRadius).fill()

        if noticeGlyphPointSize > 0, let glyph = Self.noticeGlyph(pointSize: noticeGlyphPointSize) {
            let size = glyph.size
            glyph.draw(in: NSRect(x: box.minX + Self.noticeGlyphInset,
                                  y: (box.midY - size.height / 2).rounded(),
                                  width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: nil)
        }
    }
}

// MARK: - CFText

/// Attributed strings for the builder, made by Core Foundation.
///
/// They are the same `NSAttributedString` and `NSMutableAttributedString` to every caller
/// (the classes are toll-free bridged), with one difference that matters here: those
/// Foundation makes keep their attribute dictionaries in one table shared by the whole
/// process, behind a single lock, which every attribute change takes. Measured, that
/// lock let styling on fourteen threads run no faster than on one; Core Foundation's
/// strings keep no such table, and on one thread are faster besides.
private enum CFText {
    static func mutable() -> NSMutableAttributedString {
        CFAttributedStringCreateMutable(nil, 0)! as NSMutableAttributedString
    }

    static func mutable(string: String) -> NSMutableAttributedString {
        let text = mutable()
        text.replaceCharacters(in: NSRange(location: 0, length: 0), with: string)
        return text
    }

    static func mutable(attributedString: NSAttributedString) -> NSMutableAttributedString {
        CFAttributedStringCreateMutableCopy(nil, 0, attributedString as CFAttributedString)! as NSMutableAttributedString
    }

    static func immutable(string: String,
                          attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary)! as NSAttributedString
    }
}

// MARK: - Builder

/// The state of one styling pass. A struct with mutating methods rather than one long
/// function, so the table and list bookkeeping each have a name.
private struct Builder {

    // MARK: Metrics

    private let options: NoteMarkdownRenderer.Options
    private var fontSize: CGFloat { options.fontSize }
    private var fillCornerRadius: CGFloat { options.fillCornerRadius }
    private let bodyFont: NSFont
    private let codeFont: NSFont

    /// The fills, one instance each for the whole document: `NoteMarkdownLayoutManager`
    /// recognizes a fill it should round by its being the very color on the text.
    private let codeFill = NSColor.quaternaryLabelColor
    private let markFill = NSColor.systemYellow.withAlphaComponent(0.45)
    private let noticeFill = NSColor.systemOrange.withAlphaComponent(0.28)

    /// Largest image file that is read. Past this the image is declined with a notice
    /// rather than decoded into the static view.
    private static let maximumImageByteSize = 25 * 1024 * 1024

    /// How far each list level is indented, and the gap between a marker and its text.
    private var listIndent: CGFloat { fontSize * 1.9 }
    private var markerGap: CGFloat { fontSize * 0.45 }

    /// Space after an ordinary paragraph, and the tighter one between list items.
    private var paragraphGap: CGFloat { fontSize * 0.7 }
    private var listItemGap: CGFloat { fontSize * 0.25 }

    private static let headingScales: [CGFloat] = [1.7, 1.4, 1.2, 1.08, 1.0, 0.92]

    // MARK: State

    private let output = CFText.mutable()

    /// The text is a later piece of the note (see `NoteMarkdownRenderer.renderNote`): the
    /// note's start, where a heading needs no space above it, is in an earlier piece.
    private let continuesDocument: Bool
    private var isAtStartOfNote: Bool { output.length == 0 && !continuesDocument }

    /// Whether the text ended with no HTML table open and not just after a list: the
    /// builder state that would reach into text that followed. See `renderPieces`.
    private(set) var endedWithNothingOpen = true

    /// The leaf block being accumulated: its intent chain and its inline content so far.
    private var pendingIntent: PresentationIntent?
    private var pendingText = CFText.mutable()
    private var hasPending = false

    /// One `NSTextBlock` per block quote or code block, by the parser's identity, so every
    /// paragraph inside the same quote shares the same box.
    private var blocksByIdentity: [Int: NSTextBlock] = [:]

    /// List items whose marker has been written. An item with two paragraphs gets one.
    private var markedListItems: Set<Int> = []

    /// The outermost list the previous leaf sat in, to space the block after a list.
    private var previousOutermostList: Int?

    /// The table being laid out, and where in it the next cell is expected.
    private var table: (identity: Int, textTable: NSTextTable, columns: [PresentationIntent.TableColumn])?
    private var tableRowIdentity: Int?
    private var tableRowIndex = -1
    private var tableRowIsHeader = false
    private var nextTableColumn = 0

    /// The leaf in progress is a block of raw HTML, to be tokenized when it is complete.
    private var pendingIsHTMLBlock = false

    /// Inline HTML tags currently open in the leaf being accumulated ("<b>" seen, "</b>"
    /// not yet). Reset at every leaf boundary: a tag cannot span blocks.
    private var htmlInline = HTMLInlineState()

    /// Identities for the boxes and lists that HTML creates, which the parser did not
    /// number. Negative, so they can never collide with the parser's.
    private var nextSyntheticIdentity = -1

    /// Block quotes that are callouts ("> [!NOTE]"), by the parser's identity.
    private var callouts: [Int: Callout] = [:]

    /// HTML tables being collected, outermost first — see "HTML Tables". Kept here, not
    /// in an HTML block's own state, because one table can span several blocks.
    private var htmlTables: [HTMLTable] = []

    /// Stops the walk early when the render is no longer wanted; see `append`.
    private let cancellation: NoteMarkdownRenderer.Cancellation?

    /// What this pass has already built once and can hand out again. See `PassCache`.
    private let cache = PassCache()

    init(options: NoteMarkdownRenderer.Options, continuesDocument: Bool = false,
         cancellation: NoteMarkdownRenderer.Cancellation? = nil) {
        self.options = options
        self.continuesDocument = continuesDocument
        self.cancellation = cancellation
        self.bodyFont = .systemFont(ofSize: options.fontSize)
        self.codeFont = .monospacedSystemFont(ofSize: (options.fontSize * 0.94).rounded(), weight: .regular)
    }

    /// How many runs are styled between checks for cancellation.
    private static let runsPerCancellationCheck = 2048

    // MARK: Walking the Runs

    /// Styles `parsed`. A cancelled pass stops partway, leaving output that is incomplete
    /// and is not to be used.
    mutating func append(_ parsed: AttributedString) {
        var runsUntilCheck = Self.runsPerCancellationCheck
        for run in parsed.runs {
            if let cancellation {
                runsUntilCheck -= 1
                if runsUntilCheck == 0 {
                    if cancellation.isCancelled { break }
                    runsUntilCheck = Self.runsPerCancellationCheck
                }
            }
            // A run with no block intent is block-level HTML or unparsed text: its own
            // leaf, never merged into a neighbor.
            if !hasPending || run.presentationIntent != pendingIntent || run.presentationIntent == nil {
                flushLeaf()
                pendingIntent = run.presentationIntent
                pendingIsHTMLBlock = run.inlinePresentationIntent?.contains(.blockHTML) == true
                hasPending = true
            }
            let text = String(parsed[run.range].characters)
            if pendingIsHTMLBlock {
                // Kept raw: the block is tokenized as a whole in `flushLeaf`.
                pendingText.append(CFText.immutable(string: text))
            } else {
                pendingText.append(inline(text, run: run))
            }
        }
        flushLeaf()
        endedWithNothingOpen = htmlTables.isEmpty && previousOutermostList == nil
        // A table never closed ends with the note, as it does in a browser.
        while !htmlTables.isEmpty { closeHTMLTable() }
        closeTableIfOpen()
    }

    func finish() -> NSAttributedString { output }

    // MARK: Inline Content

    /// How a stretch of text is drawn, whichever syntax asked for it.
    private struct InlineStyle {
        var bold = false, italic = false, code = false
        var strikethrough = false, underline = false
        var isSubscript = false, isSuperscript = false, marked = false
        var link: URL?

        /// Everything but the link, which `uncachedAttributes` does not read.
        var cacheKey: UInt16 {
            var key: UInt16 = 0
            if bold { key |= 1 << 0 }
            if italic { key |= 1 << 1 }
            if code { key |= 1 << 2 }
            if strikethrough { key |= 1 << 3 }
            if underline { key |= 1 << 4 }
            if isSubscript { key |= 1 << 5 }
            if isSuperscript { key |= 1 << 6 }
            if marked { key |= 1 << 7 }
            return key
        }
    }

    /// The inline HTML tags that are open. Counters rather than flags, so "<b><b>x</b>y</b>"
    /// leaves "y" bold.
    private struct HTMLInlineState {
        var bold = 0, italic = 0, code = 0, strikethrough = 0, underline = 0
        var sub = 0, sup = 0, mark = 0
        var links: [URL?] = []

        /// Tags that are accepted and change nothing: they carry meaning, not appearance.
        static let inert: Set<String> = ["small", "big", "abbr", "time", "wbr", "nobr", "q", "label", "data"]

        /// - Returns: False when `name` is not an inline tag this renders.
        mutating func open(_ name: String, _ attributes: [String: String]) -> Bool {
            switch name {
            case "b", "strong": bold += 1
            case "i", "em", "cite", "var", "dfn": italic += 1
            case "code", "kbd", "samp", "tt": code += 1
            case "s", "strike", "del": strikethrough += 1
            case "u", "ins": underline += 1
            case "sub": sub += 1
            case "sup": sup += 1
            case "mark": mark += 1
            case "a": links.append(attributes["href"].flatMap { URL(string: $0) })
            default: return false
            }
            return true
        }

        mutating func close(_ name: String) {
            switch name {
            case "b", "strong": bold = max(0, bold - 1)
            case "i", "em", "cite", "var", "dfn": italic = max(0, italic - 1)
            case "code", "kbd", "samp", "tt": code = max(0, code - 1)
            case "s", "strike", "del": strikethrough = max(0, strikethrough - 1)
            case "u", "ins": underline = max(0, underline - 1)
            case "sub": sub = max(0, sub - 1)
            case "sup": sup = max(0, sup - 1)
            case "mark": mark = max(0, mark - 1)
            case "a": _ = links.popLast()
            default: break
            }
        }

        func applied(to style: InlineStyle) -> InlineStyle {
            var style = style
            if bold > 0 { style.bold = true }
            if italic > 0 { style.italic = true }
            if code > 0 { style.code = true }
            if strikethrough > 0 { style.strikethrough = true }
            if underline > 0 { style.underline = true }
            if sub > 0 { style.isSubscript = true }
            if sup > 0 { style.isSuperscript = true }
            if mark > 0 { style.marked = true }
            if style.link == nil, let link = links.last(where: { $0 != nil }) { style.link = link }
            return style
        }
    }

    /// The attributes for `style`. Built once per distinct style in a pass — a font is
    /// costly to look up (about 9 µs, measured) and a note has thousands of styled runs
    /// but only a handful of styles — with the link, which differs run to run, added to
    /// the cached rest.
    private func attributes(_ style: InlineStyle) -> [NSAttributedString.Key: Any] {
        let key = style.cacheKey
        var attributes: [NSAttributedString.Key: Any]
        if let cached = cache.attributes[key] {
            attributes = cached
        } else {
            attributes = uncachedAttributes(style)
            cache.attributes[key] = attributes
        }
        if let link = style.link { attributes[.link] = link }
        return attributes
    }

    private func uncachedAttributes(_ style: InlineStyle) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor]
        var traits: NSFontDescriptor.SymbolicTraits = []
        if style.italic { traits.insert(.italic) }
        if style.bold { traits.insert(.bold) }

        var font = style.code ? codeFont : bodyFont
        if style.isSubscript || style.isSuperscript {
            font = NSFont(descriptor: font.fontDescriptor, size: (font.pointSize * 0.75).rounded()) ?? font
            attributes[.baselineOffset] = style.isSuperscript ? fontSize * 0.35 : -fontSize * 0.15
        }
        attributes[.font] = Self.font(font, adding: traits)

        if style.code {
            attributes[.backgroundColor] = codeFill
        } else if style.marked {
            attributes[.backgroundColor] = markFill
        }
        if style.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }

    /// One run's characters with its inline styling. Fonts are final here except for
    /// size and weight, which the leaf's block may still change (a heading) — see
    /// `emitLeaf`.
    private mutating func inline(_ text: String, run: AttributedString.Runs.Run) -> NSAttributedString {
        let intent = run.inlinePresentationIntent ?? []
        if intent.contains(.inlineHTML) { return inlineHTML(text) }

        if let imageURL = run.imageURL {
            // An image with no alternate text arrives as the object-replacement character.
            return image(source: imageURL.relativeString,
                         alt: text == "\u{FFFC}" ? "" : text,
                         width: nil,
                         link: run.link ?? htmlInline.links.last(where: { $0 != nil }) ?? nil)
        }

        var style = InlineStyle()
        style.italic = intent.contains(.emphasized)
        style.bold = intent.contains(.stronglyEmphasized)
        style.code = intent.contains(.code)
        style.strikethrough = intent.contains(.strikethrough)
        style.link = run.link
        // A hard line break stays inside its paragraph: a real newline would start a new
        // one, and with it a new list marker's worth of indentation or a new table cell.
        return CFText.immutable(string: intent.contains(.lineBreak) ? "\u{2028}" : text,
                                  attributes: attributes(htmlInline.applied(to: style)))
    }

    /// One run of inline HTML — a tag or several. Tags in the subset change what follows
    /// and produce nothing themselves; "<br>" and "<img>" produce their content; anything
    /// else produces a notice where it stood.
    private mutating func inlineHTML(_ html: String) -> NSAttributedString {
        let result = CFText.mutable()
        for token in NoteHTMLTokenizer.tokenize(html) {
            switch token {
            case .comment:
                break
            case .text(let text):
                result.append(CFText.immutable(
                    string: text, attributes: attributes(htmlInline.applied(to: InlineStyle()))))
            case .close(let name):
                htmlInline.close(name)
            case .open(let name, let tagAttributes):
                if name == "br" {
                    result.append(CFText.immutable(
                        string: "\u{2028}", attributes: attributes(htmlInline.applied(to: InlineStyle()))))
                } else if name == "img" {
                    result.append(image(tag: tagAttributes))
                } else if htmlInline.open(name, tagAttributes) || HTMLInlineState.inert.contains(name) {
                    // In the subset: nothing to show for the tag itself.
                } else if name == "span", tagAttributes.isEmpty {
                    // A bare span changes nothing, so there is nothing left out to report.
                } else {
                    result.append(notice("HTML <\(name)> is not rendered"))
                }
            }
        }
        return result
    }

    private static func font(_ font: NSFont, adding traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        guard !traits.isEmpty else { return font }
        let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(traits))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    // MARK: Notices

    /// Tells one notice from the next where two stand side by side with the same message.
    private static let noticeIdentityKey = NSAttributedString.Key("nvNotes.markdown.noticeIdentity")

    private var noticeFont: NSFont { .systemFont(ofSize: (fontSize * 0.85).rounded()) }

    /// The words of a notice, standing where something could not be shown as written.
    ///
    /// Only the words, marked: how a notice is DRAWN depends on where its leaf ends up,
    /// which is not known here. `emitLeaf` gives it a tinted box of its own
    /// (`hoistNotices`), or — where a box cannot go — tints it in the line
    /// (`tintNoticesInline`).
    ///
    /// - Parameter detail: Shown as the notice's tooltip — typically the source that was
    ///   left out.
    private func notice(_ message: String, detail: String? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: noticeFont,
            .foregroundColor: NSColor.labelColor,
            NoteMarkdownRenderer.noticeKey: message,
            Self.noticeIdentityKey: UUID()
        ]
        if let detail, !detail.isEmpty { attributes[.toolTip] = detail }
        return CFText.immutable(string: message, attributes: attributes)
    }

    /// The notices in `content`, in order.
    private func noticeRanges(in content: NSAttributedString) -> [NSRange] {
        var ranges: [NSRange] = []
        unsafe content.enumerateAttribute(Self.noticeIdentityKey,
                                          in: NSRange(location: 0, length: content.length)) { value, range, _ in
            if value != nil { ranges.append(range) }
        }
        return ranges
    }

    /// A box for one notice: tinted, rounded, and carrying the warning glyph.
    ///
    /// The fill reaches past the text by the block's padding — a little above and below,
    /// and on the leading side by a column wide enough for the glyph, which the block
    /// draws itself. Every line of the notice therefore starts clear of the glyph, and
    /// the glyph is centered on however many lines there are.
    private func noticeBlock(leftMargin: CGFloat, bottomMargin: CGFloat) -> NSTextBlock {
        let block = NoteMarkdownFillBlock()
        block.cornerRadius = fillCornerRadius
        block.noticeGlyphPointSize = noticeFont.pointSize
        block.backgroundColor = noticeFill
        block.setValue(100, type: .percentageValueType, for: .width)
        let glyphWidth = NoteMarkdownFillBlock.noticeGlyph(pointSize: noticeFont.pointSize)?.size.width
            ?? noticeFont.pointSize * 1.2
        let inset = NoteMarkdownFillBlock.noticeGlyphInset
        block.setWidth(inset + ceil(glyphWidth) + inset - 1, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(inset + 1, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(4, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
        block.setWidth(leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
        block.setWidth(bottomMargin, type: .absoluteValueType, for: .margin, edge: .maxY)
        return block
    }

    /// Moves each notice in a styled leaf into a box of its own, on its own lines.
    ///
    /// A notice can arrive in the middle of a sentence — an image that could not be
    /// loaded, an inline tag that is not rendered. It is taken out of the line: the text
    /// before it ends its paragraph there, the notice follows in its box, and the text
    /// after it carries on beneath, indented as the rest of the leaf is. `style` is the
    /// leaf's paragraph style, already applied to `content`.
    private func hoistNotices(in content: NSMutableAttributedString, style: NSParagraphStyle) {
        let ranges = noticeRanges(in: content)
        guard !ranges.isEmpty else { return }

        // Text that follows a notice is a later paragraph of the same leaf: under the
        // leaf's text, not out at a list marker's position.
        let continuation = style.mutableCopy() as! NSMutableParagraphStyle
        continuation.firstLineHeadIndent = style.headIndent

        let blank = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{2028}"))
        func isBlank(_ index: Int) -> Bool {
            guard let scalar = Unicode.Scalar((content.string as NSString).character(at: index)) else { return false }
            return blank.contains(scalar)
        }

        // Last to first, so the ranges still to be visited are not moved by the edits.
        for range in ranges.reversed() {
            let boxed = NSMutableParagraphStyle()
            boxed.textBlocks = style.textBlocks
                + [noticeBlock(leftMargin: style.headIndent, bottomMargin: style.paragraphSpacing)]
            content.addAttribute(.paragraphStyle, value: boxed, range: range)
            let attributes = unsafe content.attributes(at: range.location, effectiveRange: nil)

            // ── After the notice ──
            var end = NSMaxRange(range)
            while end < content.length, isBlank(end) {
                content.deleteCharacters(in: NSRange(location: end, length: 1))
            }
            if end < content.length, (content.string as NSString).character(at: end) != 0x0A {
                content.insert(CFText.immutable(string: "\n", attributes: attributes), at: end)
                end += 1
                let paragraph = (content.string as NSString).paragraphRange(for: NSRange(location: end, length: 0))
                // Only what is still the leaf's own text; a later notice already has its box.
                if unsafe content.attribute(Self.noticeIdentityKey, at: end, effectiveRange: nil) == nil {
                    content.addAttribute(.paragraphStyle, value: continuation, range: paragraph)
                }
            }

            // ── Before the notice ──
            var start = range.location
            while start > 0, isBlank(start - 1) {
                content.deleteCharacters(in: NSRange(location: start - 1, length: 1))
                start -= 1
            }
            if start > 0, (content.string as NSString).character(at: start - 1) != 0x0A {
                let before = unsafe content.attributes(at: start - 1, effectiveRange: nil)
                content.insert(CFText.immutable(string: "\n", attributes: before), at: start)
            }
        }
    }

    /// Tints each notice where it stands in the line, behind the warning glyph. For the
    /// two places a box of its own cannot go: a table cell (AppKit throws drawing a plain
    /// block inside one) and a code block (whose lines are its own).
    private func tintNoticesInline(in content: NSMutableAttributedString) {
        for range in noticeRanges(in: content).reversed() {
            content.addAttribute(.backgroundColor, value: noticeFill, range: range)
            let attributes = unsafe content.attributes(at: range.location, effectiveRange: nil)
            // Non-breaking spaces inside the fill, so the tint has a margin around the words.
            let space = CFText.immutable(string: "\u{00A0}", attributes: attributes)
            content.insert(space, at: NSMaxRange(range))

            let lead = CFText.mutable(attributedString: space)
            if let glyph = NoteMarkdownFillBlock.noticeGlyph(pointSize: noticeFont.pointSize) {
                let attachment = NSTextAttachment()
                attachment.image = glyph
                // Centered on the capital letters beside it.
                attachment.bounds = NSRect(x: 0, y: ((noticeFont.capHeight - glyph.size.height) / 2).rounded(),
                                           width: glyph.size.width, height: glyph.size.height)
                let glyphText = NSMutableAttributedString(attachment: attachment)
                glyphText.addAttributes(attributes, range: NSRange(location: 0, length: glyphText.length))
                lead.append(glyphText)
                lead.append(space)
            }
            content.insert(lead, at: range.location)
        }
    }

    // MARK: Images

    /// Whether an absolute `url` lies inside `folder`, comparing both as written and
    /// standardized — the two can differ only by prefixes such as "/private".
    ///
    /// A path with a ".." in it is judged ONLY standardized: as written,
    /// "/notes/../secret.png" begins with "/notes/" and would pass a prefix test while
    /// naming a file outside the folder.
    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        func prefix(_ url: URL) -> String {
            let path = url.path(percentEncoded: false)
            return path.hasSuffix("/") ? path : path + "/"
        }
        let standardized = url.standardizedFileURL.path(percentEncoded: false)
            .hasPrefix(prefix(folder.standardizedFileURL))
        guard !url.pathComponents.contains("..") else { return standardized }
        return standardized || url.path(percentEncoded: false).hasPrefix(prefix(folder))
    }

    private func image(tag attributes: [String: String]) -> NSAttributedString {
        let width = attributes["width"].flatMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: "px ")))}
        return image(source: attributes["src"] ?? "",
                     alt: attributes["alt"] ?? "",
                     width: width.map { CGFloat($0) },
                     link: htmlInline.links.last(where: { $0 != nil }) ?? nil)
    }

    /// The image at `source`, or a notice saying why it is not shown.
    ///
    /// Only a file inside the notes folder is ever read. That is the one place the
    /// sandbox lets this app read, and loading an image from the web would make opening a
    /// note a network request to wherever the note says.
    private func image(source: String, alt: String, width: CGFloat?, link: URL?) -> NSAttributedString {
        func unavailable(_ reason: String) -> NSAttributedString {
            notice("Image not shown: \(reason)" + (alt.isEmpty ? "" : " (“\(alt)”)"), detail: source)
        }

        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return unavailable("it names no file") }

        guard let folder = options.notesFolder else {
            return unavailable("the note's folder is not known")
        }
        let outside = "it is outside the notes folder, the only place nvNotes can read"

        let file: URL
        // A one-letter "scheme" is a drive letter, not a scheme.
        if let scheme = URL(string: source)?.scheme?.lowercased(), scheme.count > 1 {
            switch scheme {
            case "http", "https":
                return unavailable("nvNotes does not load images from the web")
            case "data":
                return unavailable("embedded image data is not supported")
            case "file":
                guard let url = URL(string: source), Self.isInside(url, folder) else {
                    return unavailable(outside)
                }
                // Standardized, so it is read as the file `isInside` judged — a ".." through
                // a folder that does not exist is otherwise "not found".
                file = url.standardizedFileURL
            default:
                return unavailable("“\(scheme):” images are not supported")
            }
        } else {
            // A Markdown path is a URL path: "my%20pic.png" names "my pic.png".
            let path = source.removingPercentEncoding ?? source
            if path.hasPrefix("/") {
                let url = URL(fileURLWithPath: path)
                guard Self.isInside(url, folder) else { return unavailable(outside) }
                file = url.standardizedFileURL
            } else {
                // Resolved by hand rather than by standardizing the joined path: whether
                // "a/../../b" leaves the folder is a question about the path as written,
                // and standardization answers differently for files that do not exist.
                var components: [Substring] = []
                for component in path.split(separator: "/") where component != "." {
                    if component == ".." {
                        guard !components.isEmpty else { return unavailable(outside) }
                        components.removeLast()
                    } else {
                        components.append(component)
                    }
                }
                guard !components.isEmpty else { return unavailable("it names no file") }
                file = folder.appendingPathComponent(components.joined(separator: "/"), isDirectory: false)
            }
        }

        guard let byteSize = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return unavailable("the file was not found")
        }
        guard byteSize <= Self.maximumImageByteSize else {
            return unavailable("the file is too large")
        }
        guard let picture = cache.picture(at: file) else {
            return unavailable("the file is not an image nvNotes can read")
        }

        var size = picture.naturalSize
        if let width, width > 0 {
            size = NSSize(width: width, height: size.height * width / size.width)
        }
        if size.width > options.maxImageWidth {
            size = NSSize(width: options.maxImageWidth,
                          height: size.height * options.maxImageWidth / size.width)
        }
        guard let drawn = cache.image(of: picture, at: file, drawnAt: size) else {
            return unavailable("the file is not an image nvNotes can read")
        }

        let attachment = NSTextAttachment()
        attachment.image = drawn
        attachment.bounds = NSRect(origin: .zero, size: NSSize(width: size.width.rounded(),
                                                               height: size.height.rounded()))
        let result = NSMutableAttributedString(attachment: attachment)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            NoteMarkdownRenderer.imageKey: file.lastPathComponent
        ]
        if !alt.isEmpty { attributes[.toolTip] = alt }
        if let link { attributes[.link] = link }
        result.addAttributes(attributes, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: Leaf Blocks

    private typealias ListItem = (identity: Int, ordinal: Int, ordered: Bool)

    /// What a leaf's intent chain says about it, read once.
    private struct Shape {
        var headingLevel: Int?
        var isThematicBreak = false
        var codeBlockIdentity: Int?
        /// The code block's fence named a language ("```html").
        var codeBlockHasLanguage = false
        /// Enclosing block quotes, outermost first.
        var quoteIdentities: [Int] = []
        /// Enclosing list items OUTSIDE the leaf's outermost box, outermost first. When
        /// the leaf is in no box at all, these are all of its list items.
        var outerListItems: [ListItem] = []
        /// Enclosing list items INSIDE the leaf's outermost box, outermost first.
        var innerListItems: [ListItem] = []
        /// Whether the leaf is, or sits inside, a quote, code block, or rule.
        var isBoxed = false
        var outermostList: Int?
        var tableIdentity: Int?
        var tableColumns: [PresentationIntent.TableColumn] = []
        var tableRowIdentity: Int?
        var isTableHeader = false
        var tableColumn: Int?
        /// Set by HTML's `align` attribute and `<center>`; Markdown itself has no such thing.
        var alignment: NSTextAlignment?

        var isCodeBlock: Bool { codeBlockIdentity != nil }

        /// The list items whose indentation is applied to the leaf's PARAGRAPHS.
        var paragraphListItems: [ListItem] { isBoxed ? innerListItems : outerListItems }

        /// The innermost enclosing list item — the one a marker would belong to.
        var innermostListItem: ListItem? { innerListItems.last ?? outerListItems.last }

        /// How many list levels the leaf's outermost box is nested under.
        var boxListDepth: Int { isBoxed ? outerListItems.count : 0 }
    }

    private func shape(of intent: PresentationIntent?) -> Shape {
        var shape = Shape()
        guard let intent else { return shape }

        // Outermost first, so a list is seen before its items and a box before what it
        // holds. (`components` itself is innermost first.)
        var enclosingListIsOrdered = false
        for component in intent.components.reversed() {
            switch component.kind {
            case .header(let level):
                shape.headingLevel = level
            case .codeBlock(let language):
                shape.codeBlockIdentity = component.identity
                shape.codeBlockHasLanguage = !(language ?? "").isEmpty
                shape.isBoxed = true
            case .thematicBreak:
                shape.isThematicBreak = true
                shape.isBoxed = true
            case .blockQuote:
                shape.quoteIdentities.append(component.identity)
                shape.isBoxed = true
            case .orderedList:
                enclosingListIsOrdered = true
                if shape.outermostList == nil { shape.outermostList = component.identity }
            case .unorderedList:
                enclosingListIsOrdered = false
                if shape.outermostList == nil { shape.outermostList = component.identity }
            case .listItem(let ordinal):
                let item: ListItem = (component.identity, ordinal, enclosingListIsOrdered)
                if shape.isBoxed {
                    shape.innerListItems.append(item)
                } else {
                    shape.outerListItems.append(item)
                }
            case .table(let columns):
                shape.tableIdentity = component.identity
                shape.tableColumns = columns
            case .tableHeaderRow:
                shape.tableRowIdentity = component.identity
                shape.isTableHeader = true
            case .tableRow:
                shape.tableRowIdentity = component.identity
            case .tableCell(let column):
                shape.tableColumn = column
            case .paragraph:
                break
            @unknown default:
                break
            }
        }
        return shape
    }

    /// Writes the accumulated leaf out as finished paragraphs.
    private mutating func flushLeaf() {
        guard hasPending else { return }
        let content = pendingText
        let shape = shape(of: pendingIntent)
        let isHTMLBlock = pendingIsHTMLBlock
        pendingText = CFText.mutable()
        pendingIntent = nil
        pendingIsHTMLBlock = false
        hasPending = false
        // A tag left open does not reach into the next block.
        defer { htmlInline = HTMLInlineState() }

        if isHTMLBlock {
            renderHTMLBlock(content.string)
            return
        }
        // Text with no block structure that is not HTML is what the parser could not
        // parse at all. Shown as written, in body type.
        if content.length > 0, unsafe content.attribute(.font, at: 0, effectiveRange: nil) == nil {
            content.addAttributes(attributes(InlineStyle()), range: NSRange(location: 0, length: content.length))
        }
        if !htmlTables.isEmpty {
            // Indented table markup after a blank line is read by the parser as a code
            // block; it is the table's next tags. Not a fenced block that names its
            // language: that is code someone chose to show.
            if shape.isCodeBlock, !shape.codeBlockHasLanguage, Self.isHTMLTableMarkup(content.string) {
                renderHTMLBlock(content.string)
                return
            }
            // Markdown between a table's rows means its closing tag was forgotten: a
            // browser would show the rest of the note ABOVE the table. Ended here instead.
            while let last = htmlTables.last, last.cell == nil { closeHTMLTable() }
            // Markdown set off by blank lines inside a cell belongs to the cell.
            if !htmlTables.isEmpty {
                addMarkdownLeafToHTMLCell(content, shape: shape)
                return
            }
        }
        emitLeaf(content, shape: shape)
    }

    /// Writes one leaf — from Markdown or from an HTML block — as finished paragraphs.
    private mutating func emitLeaf(_ content: NSMutableAttributedString, shape: Shape) {

        // ── Syntax the parser leaves as text ─────────────────────────────────────
        if !shape.isCodeBlock {
            applyWikiLinks(in: content)
            applyHighlights(in: content)
        }
        // A quote's first paragraph may make it a callout. Decided before the quote's box
        // is made, which takes the callout's color.
        if let quote = shape.quoteIdentities.last, blocksByIdentity[quote] == nil,
           shape.innerListItems.isEmpty, shape.headingLevel == nil, !shape.isCodeBlock,
           shape.tableIdentity == nil, let callout = takeCalloutMarker(from: content) {
            callouts[quote] = callout
        }

        // The left margin that puts a box under the text of the list item it is in.
        let boxMargin = CGFloat(shape.boxListDepth) * listIndent

        // Tables keep their own books; anything else ends a table in progress.
        //
        // A table inside a block quote is laid out as a table and NOT also boxed by the
        // quote: AppKit assumes every block enclosing a table cell is itself a table
        // block, and throws while drawing when one is not (measured — an unrecognized
        // `-[NSTextBlock table]`). The table is shown un-quoted rather than not at all.
        if let tableIdentity = shape.tableIdentity, let column = shape.tableColumn {
            tintNoticesInline(in: content)
            appendTableCell(content, shape: shape, tableIdentity: tableIdentity, column: column)
            previousOutermostList = nil
            return
        }
        closeTableIfOpen()

        // A code block arrives with its lines' own newlines and one trailing; the trailing
        // one is the paragraph terminator added below.
        if shape.isCodeBlock {
            while content.string.hasSuffix("\n") {
                content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
            }
        }

        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = paragraphGap
        if let alignment = shape.alignment { style.alignment = alignment }
        // The editor's tab grid, scaled to this rendering's size, so a tab-aligned column
        // lines up here as it does in the editor at every text size. An unbounded interval
        // rather than the default's twelve fixed stops, which wrapped the line at the
        // thirteenth tab. See `Preferences.bodyParagraphStyle(forFontSize:)`.
        style.tabStops = []
        style.defaultTabInterval = Preferences.bodyTabInterval * fontSize / Preferences.bodyFontSize

        // ── Enclosing boxes, outermost first ──────────────────────────────────────
        var textBlocks: [NSTextBlock] = shape.quoteIdentities.enumerated().map { index, identity in
            quoteBlock(for: identity, leftMargin: index == 0 ? boxMargin : 0)
        }
        if let identity = shape.codeBlockIdentity {
            textBlocks.append(codeBlock(for: identity, leftMargin: textBlocks.isEmpty ? boxMargin : 0))
            style.paragraphSpacing = 0
            style.lineBreakMode = .byCharWrapping
        }
        if shape.isThematicBreak {
            textBlocks.append(Self.ruleBlock(leftMargin: textBlocks.isEmpty ? boxMargin : 0))
            style.paragraphSpacing = 0
            // The rule is the block's border; the paragraph inside it only has to exist.
            content.setAttributedString(CFText.immutable(
                string: "\u{00A0}", attributes: [.font: NSFont.systemFont(ofSize: 1)]))
        }
        style.textBlocks = textBlocks

        // ── Lists ────────────────────────────────────────────────────────────────
        var markerLength = 0
        let indentItems = shape.paragraphListItems
        if let item = shape.innermostListItem {
            let isUnmarked = !markedListItems.contains(item.identity)
            if indentItems.isEmpty {
                // A box directly under a list item, with nothing before it in that item
                // ("- ```" or "- > quote"). The box cannot hold the marker — it would be
                // drawn inside the box — so the marker gets a line of its own above it.
                if isUnmarked {
                    markedListItems.insert(item.identity)
                    appendMarkerLine(for: item, depth: shape.outerListItems.count)
                }
            } else {
                let textStart = CGFloat(indentItems.count) * listIndent
                style.headIndent = textStart
                style.paragraphSpacing = shape.isCodeBlock ? 0 : listItemGap
                style.tabStops = markerTabStops(textStart: textStart)
                if isUnmarked {
                    markedListItems.insert(item.identity)
                    style.firstLineHeadIndent = 0
                    let marker = marker(for: item, consumingTaskPrefixOf: content)
                    content.insert(marker, at: 0)
                    markerLength = marker.length
                } else {
                    // A later paragraph of the same item lines up under the item's text.
                    style.firstLineHeadIndent = textStart
                }
            }
        }
        if shape.outermostList == nil, previousOutermostList != nil {
            // The first block after a list, which ended on the tight item spacing.
            style.paragraphSpacingBefore = paragraphGap - listItemGap
        }

        // ── Block-wide character styling ─────────────────────────────────────────
        let whole = NSRange(location: 0, length: content.length)
        if let level = shape.headingLevel {
            let scale = Self.headingScales[min(max(level, 1), Self.headingScales.count) - 1]
            let size = (fontSize * scale).rounded()
            let body = NSRange(location: markerLength, length: content.length - markerLength)
            unsafe content.enumerateAttribute(.font, in: body) { value, range, _ in
                guard let font = value as? NSFont else { return }
                let resized = NSFont(descriptor: font.fontDescriptor, size: size) ?? font
                content.addAttribute(.font, value: Self.font(resized, adding: .bold), range: range)
            }
            style.paragraphSpacingBefore = isAtStartOfNote ? 0 : fontSize * 0.5
            style.paragraphSpacing = fontSize * 0.45
            // What a link elsewhere in the note finds this heading by: its own words, not
            // those of a notice standing in it, which is moved out of it below.
            var title = ""
            var titleRanges: [NSRange] = []
            unsafe content.enumerateAttribute(Self.noticeIdentityKey, in: body) { value, range, _ in
                guard value == nil else { return }
                title += (content.string as NSString).substring(with: range)
                titleRanges.append(range)
            }
            let anchor = NoteMarkdownRenderer.anchor(forHeading: title)
            for range in titleRanges {
                content.addAttribute(NoteMarkdownRenderer.anchorKey, value: anchor, range: range)
            }
            content.addAttribute(NoteMarkdownRenderer.headingKey, value: UUID(), range: body)
        }
        if shape.isCodeBlock {
            content.addAttribute(.font, value: codeFont, range: whole)
        }
        if let quote = shape.quoteIdentities.last, callouts[quote] == nil {
            // Quoted text is set back a step in contrast as well as in position. Links keep
            // their own color — the view's link attributes are applied over this.
            unsafe content.enumerateAttribute(.foregroundColor, in: whole) { value, range, _ in
                guard (value as? NSColor) == NSColor.labelColor else { return }
                content.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range)
            }
        }

        content.addAttribute(.paragraphStyle, value: style,
                             range: NSRange(location: 0, length: content.length))

        // A leaf can hold several paragraphs (a code block keeps its own newlines). Only the
        // first carries the marker, so only the first starts at the margin; the rest
        // start under the item's text.
        if markerLength > 0 {
            let firstBreak = (content.string as NSString).range(of: "\n")
            if firstBreak.location != NSNotFound {
                let continuation = style.mutableCopy() as! NSMutableParagraphStyle
                continuation.firstLineHeadIndent = style.headIndent
                let rest = NSRange(location: NSMaxRange(firstBreak),
                                   length: content.length - NSMaxRange(firstBreak))
                content.addAttribute(.paragraphStyle, value: continuation, range: rest)
            }
        }

        if shape.isCodeBlock {
            tintNoticesInline(in: content)
        } else {
            hoistNotices(in: content, style: style)
        }

        // The terminator takes the last character's attributes, so a heading's or a code
        // block's final line is as tall as its others.
        let terminatorAttributes = content.length > 0
            ? unsafe content.attributes(at: content.length - 1, effectiveRange: nil)
            : [.font: bodyFont, .paragraphStyle: style]
        content.append(CFText.immutable(string: "\n", attributes: terminatorAttributes))
        output.append(content)
        previousOutermostList = shape.outermostList
    }

    // MARK: Extensions to the Parser's Syntax

    /// Whether the character at `index` is inline code or a notice, inside which no
    /// syntax is interpreted.
    private func isLiteral(_ content: NSAttributedString, at index: Int) -> Bool {
        let attributes = unsafe content.attributes(at: index, effectiveRange: nil)
        return (attributes[.backgroundColor] as? NSColor) === codeFill
            || attributes[Self.noticeIdentityKey] != nil
    }

    /// Whether the character at `index` is in a link whose address contains `text` — an
    /// address shown as itself, where "==" is part of the address, not markup.
    private func isInLinkContaining(_ text: String, _ content: NSAttributedString, at index: Int) -> Bool {
        let link = unsafe content.attribute(.link, at: index, effectiveRange: nil)
        let address = (link as? URL)?.absoluteString ?? (link as? String)
        return address?.contains(text) == true
    }

    private static func isBlank(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "\u{2028}"
    }

    /// "==text==" is highlighted, as `<mark>` is. A delimiter is exactly two "=", the
    /// opening one followed and the closing one preceded by something other than space,
    /// so "a == b" and "====" stay as written.
    private func applyHighlights(in content: NSMutableAttributedString) {
        let text = content.string as NSString
        guard text.range(of: "==").location != NSNotFound else { return }
        let length = text.length

        var delimiters: [Int] = []
        var index = 0
        while index < length {
            guard text.character(at: index) == 0x3D else { index += 1; continue }
            var end = index
            while end < length, text.character(at: end) == 0x3D { end += 1 }
            if end - index == 2, !isLiteral(content, at: index), !isInLinkContaining("==", content, at: index) {
                delimiters.append(index)
            }
            index = end
        }

        var pairs: [(open: Int, close: Int)] = []
        var open: Int?
        for delimiter in delimiters {
            if let start = open, delimiter > start + 2, !Self.isBlank(text.character(at: delimiter - 1)) {
                pairs.append((start, delimiter))
                open = nil
            } else if delimiter + 2 < length, !Self.isBlank(text.character(at: delimiter + 2)) {
                open = delimiter
            }
        }

        // Last to first, so earlier positions are not moved by the deletions.
        for pair in pairs.reversed() {
            let inner = NSRange(location: pair.open + 2, length: pair.close - pair.open - 2)
            unsafe content.enumerateAttributes(in: inner) { attributes, range, _ in
                // Inline code inside keeps its own fill, and a notice its own look.
                guard attributes[.backgroundColor] == nil, attributes[Self.noticeIdentityKey] == nil else { return }
                content.addAttribute(.backgroundColor, value: markFill, range: range)
            }
            content.deleteCharacters(in: NSRange(location: pair.close, length: 2))
            content.deleteCharacters(in: NSRange(location: pair.open, length: 2))
        }
    }

    private static let wikiLinkPattern = try! NSRegularExpression(
        pattern: #"\[\[([^\[\]|\n]+)(?:\|([^\[\]\n]+))?\]\]"#)

    /// "[[Note]]", "[[Note|shown text]]", and "[[#Heading]]" become links: to the note
    /// titled "Note" (see `NoteMarkdownRenderer.wikiLink(to:)`), or to a heading in this
    /// note. Not inside inline code or an existing link.
    private func applyWikiLinks(in content: NSMutableAttributedString) {
        guard content.string.contains("[[") else { return }
        let text = content.string as NSString
        let matches = Self.wikiLinkPattern.matches(
            in: content.string, range: NSRange(location: 0, length: text.length))
        for match in matches.reversed() {
            let start = match.range.location
            // "![[x]]" embeds a file elsewhere, which is not supported: left as written.
            guard !isLiteral(content, at: start),
                  unsafe content.attribute(.link, at: start, effectiveRange: nil) == nil,
                  start == 0 || text.character(at: start - 1) != 0x21 else { continue }

            let target = text.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let alias = match.range(at: 2).location == NSNotFound
                ? nil : text.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { continue }

            let link: URL?
            if target.hasPrefix("#") {
                link = URL(string: "#" + NoteMarkdownRenderer.anchor(forHeading: String(target.dropFirst())))
            } else {
                link = NoteMarkdownRenderer.wikiLink(to: target)
            }
            guard let link else { continue }

            var attributes = unsafe content.attributes(at: start, effectiveRange: nil)
            attributes[.link] = link
            let shown = (alias?.isEmpty == false ? alias : nil)
                ?? (target.hasPrefix("#") ? String(target.dropFirst()) : target)
            content.replaceCharacters(in: match.range, with: CFText.immutable(string: shown, attributes: attributes))
        }
    }

    /// The five kinds of GitHub callout.
    enum Callout: String, CaseIterable {
        case note, tip, important, warning, caution

        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

        var color: NSColor {
            switch self {
            case .note: .systemBlue
            case .tip: .systemGreen
            case .important: .systemPurple
            case .warning: .systemOrange
            case .caution: .systemRed
            }
        }

        var symbolName: String {
            switch self {
            case .note: "info.circle"
            case .tip: "lightbulb"
            case .important: "exclamationmark.bubble"
            case .warning: "exclamationmark.triangle"
            case .caution: "exclamationmark.octagon"
            }
        }
    }

    /// If `content` — a quote's first paragraph — begins "[!NOTE]" (or another kind),
    /// replaces that marker with the callout's title on a line of its own.
    ///
    /// The parser turns the line break after the marker into a space, so "> [!NOTE]"
    /// followed by "> text" and "> [!NOTE] text" arrive alike; both get the title above
    /// the text, as GitHub shows the first.
    private func takeCalloutMarker(from content: NSMutableAttributedString) -> Callout? {
        let text = content.string
        guard text.hasPrefix("[!"), let close = text.firstIndex(of: "]") else { return nil }
        let name = text[text.index(text.startIndex, offsetBy: 2)..<close].lowercased()
        guard let callout = Callout(rawValue: name) else { return nil }
        let afterMarker = text.index(after: close)
        guard afterMarker == text.endIndex || text[afterMarker].isWhitespace else { return nil }

        var markerLength = text.utf16.distance(from: text.startIndex, to: afterMarker)
        let utf16 = content.string as NSString
        while markerLength < utf16.length, Self.isBlank(utf16.character(at: markerLength)) { markerLength += 1 }
        let hasBody = markerLength < utf16.length

        var attributes = unsafe content.attributes(at: 0, effectiveRange: nil)
        attributes[.font] = Self.font(bodyFont, adding: .bold)
        attributes[.foregroundColor] = callout.color
        attributes[.backgroundColor] = nil
        let title = CFText.mutable()
        let configuration = NSImage.SymbolConfiguration(pointSize: fontSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [callout.color]))
        if let symbol = NSImage(systemSymbolName: callout.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = NSRect(x: 0, y: ((bodyFont.capHeight - symbol.size.height) / 2).rounded(),
                                       width: symbol.size.width, height: symbol.size.height)
            title.append(NSAttributedString(attachment: attachment))
            title.addAttributes(attributes, range: NSRange(location: 0, length: title.length))
            title.append(CFText.immutable(string: " ", attributes: attributes))
        }
        title.append(CFText.immutable(string: callout.title + (hasBody ? "\u{2028}" : ""), attributes: attributes))
        content.replaceCharacters(in: NSRange(location: 0, length: markerLength), with: title)
        return callout
    }

    // MARK: HTML Blocks

    /// Where an HTML block's walk has got to: what is open, and the paragraph being built.
    private struct HTMLBlockState {
        var buffer = CFText.mutable()
        /// Open `<blockquote>`s, as synthetic identities, outermost first.
        var quotes: [Int] = []
        /// Open `<ul>` / `<ol>`s, with the number the next `<li>` takes.
        var lists: [(identity: Int, ordered: Bool, next: Int)] = []
        /// Open `<li>`s, at most one per open list, and whether each opened inside a quote.
        var items: [(item: ListItem, insideQuote: Bool)] = []
        var heading: Int?
        /// The open `<pre>`, as a synthetic identity.
        var pre: Int?
        /// One entry per open container; nil where the container sets no alignment.
        var alignments: [NSTextAlignment?] = []
        /// Depth inside `<script>` / `<style>`, whose contents are never shown.
        var hidden = 0
    }

    /// Containers that only start a new paragraph (and may align it).
    private static let htmlParagraphTags: Set<String> = [
        "p", "div", "center", "section", "article", "header", "footer", "main", "figure",
        "figcaption", "details", "address", "aside", "nav", "dl", "dt", "dd", "tr", "caption"
    ]

    /// Structure with nothing of its own to show.
    private static let htmlSilentTags: Set<String> = [
        "html", "head", "body", "title", "meta", "link", "thead", "tbody", "tfoot", "colgroup", "col"
    ]

    /// Renders a block of raw HTML: the subset in the file header, with a notice for each
    /// tag outside it. The block's own text is always shown.
    private mutating func renderHTMLBlock(_ html: String) {
        var state = HTMLBlockState()

        for token in NoteHTMLTokenizer.tokenize(html) {
            switch token {
            case .comment:
                break

            case .text(let text):
                guard state.hidden == 0 else { break }
                if state.pre != nil {
                    var style = InlineStyle()
                    style.code = true
                    var codeAttributes = attributes(htmlInline.applied(to: style))
                    // The box is the background; the inline fill would double it.
                    codeAttributes[.backgroundColor] = nil
                    state.buffer.append(CFText.immutable(string: text, attributes: codeAttributes))
                } else {
                    appendCollapsed(text, to: &state)
                }

            case .open(let name, let tagAttributes):
                openHTMLBlockTag(name, tagAttributes, &state)

            case .close(let name):
                closeHTMLBlockTag(name, &state)
            }
        }
        flushHTMLParagraph(&state)
    }

    /// Appends text the way HTML shows it: every run of whitespace as one space, and none
    /// at the start of a paragraph.
    private func appendCollapsed(_ text: String, to state: inout HTMLBlockState) {
        var collapsed = String()
        var pendingSpace = false
        let last = state.buffer.string.unicodeScalars.last
        var atStart = last == nil || last == " " || last == "\u{2028}"
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r" {
                pendingSpace = true
                continue
            }
            if pendingSpace, !atStart { collapsed.append(" ") }
            pendingSpace = false
            atStart = false
            collapsed.unicodeScalars.append(scalar)
        }
        if pendingSpace, !atStart { collapsed.append(" ") }
        guard !collapsed.isEmpty else { return }
        state.buffer.append(CFText.immutable(
            string: collapsed, attributes: attributes(htmlInline.applied(to: InlineStyle()))))
    }

    private mutating func openHTMLBlockTag(_ name: String,
                                           _ tagAttributes: [String: String],
                                           _ state: inout HTMLBlockState) {
        guard state.hidden == 0 || name == "script" || name == "style" else { return }

        func alignment() -> NSTextAlignment? {
            name == "center" ? .center : Self.htmlAlignment(tagAttributes)
        }

        // ── Tables ──
        let inTable = !htmlTables.isEmpty
        let inCell = htmlTables.last?.cell != nil
        switch name {
        case "table":
            flushHTMLParagraph(&state)
            openHTMLTable()
            return
        case "tr" where inTable:
            flushHTMLParagraph(&state)
            openHTMLTableRow(alignment: Self.htmlAlignment(tagAttributes))
            return
        case "td" where inTable, "th" where inTable:
            flushHTMLParagraph(&state)
            openHTMLTableCell(header: name == "th", attributes: tagAttributes)
            return
        case "caption" where inTable && !inCell:
            // Shown above the table, as a browser does, centered.
            flushHTMLParagraph(&state)
            state.alignments.append(.center)
            return
        case "hr" where inCell:
            // A rule is a box, and a box cannot go in a cell.
            flushHTMLParagraph(&state)
            return
        default:
            break
        }

        switch name {
        case "br":
            state.buffer.append(CFText.immutable(
                string: "\u{2028}", attributes: attributes(htmlInline.applied(to: InlineStyle()))))
        case "img":
            state.buffer.append(image(tag: tagAttributes))
        case "hr":
            flushHTMLParagraph(&state)
            var shape = htmlShape(state)
            shape.isThematicBreak = true
            shape.isBoxed = true
            emitLeaf(CFText.mutable(string: " "), shape: shape)
        case "h1", "h2", "h3", "h4", "h5", "h6":
            flushHTMLParagraph(&state)
            state.heading = Int(name.dropFirst())
            state.alignments.append(alignment())
        case "blockquote":
            flushHTMLParagraph(&state)
            state.quotes.append(syntheticIdentity())
        case "pre":
            flushHTMLParagraph(&state)
            state.pre = syntheticIdentity()
        case "ul", "ol":
            flushHTMLParagraph(&state)
            let start = tagAttributes["start"].flatMap { Int($0) } ?? 1
            state.lists.append((syntheticIdentity(), name == "ol", start))
        case "li":
            flushHTMLParagraph(&state)
            // An item with no list around it is treated as a bulleted one.
            if state.lists.isEmpty { state.lists.append((syntheticIdentity(), false, 1)) }
            while state.items.count >= state.lists.count { state.items.removeLast() }
            let list = state.lists[state.lists.count - 1]
            state.lists[state.lists.count - 1].next += 1
            state.items.append(((syntheticIdentity(), list.next, list.ordered), !state.quotes.isEmpty))
            if inCell {
                // No marker column in a cell: the marker is written into the text.
                state.buffer.append(CFText.immutable(
                    string: list.ordered ? "\(list.next). " : "• ", attributes: attributes(InlineStyle())))
            }
        case "summary":
            flushHTMLParagraph(&state)
            htmlInline.bold += 1
            state.alignments.append(nil)
        case "script", "style":
            if state.hidden == 0 {
                state.buffer.append(notice("HTML <\(name)> is not run or applied"))
            }
            state.hidden += 1
        case "td", "th":
            if state.buffer.length > 0 {
                state.buffer.append(CFText.immutable(
                    string: "\u{2003}", attributes: attributes(InlineStyle())))
            }
        default:
            if Self.htmlParagraphTags.contains(name) {
                flushHTMLParagraph(&state)
                state.alignments.append(alignment())
            } else if htmlInline.open(name, tagAttributes) || HTMLInlineState.inert.contains(name)
                        || Self.htmlSilentTags.contains(name) || (name == "span" && tagAttributes.isEmpty) {
                // In the subset, or nothing to show.
            } else {
                state.buffer.append(notice("HTML <\(name)> is not rendered"))
            }
        }
    }

    private mutating func closeHTMLBlockTag(_ name: String, _ state: inout HTMLBlockState) {
        if name == "script" || name == "style" {
            state.hidden = max(0, state.hidden - 1)
            return
        }
        guard state.hidden == 0 else { return }

        if !htmlTables.isEmpty {
            switch name {
            case "td", "th":
                flushHTMLParagraph(&state)
                closeHTMLTableCell()
                return
            case "tr":
                flushHTMLParagraph(&state)
                closeHTMLTableRow()
                return
            case "table":
                flushHTMLParagraph(&state)
                closeHTMLTable()
                return
            default:
                break
            }
        }

        switch name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            flushHTMLParagraph(&state)
            state.heading = nil
            _ = state.alignments.popLast()
        case "blockquote":
            flushHTMLParagraph(&state)
            _ = state.quotes.popLast()
        case "pre":
            flushHTMLParagraph(&state)
            state.pre = nil
        case "ul", "ol":
            flushHTMLParagraph(&state)
            while !state.items.isEmpty, state.items.count >= state.lists.count { state.items.removeLast() }
            _ = state.lists.popLast()
        case "li":
            flushHTMLParagraph(&state)
            if !state.items.isEmpty, state.items.count >= state.lists.count { state.items.removeLast() }
        case "summary":
            flushHTMLParagraph(&state)
            htmlInline.bold = max(0, htmlInline.bold - 1)
            _ = state.alignments.popLast()
        default:
            if Self.htmlParagraphTags.contains(name) {
                flushHTMLParagraph(&state)
                _ = state.alignments.popLast()
            } else {
                htmlInline.close(name)
            }
        }
    }

    private mutating func syntheticIdentity() -> Int {
        nextSyntheticIdentity -= 1
        return nextSyntheticIdentity
    }

    /// The shape of a paragraph at the walk's current position.
    private func htmlShape(_ state: HTMLBlockState) -> Shape {
        var shape = Shape()
        shape.headingLevel = state.heading
        shape.codeBlockIdentity = state.pre
        shape.quoteIdentities = state.quotes
        shape.isBoxed = !state.quotes.isEmpty || state.pre != nil
        for entry in state.items {
            if entry.insideQuote {
                shape.innerListItems.append(entry.item)
            } else {
                shape.outerListItems.append(entry.item)
            }
        }
        shape.outermostList = state.lists.first?.identity
        shape.alignment = state.alignments.last(where: { $0 != nil }) ?? nil
        return shape
    }

    /// Ends the paragraph being built, if it holds anything.
    private mutating func flushHTMLParagraph(_ state: inout HTMLBlockState) {
        let content = state.buffer
        state.buffer = CFText.mutable()

        // Leading and trailing blank space is markup layout, not content — including the
        // newline that conventionally follows "<pre>".
        let blank: Set<Unicode.Scalar> = state.pre != nil ? ["\n", "\r"] : [" ", "\n", "\r", "\t", "\u{2028}"]
        while let last = content.string.unicodeScalars.last, blank.contains(last) {
            content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
        }
        while let first = content.string.unicodeScalars.first, blank.contains(first) {
            content.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        guard content.length > 0 else { return }
        if htmlTables.last?.cell != nil {
            if state.heading != nil { Self.embolden(content) }
            addHTMLCellParagraph(content, isCode: state.pre != nil)
            return
        }
        emitLeaf(content, shape: htmlShape(state))
    }

    /// The alignment an HTML element asks for, by its `align` attribute or a
    /// `text-align` in its `style`.
    private static func htmlAlignment(_ attributes: [String: String]) -> NSTextAlignment? {
        var value = attributes["align"]?.lowercased()
        if value == nil, let style = attributes["style"]?.lowercased(),
           let range = style.range(of: #"text-align\s*:\s*[a-z]+"#, options: .regularExpression) {
            value = style[range].split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
        }
        switch value {
        case "center": return .center
        case "right": return .right
        case "left": return .left
        case "justify": return .justified
        default: return nil
        }
    }

    private static func embolden(_ content: NSMutableAttributedString) {
        unsafe content.enumerateAttribute(.font, in: NSRange(location: 0, length: content.length)) { value, range, _ in
            guard let font = value as? NSFont else { return }
            content.addAttribute(.font, value: Self.font(font, adding: .bold), range: range)
        }
    }

    // MARK: HTML Tables
    //
    // A table is collected whole — its rows, and each cell's paragraphs — and laid out
    // when it closes, because a cell's place in the grid depends on the row and column
    // spans before it, and `NSTextTable` must be told its column count up front.
    //
    // A table can arrive in pieces. In Markdown a blank line ends a block of HTML, so
    //
    //     <table><tr><td>
    //
    //     **Markdown** in a cell
    //
    //     </td></tr></table>
    //
    // is an HTML block, a Markdown paragraph, and another HTML block — the usual way to
    // put Markdown in a cell. So the tables in progress live on the builder, a Markdown
    // leaf that arrives while a cell is open is written into that cell, and indented
    // table markup that the parser took for a code block is read as the HTML it is.
    //
    // As in a browser: text inside a table but outside any cell is shown above the table;
    // a `<table>` outside a cell ends the table before it; a table never closed ends
    // with the note. A table inside a cell is not laid out as a grid (AppKit's tables do
    // not nest reliably); its rows are shown as text, with a notice.

    private struct HTMLTableCell {
        var paragraphs: [NSMutableAttributedString] = []
        var isHeader = false
        var columnSpan = 1
        /// Zero: to the end of the table, as HTML defines it.
        var rowSpan = 1
        var alignment: NSTextAlignment?
    }

    private struct HTMLTable {
        var rows: [[HTMLTableCell]] = []
        var cell: HTMLTableCell?
        var rowIsOpen = false
        var rowAlignment: NSTextAlignment?
    }

    /// The most columns or rows a single cell may span. HTML allows 1000 columns; a grid
    /// that wide is unreadable here and slow to lay out, and no real note asks for it.
    private static let maximumHTMLSpan = 100

    /// Whether `text` begins with a table tag, such as "<td>" or "</tr>".
    private static func isHTMLTableMarkup(_ text: String) -> Bool {
        let trimmed = text.drop(while: { $0.isWhitespace })
        return trimmed.range(of: #"^</?(table|thead|tbody|tfoot|tr|td|th|caption|colgroup|col)(\s|/|>|$)"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }

    private mutating func openHTMLTable() {
        // A table where a cell's content cannot go ends the one before it.
        if let outer = htmlTables.last, outer.cell == nil { closeHTMLTable() }
        htmlTables.append(HTMLTable())
    }

    private mutating func openHTMLTableRow(alignment: NSTextAlignment?) {
        closeHTMLTableRow()
        let last = htmlTables.count - 1
        htmlTables[last].rows.append([])
        htmlTables[last].rowIsOpen = true
        htmlTables[last].rowAlignment = alignment
    }

    private mutating func openHTMLTableCell(header: Bool, attributes: [String: String]) {
        closeHTMLTableCell()
        let last = htmlTables.count - 1
        if !htmlTables[last].rowIsOpen { openHTMLTableRow(alignment: nil) }
        func span(_ key: String, default value: Int) -> Int {
            // Leading digits, as a browser reads them: "2px" is 2.
            guard let digits = attributes[key]?.trimmingCharacters(in: .whitespaces).prefix(while: { $0.isASCII && $0.isNumber }),
                  let number = Int(digits.prefix(6))
            else { return value }
            return min(max(number, 0), Self.maximumHTMLSpan)
        }
        var cell = HTMLTableCell()
        cell.isHeader = header
        cell.columnSpan = max(span("colspan", default: 1), 1)
        cell.rowSpan = span("rowspan", default: 1)
        cell.alignment = Self.htmlAlignment(attributes) ?? htmlTables[last].rowAlignment
        htmlTables[last].cell = cell
        // Inline tags do not reach from one cell into the next.
        htmlInline = HTMLInlineState()
    }

    private mutating func closeHTMLTableCell() {
        guard let last = htmlTables.indices.last, let cell = htmlTables[last].cell else { return }
        htmlTables[last].cell = nil
        if !htmlTables[last].rowIsOpen {
            htmlTables[last].rows.append([])
            htmlTables[last].rowIsOpen = true
        }
        htmlTables[last].rows[htmlTables[last].rows.count - 1].append(cell)
        htmlInline = HTMLInlineState()
    }

    private mutating func closeHTMLTableRow() {
        closeHTMLTableCell()
        guard let last = htmlTables.indices.last else { return }
        htmlTables[last].rowIsOpen = false
        htmlTables[last].rowAlignment = nil
    }

    /// Ends the innermost table: into its enclosing cell as text if it is nested, or out
    /// to the document as a grid.
    private mutating func closeHTMLTable() {
        closeHTMLTableRow()
        guard let table = htmlTables.popLast() else { return }
        if htmlTables.last?.cell != nil {
            addHTMLCellParagraph(CFText.mutable(
                attributedString: notice("A table inside a table cell is shown as plain rows")), isCode: false)
            for row in table.rows where !row.isEmpty {
                let line = CFText.mutable()
                for (index, cell) in row.enumerated() {
                    if index > 0 { line.append(CFText.immutable(string: "\u{2003}", attributes: attributes(InlineStyle()))) }
                    for (number, paragraph) in cell.paragraphs.enumerated() {
                        if number > 0 { line.append(CFText.immutable(string: " ", attributes: attributes(InlineStyle()))) }
                        line.append(paragraph)
                    }
                }
                addHTMLCellParagraph(line, isCode: false)
            }
        } else {
            emitHTMLTable(table)
        }
    }

    /// Adds a finished paragraph to the open cell of the innermost table.
    private mutating func addHTMLCellParagraph(_ content: NSMutableAttributedString, isCode: Bool) {
        guard let last = htmlTables.indices.last, htmlTables[last].cell != nil else { return }
        if isCode {
            // One paragraph, so its lines are not spaced apart as a cell's paragraphs are.
            let text = content.string as NSString
            var index = text.length - 1
            while index >= 0 {
                if text.character(at: index) == 0x0A {
                    content.replaceCharacters(in: NSRange(location: index, length: 1), with: "\u{2028}")
                }
                index -= 1
            }
        } else {
            applyWikiLinks(in: content)
            applyHighlights(in: content)
        }
        htmlTables[last].cell!.paragraphs.append(content)
    }

    /// A Markdown leaf that falls inside an HTML table cell: its text, in the cell. The
    /// cell has no room for boxes or a marker column, so a list item's marker is written
    /// into its text, a heading is bold, a code block is in code type, and a rule is left
    /// out.
    private mutating func addMarkdownLeafToHTMLCell(_ content: NSMutableAttributedString, shape: Shape) {
        guard !shape.isThematicBreak else { return }
        if shape.isCodeBlock {
            while content.string.hasSuffix("\n") {
                content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
            }
            content.addAttribute(.font, value: codeFont, range: NSRange(location: 0, length: content.length))
        }
        if shape.headingLevel != nil { Self.embolden(content) }
        if let item = shape.innermostListItem, !markedListItems.contains(item.identity) {
            markedListItems.insert(item.identity)
            var marker = item.ordered ? "\(item.ordinal). " : "• "
            for (prefix, box) in [("[ ] ", "☐ "), ("[x] ", "☑ "), ("[X] ", "☑ ")] where content.string.hasPrefix(prefix) {
                content.deleteCharacters(in: NSRange(location: 0, length: (prefix as NSString).length))
                marker = box
                break
            }
            let depth = shape.outerListItems.count + shape.innerListItems.count
            let indent = String(repeating: "\u{2003}", count: max(depth - 1, 0))
            content.insert(CFText.immutable(string: indent + marker, attributes: attributes(InlineStyle())), at: 0)
        }
        guard content.length > 0 else { return }
        addHTMLCellParagraph(content, isCode: shape.isCodeBlock)
    }

    /// Lays a collected table out as a grid and writes it to the document.
    private mutating func emitHTMLTable(_ table: HTMLTable) {
        // A row with no cells is no height in a browser; here it would be a row of
        // empty cells.
        let rows = table.rows.filter { !$0.isEmpty }
        guard !rows.isEmpty else { return }
        closeTableIfOpen()

        // ── Place each cell, stepping past those spanning down from rows above ──
        struct Placement { var cell: HTMLTableCell; var row: Int; var column: Int; var rowSpan: Int }
        var occupied: [[Bool]] = Array(repeating: [], count: rows.count)
        var placements: [Placement] = []
        var columnCount = 0
        for (rowIndex, row) in rows.enumerated() {
            var column = 0
            for cell in row {
                while column < occupied[rowIndex].count, occupied[rowIndex][column] { column += 1 }
                let remaining = rows.count - rowIndex
                let rowSpan = cell.rowSpan == 0 ? remaining : min(cell.rowSpan, remaining)
                for spanned in rowIndex..<(rowIndex + rowSpan) {
                    let needed = column + cell.columnSpan
                    if occupied[spanned].count < needed {
                        occupied[spanned] += Array(repeating: false, count: needed - occupied[spanned].count)
                    }
                    for index in column..<needed { occupied[spanned][index] = true }
                }
                placements.append(Placement(cell: cell, row: rowIndex, column: column, rowSpan: rowSpan))
                column += cell.columnSpan
                columnCount = max(columnCount, column)
            }
        }

        let textTable = NSTextTable()
        textTable.numberOfColumns = max(columnCount, 1)
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false

        // ── Write them in reading order, filling the gaps a short row leaves ──
        var byPosition: [Int: Placement] = [:]
        for placement in placements { byPosition[placement.row * textTable.numberOfColumns + placement.column] = placement }
        for row in 0..<rows.count {
            for column in 0..<textTable.numberOfColumns {
                if let placement = byPosition[row * textTable.numberOfColumns + column] {
                    writeHTMLTableCell(placement.cell, table: textTable, row: row, column: column,
                                       rowSpan: placement.rowSpan)
                } else if column >= occupied[row].count || !occupied[row][column] {
                    writeHTMLTableCell(HTMLTableCell(), table: textTable, row: row, column: column, rowSpan: 1)
                }
            }
        }
        appendTableGap()
        previousOutermostList = nil
    }

    private mutating func writeHTMLTableCell(_ cell: HTMLTableCell, table: NSTextTable,
                                             row: Int, column: Int, rowSpan: Int) {
        let block = tableCellBlock(table: table, row: row, rowSpan: rowSpan,
                                   column: column, columnSpan: cell.columnSpan, isHeader: cell.isHeader)
        let style = NSMutableParagraphStyle()
        style.textBlocks = [block]
        // A header cell is centered unless it says otherwise, as in a browser.
        if let alignment = cell.alignment ?? (cell.isHeader ? .center : nil) { style.alignment = alignment }
        let spaced = style.mutableCopy() as! NSMutableParagraphStyle
        spaced.paragraphSpacing = fontSize * 0.4

        let content = CFText.mutable()
        let paragraphs = cell.paragraphs.isEmpty ? [CFText.mutable()] : cell.paragraphs
        for (index, paragraph) in paragraphs.enumerated() {
            let isLast = index == paragraphs.count - 1
            let piece = CFText.mutable(attributedString: paragraph)
            if cell.isHeader { Self.embolden(piece) }
            tintNoticesInline(in: piece)
            piece.append(CFText.immutable(string: "\n", attributes: [.font: bodyFont]))
            piece.addAttribute(.paragraphStyle, value: isLast ? style : spaced,
                               range: NSRange(location: 0, length: piece.length))
            content.append(piece)
        }
        output.append(content)
    }

    // MARK: List Markers

    private func markerTabStops(textStart: CGFloat) -> [NSTextTab] {
        [NSTextTab(textAlignment: .right, location: textStart - markerGap),
         NSTextTab(textAlignment: .left, location: textStart)]
    }

    /// The marker for a list item, tabbed into the marker column: "•", "3.", or a check
    /// box when the item is a task ("[ ] " / "[x] "), whose prefix is then removed from
    /// `content`.
    private func marker(for item: ListItem,
                        consumingTaskPrefixOf content: NSMutableAttributedString?) -> NSAttributedString {
        var symbol = item.ordered ? "\(item.ordinal)." : "•"
        var color = NSColor.secondaryLabelColor

        if let content {
            let text = content.string
            for (prefix, box) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where text.hasPrefix(prefix) {
                content.deleteCharacters(in: NSRange(location: 0, length: (prefix as NSString).length))
                symbol = box
                color = .labelColor
                break
            }
        }
        return CFText.immutable(string: "\t\(symbol)\t",
                                  attributes: [.font: bodyFont, .foregroundColor: color])
    }

    /// Writes a list item's marker as a paragraph by itself, for an item that opens with
    /// a box. See the call site.
    private mutating func appendMarkerLine(for item: ListItem, depth: Int) {
        let textStart = CGFloat(max(depth, 1)) * listIndent
        let style = NSMutableParagraphStyle()
        style.tabStops = markerTabStops(textStart: textStart)
        style.headIndent = textStart
        style.paragraphSpacing = 0
        let line = CFText.mutable(attributedString: marker(for: item, consumingTaskPrefixOf: nil))
        line.append(CFText.immutable(string: "\n", attributes: [.font: bodyFont]))
        line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
        output.append(line)
    }

    // MARK: Boxes

    private mutating func quoteBlock(for identity: Int, leftMargin: CGFloat) -> NSTextBlock {
        if let block = blocksByIdentity[identity] { return block }
        let block = NSTextBlock()
        // Without an explicit width a text block shrinks to nothing and wraps its text one
        // character per line.
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(callouts[identity]?.color ?? .tertiaryLabelColor, for: .minX)
        block.setWidth(fontSize * 0.8, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(paragraphGap, type: .absoluteValueType, for: .margin, edge: .maxY)
        if leftMargin > 0 {
            block.setWidth(leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
        }
        blocksByIdentity[identity] = block
        return block
    }

    private mutating func codeBlock(for identity: Int, leftMargin: CGFloat) -> NSTextBlock {
        if let block = blocksByIdentity[identity] { return block }
        let block = NoteMarkdownFillBlock()
        block.cornerRadius = fillCornerRadius
        block.setValue(100, type: .percentageValueType, for: .width)
        block.backgroundColor = .quaternaryLabelColor
        block.setWidth(fontSize * 0.7, type: .absoluteValueType, for: .padding)
        block.setWidth(paragraphGap, type: .absoluteValueType, for: .margin, edge: .maxY)
        if leftMargin > 0 {
            block.setWidth(leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
        }
        blocksByIdentity[identity] = block
        return block
    }

    /// A box whose only visible part is its top border: a full-width horizontal rule.
    private static func ruleBlock(leftMargin: CGFloat) -> NSTextBlock {
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
        block.setBorderColor(.separatorColor, for: .minY)
        block.setWidth(6, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(6, type: .absoluteValueType, for: .margin, edge: .maxY)
        if leftMargin > 0 {
            block.setWidth(leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
        }
        return block
    }

    // MARK: Tables

    private mutating func appendTableCell(_ content: NSMutableAttributedString,
                                          shape: Shape,
                                          tableIdentity: Int,
                                          column: Int) {
        if table?.identity != tableIdentity {
            closeTableIfOpen()
            let textTable = NSTextTable()
            textTable.numberOfColumns = max(shape.tableColumns.count, 1)
            textTable.collapsesBorders = true
            textTable.hidesEmptyCells = false
            table = (tableIdentity, textTable, shape.tableColumns)
            tableRowIdentity = nil
            tableRowIndex = -1
        }
        if tableRowIdentity != shape.tableRowIdentity {
            fillRestOfTableRow()
            tableRowIdentity = shape.tableRowIdentity
            tableRowIsHeader = shape.isTableHeader
            tableRowIndex += 1
            nextTableColumn = 0
        }
        // Cells the parser skipped because they were empty.
        while nextTableColumn < column { writeTableCell(CFText.mutable()) }
        writeTableCell(content)
    }

    /// Writes one cell at `nextTableColumn` of the current row and advances.
    private mutating func writeTableCell(_ content: NSMutableAttributedString) {
        guard let table else { return }
        let column = nextTableColumn
        nextTableColumn += 1
        guard column < table.textTable.numberOfColumns else { return }

        let cell = tableCellBlock(table: table.textTable, row: tableRowIndex, rowSpan: 1,
                                  column: column, columnSpan: 1, isHeader: tableRowIsHeader)

        let style = NSMutableParagraphStyle()
        style.textBlocks = [cell]
        if column < table.columns.count {
            switch table.columns[column].alignment {
            case .left: style.alignment = .left
            case .center: style.alignment = .center
            case .right: style.alignment = .right
            @unknown default: break
            }
        }

        let whole = NSRange(location: 0, length: content.length)
        if tableRowIsHeader {
            unsafe content.enumerateAttribute(.font, in: whole) { value, range, _ in
                guard let font = value as? NSFont else { return }
                content.addAttribute(.font, value: Self.font(font, adding: .bold), range: range)
            }
        }
        content.append(CFText.immutable(string: "\n", attributes: [.font: bodyFont]))
        content.addAttribute(.paragraphStyle, value: style,
                             range: NSRange(location: 0, length: content.length))
        output.append(content)
    }

    /// One cell's box, for a Markdown table or an HTML one.
    private func tableCellBlock(table: NSTextTable, row: Int, rowSpan: Int,
                                column: Int, columnSpan: Int, isHeader: Bool) -> NSTextTableBlock {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: rowSpan,
                                    startingColumn: column, columnSpan: columnSpan)
        cell.setWidth(1, type: .absoluteValueType, for: .border)
        cell.setBorderColor(.separatorColor)
        cell.setWidth(fontSize * 0.45, type: .absoluteValueType, for: .padding)
        if isHeader { cell.backgroundColor = .quaternaryLabelColor }
        return cell
    }

    private mutating func fillRestOfTableRow() {
        guard let table, tableRowIndex >= 0 else { return }
        while nextTableColumn < table.textTable.numberOfColumns {
            writeTableCell(CFText.mutable())
        }
    }

    /// Ends the table in progress, if any, and puts a paragraph's gap beneath it.
    private mutating func closeTableIfOpen() {
        guard table != nil else { return }
        fillRestOfTableRow()
        table = nil
        tableRowIdentity = nil
        appendTableGap()
    }

    /// A table's cells cannot carry spacing after the table as a whole, so the gap is an
    /// empty paragraph of exactly that height.
    private func appendTableGap() {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = paragraphGap
        style.maximumLineHeight = paragraphGap
        output.append(CFText.immutable(
            string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 1), .paragraphStyle: style]))
    }
}

// MARK: - PassCache

/// What one styling pass builds once and then hands out again: the attributes of each
/// inline style, and each image — its file read once, and decoded once for each size it
/// is drawn at. One per `Builder`, so it is never shared between threads.
private final class PassCache {

    /// Attributes by `Builder.InlineStyle.cacheKey`, without a link.
    var attributes: [UInt16: [NSAttributedString.Key: Any]] = [:]

    /// An image file, as far as it has been read.
    enum Picture {
        /// A single bitmap, not yet decoded: decoding waits until the size it is drawn at
        /// is known, and then decodes only as many pixels as that needs.
        case bitmap(CGImageSource, naturalSize: NSSize)
        /// Anything else AppKit can draw — a PDF, an icon file of several sizes — as
        /// `NSImage` reads it.
        case other(NSImage)

        /// The size it is shown at when nothing else says, in points.
        var naturalSize: NSSize {
            switch self {
            case .bitmap(_, let size): size
            case .other(let image): image.size
            }
        }
    }

    /// Pictures by file path; nil for a file that is not one.
    private var pictures: [String: Picture?] = [:]

    /// Decoded bitmaps, by file path and pixel size.
    private var decoded: [String: NSImage?] = [:]

    /// The display scale a bitmap is decoded for. A Mac display is at most 2×.
    private static let backingScale: CGFloat = 2

    /// The picture in `file`, read on first request, or nil if it is not an image.
    func picture(at file: URL) -> Picture? {
        let key = file.path(percentEncoded: false)
        if let known = pictures[key] { return known }
        let picture = Self.read(file)
        pictures[key] = .some(picture)
        return picture
    }

    /// What `picture` draws at `size`: a bitmap decoded now — off the main thread — to
    /// the pixels `size` needs on a Retina display, rather than at its full size on the
    /// main thread when first drawn and kept that way. A 24-megapixel photo shown 557
    /// points wide is decoded to about 1,100 pixels, not 6,000.
    func image(of picture: Picture, at file: URL, drawnAt size: NSSize) -> NSImage? {
        switch picture {
        case .other(let image):
            return image
        case .bitmap(let source, _):
            let maximumPixels = max(Int((max(size.width, size.height) * Self.backingScale).rounded(.up)), 1)
            let key = file.path(percentEncoded: false) + "\u{0}\(maximumPixels)"
            if let known = decoded[key] { return known }
            // Never enlarged: a bitmap smaller than this is decoded at its own size.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixels
            ]
            // Should ImageIO read the file but fail to scale it, AppKit's own reading is
            // the fallback, as before this decoding existed.
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                .map { NSImage(cgImage: $0, size: size) }
                ?? NSImage(contentsOf: file).flatMap { $0.isValid ? $0 : nil }
            decoded[key] = .some(image)
            return image
        }
    }

    /// Reads what `file` holds. Sized exactly as `NSImage` sizes it, so a picture is shown
    /// as it always was: turned by its EXIF orientation, then each side scaled by its
    /// resolution (72 dpi is a point per pixel; a 144-dpi screenshot is half its pixels).
    private static func read(_ file: URL) -> Picture? {
        if let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           // One bitmap; or an animated GIF, of which, as before, the first frame is shown.
           CGImageSourceGetCount(source) == 1
            || (CGImageSourceGetCount(source) > 1 && CGImageSourceGetType(source) as String? == "com.compuserve.gif"),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
           pixelWidth > 0, pixelHeight > 0 {
            var width = pixelWidth, height = pixelHeight
            // Orientations 5–8 turn the picture a quarter turn.
            if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
               (5...8).contains(orientation) {
                swap(&width, &height)
            }
            func points(_ pixels: Double, resolution key: CFString) -> Double {
                guard let dpi = (properties[key] as? NSNumber)?.doubleValue, dpi > 0 else { return pixels }
                return pixels * 72 / dpi
            }
            return .bitmap(source, naturalSize: NSSize(width: points(width, resolution: kCGImagePropertyDPIWidth),
                                                       height: points(height, resolution: kCGImagePropertyDPIHeight)))
        }
        guard let image = NSImage(contentsOf: file), image.isValid,
              image.size.width > 0, image.size.height > 0 else { return nil }
        return .other(image)
    }
}
