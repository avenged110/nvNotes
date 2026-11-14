// MARK: - MarkdownAndEditorTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The Markdown rendering, and the swap between a Markdown note's editor and its static
// view. The property that matters most is tested first-hand: nothing the static view does
// can change the editor's text, which is the note.

import AppKit
@testable import nvNotes

// MARK: - Helpers

@MainActor
private func render(_ markdown: String) -> NSAttributedString {
    NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(markdown), fontSize: 13)
}

private extension NSAttributedString {
    /// The attributes at the first occurrence of `substring`, or nil when it is absent.
    func attributes(of substring: String) -> [NSAttributedString.Key: Any]? {
        let range = (string as NSString).range(of: substring)
        guard range.location != NSNotFound else { return nil }
        return unsafe attributes(at: range.location, effectiveRange: nil)
    }

    func font(of substring: String) -> NSFont? { attributes(of: substring)?[.font] as? NSFont }

    func paragraphStyle(of substring: String) -> NSParagraphStyle? {
        attributes(of: substring)?[.paragraphStyle] as? NSParagraphStyle
    }
}

private extension NSFont {
    var isBold: Bool { fontDescriptor.symbolicTraits.contains(.bold) }
    var isItalic: Bool { fontDescriptor.symbolicTraits.contains(.italic) }
}

/// An editor built the way `NoteEditorRepresentable.makeNSView` builds one, in a window
/// that is never shown.
@MainActor
private struct EditorFixture {
    let window: NSWindow
    let container: NoteEditorContainer
    let textView: NoteTextView

    init(text: String, markdown: Bool, store: NoteStore? = nil, note: Note? = nil) {
        textView = NoteTextView(usingTextLayoutManager: false)
        textView.isRichText = false
        textView.isEditable = true
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.string = text

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        container = NoteEditorContainer(scrollView: scrollView, textView: textView)
        textView.note = note
        if markdown { container.installViewModeBar(store: store) }

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.layoutSubtreeIfNeeded()
    }
}

// MARK: - Markdown

@MainActor
let markdownTests: [TestCase] = [

    ("Markdown: ==text== is highlighted, but not in code or around spaces", { run, _ in
        let text = render("A ==bright **bold**== word, `==code==`, a == b, and ====.\n")
        run.expect(text.string.contains("A bright bold word"), "the delimiters are removed: \(text.string)")
        run.expect(text.attributes(of: "bright")?[.backgroundColor] != nil, "the text is filled")
        run.expect(text.font(of: "bold")?.isBold == true, "and keeps its other styling")
        run.expect(text.string.contains("==code=="), "inside inline code it is literal")
        run.expect(text.string.contains("a == b") && text.string.contains("===="), "a lone == is not a delimiter")
        run.expect(text.attributes(of: "a == b")?[.backgroundColor] == nil, "and fills nothing")
    }),

    ("Markdown: a [!NOTE] quote is a callout with a title", { run, _ in
        let text = render("> [!warning]\n> Mind the *gap*.\n\n> [!BOGUS] stays\n")
        run.expect(!text.string.contains("[!warning]"), "the marker is replaced: \(text.string)")
        run.expect(text.string.contains("Warning\u{2028}Mind the gap."), "by a title above the text")
        run.expectEqual(text.attributes(of: "Warning")?[.foregroundColor] as? NSColor, NSColor.systemOrange,
                        "in the callout's color")
        let block = text.paragraphStyle(of: "Mind")?.textBlocks.first
        run.expectEqual(block?.borderColor(for: .minX), NSColor.systemOrange, "and the bar takes it too")
        run.expect(text.string.contains("[!BOGUS] stays"), "an unknown kind is an ordinary quote")
    }),

    ("Markdown: YAML front matter is shown as a code block, not a rule and heading", { run, _ in
        let source = "---\ntitle: Trip\ntags: [a, b]\n---\n\n# Plan\n"
        let text = render(source)
        run.expect(text.string.contains("title: Trip\ntags: [a, b]"), "its lines are kept: \(text.string)")
        run.expect(text.font(of: "title: Trip")?.isFixedPitch == true, "in code type")
        run.expect(text.font(of: "Plan")?.isBold == true, "and the note's own heading follows")
        run.expect(NoteMarkdownRenderer.frontMatterAsCodeBlock("---\n\nJust a rule\n\n---\n") == nil,
                   "rules around prose are not front matter")
        run.expect(NoteMarkdownRenderer.frontMatterAsCodeBlock("Intro\n---\nk: v\n---\n") == nil,
                   "and only the very top counts")
    }),

    ("Markdown: [[wiki links]] link to notes and headings", { run, _ in
        let text = render("See [[Trip Plan]], [[Trip Plan#Day 2|day two]], [[#Setup]] and `[[raw]]`.\n")
        run.expect(text.string.contains("See Trip Plan, day two, Setup and [[raw]]."), "shown text: \(text.string)")
        let link = text.attributes(of: "Trip Plan")?[.link] as? URL
        run.expectEqual(link.flatMap(NoteMarkdownRenderer.wikiLinkTarget), "Trip Plan", "links to the note")
        let alias = text.attributes(of: "day two")?[.link] as? URL
        run.expectEqual(alias.flatMap(NoteMarkdownRenderer.wikiLinkTarget), "Trip Plan#Day 2", "an alias keeps the target")
        run.expectEqual((text.attributes(of: "Setup")?[.link] as? URL)?.absoluteString, "#setup",
                        "a heading-only link is an anchor in this note")
        run.expect(text.attributes(of: "[[raw]]")?[.link] == nil, "inside inline code it is literal")
    }),

    ("Markdown: the new syntax holds up at its edges", { run, _ in
        for target in ["100% done", "a?b=c", "Ünïcödé note", "C# tips", "a/b", "  spaced  ", "x%2Fy", "emoji 🎉"] {
            let url = NoteMarkdownRenderer.wikiLink(to: target)
            run.expectEqual(url.flatMap(NoteMarkdownRenderer.wikiLinkTarget), target, "\(target.debugDescription) survives its URL")
        }
        let embed = render("An ![[photo.png]] embed.\n")
        run.expect(embed.string.contains("![[photo.png]]") && embed.attributes(of: "photo")?[.link] == nil,
                   "an embed is left as written")
        let address = render("Go to https://example.com/?a=Zm9v==&b=YmFy== now, ==and this==.\n")
        run.expect(address.string.contains("a=Zm9v==&b=YmFy=="), "\"==\" in a shown address is not markup")
        run.expect(address.attributes(of: "and this")?[.backgroundColor] != nil, "while it still works beside it")
        let notice = render("==see ![x](https://example.com/x.png) here==\n")
        run.expect(notice.attributes(of: "see")?[.backgroundColor] != nil, "a highlight around a notice")
        run.expect(NoteMarkdownRenderer.frontMatterAsCodeBlock("---\n\nstatus: draft\n\n---\n") == nil,
                   "a rule, a blank line, then text is not front matter")
        run.expect(NoteMarkdownRenderer.frontMatterAsCodeBlock("---\r\nk: v\r\n---\r\nBody") != nil, "CRLF front matter")
        let fence = NoteMarkdownRenderer.frontMatterAsCodeBlock("---\nk: ```x```\n---\n")!
        run.expect(fence.hasPrefix("````yaml"), "a fence longer than any backticks inside")
        let nestedCallout = render("> > [!TIP]\n> > inner\n>\n> outer\n")
        run.expect(nestedCallout.string.contains("Tip\u{2028}inner"), "a callout nested in a quote")
        run.expect(render("> [!NOTE]x\n").string.contains("[!NOTE]x"), "a marker run into text is not one")
        run.expect(render("- > [!NOTE]\n  > in a list\n").string.contains("Note\u{2028}in a list"), "a callout under a list item")
    }),

    ("HTML tables: forgotten closing tags, code in cells, and spans in odd units", { run, _ in
        let forgotten = render("<table><tr><td>cell</td></tr>\n\n# Rest of the note\n")
        run.expect(forgotten.string.range(of: "cell")!.lowerBound < forgotten.string.range(of: "Rest")!.lowerBound,
                   "Markdown after a table left open between rows follows the table")
        run.expect(forgotten.paragraphStyle(of: "Rest")?.textBlocks.isEmpty == true, "outside it")
        let code = render("<table><tr><td>\n\n```\nline one\nline two\n```\n\n</td></tr></table>")
        run.expect(code.string.contains("line one\u{2028}line two"), "a code block's lines stay one paragraph in a cell")
        let crlf = render("<table><tr><td>\r\n\r\n```\r\nl1\r\nl2\r\n```\r\n\r\n</td></tr></table>\r\n")
        run.expect(!crlf.string.contains("l2\r") && !crlf.string.contains("l2\u{2028}"),
                   "and with CRLF line endings no stray break is left: \(crlf.string.debugDescription)")
        let shown = render("<table><tr><td>\n\n```html\n<td>example</td>\n```\n\n</td></tr></table>")
        run.expect(shown.string.contains("<td>example</td>"), "a fenced block naming its language is shown as code")
        let units = render("<table><tr><td colspan=\"2px\">two</td></tr><tr><td>a</td><td>b</td></tr></table>")
        run.expectEqual((units.paragraphStyle(of: "two")?.textBlocks.first as? NSTextTableBlock)?.columnSpan, 2,
                        "a span read as a browser reads it")
    }),

    ("Markdown: a wiki link opens the note it names, or searches for a missing one", { run, scratch in
        let folder = try scratch.folder("wiki-links")
        _ = try folder.writing("Home.md", "Go to [[trip plan]] or [[Nowhere Yet]].\n")
        _ = try folder.writing("Trip Plan.md", "plan\n")
        let store = await launchStore(over: folder)
        guard let home = store.allNotes.first(where: { $0.title == "Home" }) else { run.fail("no Home note"); return }
        store.select(home)
        let pane = NoteMarkdownPane(store: store)
        pane.show(source: home.body, notesFolder: folder)
        let storage = pane.textView.string as NSString
        @MainActor func click(_ shown: String) {
            let index = storage.range(of: shown).location
            let link = unsafe pane.textView.textStorage!.attribute(.link, at: index, effectiveRange: nil)!
            _ = pane.textView(pane.textView, clickedOnLink: link, at: index)
        }
        click("trip plan")
        run.expectEqual(store.selectedNote?.title, "Trip Plan", "matched by title, ignoring case")
        store.select(home)
        click("Nowhere Yet")
        run.expectEqual(store.searchText, "Nowhere Yet",
                        "a missing note's title is searched for, as if typed, ready to create")
    }),

    ("Markdown: block and inline syntax is rendered, not shown", { run, _ in
        let source = """
        # Heading *slanted*

        Body with **strong**, `mono`, ~~gone~~ and a [site](https://example.com/page).
        First line\\
        second line

        - bullet one
        - bullet two
          1. ordered inner
        - [ ] open task
        - [x] done task

        > quoted words
        >
        > quoted again

        ```
        let code = 1
        let more = 2
        ```

        ---

        Closing paragraph.
        """
        let output = render(source)
        let text = output.string

        for syntax in ["# ", "**", "~~", "](", "```", "- bullet", "> quoted", "[ ]", "[x]", "---"] {
            run.expect(!text.contains(syntax), "\(syntax.debugDescription) does not survive into the rendering")
        }
        for words in ["Heading slanted", "strong", "mono", "gone", "site", "bullet one", "ordered inner",
                      "open task", "done task", "quoted words", "quoted again", "let code = 1\nlet more = 2",
                      "Closing paragraph."] {
            run.expect(text.contains(words), "\(words.debugDescription) is in the rendering")
        }

        let body = NSFont.systemFont(ofSize: 13)
        run.expect(output.font(of: "Heading")?.isBold == true, "a heading is bold")
        run.expect((output.font(of: "Heading")?.pointSize ?? 0) > body.pointSize, "and larger than body text")
        run.expect(output.font(of: "slanted")?.isItalic == true, "emphasis inside a heading stays italic")
        run.expect(output.font(of: "strong")?.isBold == true, "strong text is bold")
        run.expect(output.font(of: "Body with")?.isBold == false, "ordinary text is not")
        run.expect(output.font(of: "mono")?.isFixedPitch == true, "inline code is monospaced")
        run.expect(output.font(of: "let code")?.isFixedPitch == true, "a code block is monospaced")
        run.expect(output.attributes(of: "gone")?[.strikethroughStyle] != nil, "strikethrough is struck")
        run.expectEqual(output.attributes(of: "site")?[.link] as? URL, URL(string: "https://example.com/page"),
                        "a link carries its destination")
        run.expect(text.contains("First line\u{2028}second line"),
                   "a hard break stays inside its paragraph")

        run.expect(text.contains("\t\u{2022}\tbullet one"), "a bullet gets a marker")
        run.expect(text.contains("\t1.\tordered inner"), "an ordered item gets its number")
        run.expect(text.contains("\t\u{2610}\topen task"), "an open task gets an empty box")
        run.expect(text.contains("\t\u{2611}\tdone task"), "a finished task gets a checked box")
        let outer = output.paragraphStyle(of: "bullet two")?.headIndent ?? 0
        let inner = output.paragraphStyle(of: "ordered inner")?.headIndent ?? 0
        run.expect(outer > 0 && inner > outer, "a nested list is indented further than its parent")

        let quoteBlocks = output.paragraphStyle(of: "quoted words")?.textBlocks ?? []
        let quoteAgain = output.paragraphStyle(of: "quoted again")?.textBlocks ?? []
        run.expectEqual(quoteBlocks.count, 1, "a block quote is boxed")
        run.expect(quoteBlocks.first === quoteAgain.first, "its paragraphs share one box")
        let codeBlocks = output.paragraphStyle(of: "let code")?.textBlocks ?? []
        run.expect(codeBlocks.first?.backgroundColor != nil, "a code block has a background")
        run.expect(codeBlocks.first === output.paragraphStyle(of: "let more")?.textBlocks.first,
                   "every line of a code block is in the same box")
    }),

    ("Markdown: a table keeps its grid, including empty cells", { run, _ in
        let output = render("""
        | Name | Qty | Note |
        |------|:---:|-----:|
        | Nuts |     | few  |
        | Bolt | 4   |      |

        After.
        """)
        var cells: [(row: Int, column: Int)] = []
        var tables = Set<ObjectIdentifier>()
        let text = output.string as NSString
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length),
                                 options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
            let location = min(range.location, max(text.length - 1, 0))
            let style = unsafe output.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle
            for case let cell as NSTextTableBlock in style?.textBlocks ?? [] {
                cells.append((cell.startingRow, cell.startingColumn))
                tables.insert(ObjectIdentifier(cell.table))
            }
        }
        run.expectEqual(tables.count, 1, "one table")
        run.expectEqual(cells.count, 9, "three rows of three cells, the empty ones included")
        run.expectEqual(Set(cells.map { "\($0.row),\($0.column)" }).count, 9, "each in its own position")
        run.expectEqual(output.paragraphStyle(of: "Qty")?.alignment, .center, "column alignment is honored")
        run.expect(output.font(of: "Name")?.isBold == true, "the header row is bold")
        run.expect(output.paragraphStyle(of: "After.")?.textBlocks.isEmpty == true,
                   "text after the table is outside it")
    }),

    ("Markdown: boxes nest under list items, and lists nest inside boxes", { run, _ in
        let output = NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse("""
        - first item

          ```
          under a bullet
          second code line
          ```
        - > quote opening an item

        > quoted intro
        > - quoted bullet

        ```
        top level code
        ```

        <div>
        raw html
        </div>

        After.
        """), fontSize: 13, fillCornerRadius: 5)
        let text = output.string

        // A code block under a bullet: the BOX is moved right, not the text inside it.
        let nested = output.paragraphStyle(of: "under a bullet")
        let nestedBox = nested?.textBlocks.first
        run.expect(nestedBox is NoteMarkdownFillBlock, "a code block is a rounded fill block")
        run.expectEqual((nestedBox as? NoteMarkdownFillBlock)?.cornerRadius, 5, "with the radius asked for")
        run.expect((nestedBox?.width(for: .margin, edge: .minX) ?? 0) > 0, "it sits under its list item")
        run.expectEqual(nested?.headIndent, 0, "and its lines are not indented again inside it")
        run.expect(nestedBox === output.paragraphStyle(of: "second code line")?.textBlocks.first,
                   "both of its lines are in the one box")
        let topLevel = output.paragraphStyle(of: "top level code")?.textBlocks.first
        run.expectEqual(topLevel?.width(for: .margin, edge: .minX), 0, "a top-level code block has no such margin")
        run.expect((topLevel?.copy() as? NoteMarkdownFillBlock)?.cornerRadius == 5, "a copied block keeps its radius")

        // A quote that opens a list item: the marker gets its own line above the box.
        run.expect(text.contains("\t\u{2022}\t\nquote opening an item"),
                   "an item that opens with a box still gets its marker")
        run.expect((output.paragraphStyle(of: "quote opening")?.textBlocks.first?
            .width(for: .margin, edge: .minX) ?? 0) > 0, "and the quote sits under it")

        // A list inside a quote: indented within the box, which stays at the margin.
        let quotedBullet = output.paragraphStyle(of: "quoted bullet")
        run.expect(text.contains("\t\u{2022}\tquoted bullet"), "a bullet inside a quote is marked inline")
        run.expect((quotedBullet?.headIndent ?? 0) > 0, "and indented inside the quote")
        run.expectEqual(quotedBullet?.textBlocks.first?.width(for: .margin, edge: .minX), 0,
                        "while the quote itself is not moved")
        run.expect(quotedBullet?.textBlocks.first === output.paragraphStyle(of: "quoted intro")?.textBlocks.first,
                   "and is the same box as the rest of the quote")

        // Block HTML is rendered, not shown as written, with nothing doubled.
        run.expect(text.contains("raw html\n") && !text.contains("<div>"), "an HTML block shows its content, not its tags")
        run.expect(!text.contains("\n\n"), "no leaf leaves an empty paragraph behind")
        run.expect(output.paragraphStyle(of: "After.")?.textBlocks.isEmpty == true, "text after the boxes is outside them")
    }),

    ("Markdown: line endings, and a table inside a quote, are handled", { run, _ in
        let windows = render("# Title\r\n\r\nfirst\r\n\r\n- item\r\n")
        run.expect(!windows.string.contains("\r"), "carriage returns do not reach the rendering")
        run.expect(windows.string.contains("Title\nfirst\n"), "CRLF separates blocks as LF does")
        run.expect(windows.font(of: "Title")?.isBold == true, "and its syntax is still recognized")

        // Drawn, not just built: AppKit throws while DRAWING a table cell nested in a
        // plain text block, so this lays the result out and renders it.
        let quoted = render("> intro\n>\n> | A | B |\n> |---|---|\n> | 1 | 2 |\n>\n> outro\n")
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        unsafe textView.textStorage?.setAttributedString(quoted)
        if let rep = textView.bitmapImageRepForCachingDisplay(in: textView.bounds) {
            textView.cacheDisplay(in: textView.bounds, to: rep)
        }
        run.expect(quoted.string.contains("A\nB\n1\n2\n"), "the quoted table's cells are all present")
        run.expect(quoted.paragraphStyle(of: "intro")?.textBlocks.count == 1, "the text around it is still quoted")
    }),

    ("Markdown: an enormous note is declined rather than rendered", { run, _ in
        let pane = NoteMarkdownPane(store: nil)
        let huge = String(repeating: "# heading\n\nparagraph text\n\n", count: Preferences.markdownRenderByteLimit / 20)
        run.expect(huge.utf8.count > Preferences.markdownRenderByteLimit, "the fixture is over the limit")
        let started = Date()
        pane.show(source: huge, notesFolder: nil)
        run.expect(Date().timeIntervalSince(started) < 0.5, "declining is immediate")
        run.expect(pane.textView.string.contains("too large"), "the view says why")
        pane.show(source: "# small again", notesFolder: nil)
        run.expect(pane.textView.string.contains("small again"), "and a normal note renders afterwards")

        // What the limit bounds: the wait under the spinner. Kept honest here — styling is
        // one of three background steps, measured in this unoptimized build.
        let big = String(repeating: "## Section\n\nText with **bold**, `code`, and a [link](https://example.com).\n\n- one\n- two\n\n",
                         count: 6000)
        let parsed = NoteMarkdownRenderer.parse(big)
        let stylingStarted = Date()
        let styled = NoteMarkdownRenderer.render(parsed, fontSize: 13)
        let perMegabyte = Date().timeIntervalSince(stylingStarted) / (Double(big.utf8.count) / 1_048_576)
        print(String(format: "    (styling: %.2f s per MB, unoptimized build)", perMegabyte))
        run.expect(styled.length > 0, "a note under the limit is styled")
        run.expect(perMegabyte * Double(Preferences.markdownRenderByteLimit) / 1_048_576 < 30,
                   "styling a note at the limit stays well under a minute, even unoptimized")
    }),

    ("HTML: tags, attributes, and character references are tokenized", { run, _ in
        typealias T = NoteHTMLToken
        run.expectEqual(NoteHTMLTokenizer.tokenize("a <B CLASS='x' hidden>b</B> c"),
                        [T.text("a "), T.open(name: "b", attributes: ["class": "x", "hidden": ""]),
                         T.text("b"), T.close(name: "b"), T.text(" c")], "names are lowercased, attributes read")
        run.expectEqual(NoteHTMLTokenizer.tokenize("<img src=\"a b.png\" width=40/>"),
                        [T.open(name: "img", attributes: ["src": "a b.png", "width": "40"])], "quoted, bare, and self-closed")
        run.expectEqual(NoteHTMLTokenizer.tokenize("x<!-- <b>no</b> -->y<!DOCTYPE html>"),
                        [T.text("x"), T.comment, T.text("y"), T.comment], "comments swallow what is inside them")
        run.expectEqual(NoteHTMLTokenizer.tokenize("1 < 2 && 3 > 2 <3"), [T.text("1 < 2 && 3 > 2 <3")],
                        "a < that begins no tag is text")
        run.expectEqual(NoteHTMLTokenizer.tokenize("<b"), [T.open(name: "b", attributes: [:])], "an unterminated tag ends at the input")
        run.expectEqual(NoteHTMLTokenizer.tokenize("<!-- never closed"), [T.comment], "as does an unterminated comment")
        run.expectEqual(NoteHTMLTokenizer.decodeCharacterReferences("&lt;a&gt; &amp;&amp; &#65;&#x1F600; &nbsp;| &bogus; & alone &copy;"),
                        "<a> && A\u{1F600} \u{00A0}| &bogus; & alone \u{A9}", "known references decode; unknown ones stay")
        run.expectEqual(NoteHTMLTokenizer.tokenize("<a href=\"?a=1&amp;b=2\">"),
                        [T.open(name: "a", attributes: ["href": "?a=1&b=2"])], "references decode inside attributes")
    }),

    ("HTML: the supported subset is rendered, and the rest is flagged", { run, _ in
        let output = render("""
        Inline <b>heavy <i>both</i></b> plain <u>under</u> <s>gone</s> <kbd>Key</kbd> H<sub>2</sub>O x<sup>2</sup> \
        <mark>lit</mark> <a href="https://example.com/a">anchor</a> one<br>two <span style="color:red">tinted</span> <!-- secret --> end.

        <div align="center">
          <h2>Centered &amp; Titled</h2>
          Some   <b>bold</b>
          text.
        </div>

        <ul><li>first</li><li>second<ol start="3"><li>third</li></ol></li></ul>
        <blockquote>quoted html</blockquote>
        <pre>
        keep   spaces
          indented
        </pre>
        <table><tr><td>cell a</td><td>cell b</td></tr></table>
        <video src="v.mp4"></video>
        <script>alert("x")</script>

        After **markdown**.
        """)
        let text = output.string

        for tag in ["<b>", "</b>", "<i>", "<u>", "<br>", "<div", "</div>", "<h2>", "<ul>", "<li>", "<pre>", "secret", "alert"] {
            run.expect(!text.contains(tag), "\(tag) does not appear in the rendering")
        }
        run.expect(output.font(of: "heavy")?.isBold == true, "<b> is bold")
        run.expect(output.font(of: "both")?.isBold == true && output.font(of: "both")?.isItalic == true, "nested <i> adds italic")
        run.expect(output.font(of: " plain")?.isBold == false, "and </b> ends it")
        run.expect(output.attributes(of: "under")?[.underlineStyle] != nil, "<u> underlines")
        run.expect(output.attributes(of: "gone")?[.strikethroughStyle] != nil, "<s> strikes through")
        run.expect(output.font(of: "Key")?.isFixedPitch == true, "<kbd> is monospaced")
        run.expect(((output.attributes(of: "2O")?[.baselineOffset] as? CGFloat) ?? 0) < 0, "<sub> is lowered")
        run.expect(((output.attributes(of: "2 ")?[.baselineOffset] as? CGFloat) ?? 0) > 0, "<sup> is raised")
        run.expect(output.attributes(of: "lit")?[.backgroundColor] != nil, "<mark> is highlighted")
        run.expectEqual(output.attributes(of: "anchor")?[.link] as? URL, URL(string: "https://example.com/a"), "<a> links")
        run.expect(text.contains("one\u{2028}two"), "<br> breaks the line inside its paragraph")
        run.expect(text.contains("tinted"), "an unsupported tag's text is still shown")

        run.expectEqual(output.paragraphStyle(of: "Centered & Titled")?.alignment, .center, "align=center centers")
        run.expect(output.font(of: "Centered & Titled")?.isBold == true
                   && (output.font(of: "Centered & Titled")?.pointSize ?? 0) > 13, "<h2> is a heading")
        run.expect(text.contains("Some bold text."), "whitespace collapses as in HTML")
        run.expectEqual(output.paragraphStyle(of: "Some bold")?.alignment, .center, "the div's text is centered too")
        run.expect(text.contains("\t\u{2022}\tfirst") && text.contains("\t3.\tthird"), "HTML lists get markers, honoring start")
        run.expect((output.paragraphStyle(of: "third")?.headIndent ?? 0) > (output.paragraphStyle(of: "first")?.headIndent ?? 0),
                   "a nested HTML list is indented further")
        run.expectEqual(output.paragraphStyle(of: "quoted html")?.textBlocks.count, 1, "<blockquote> is boxed")
        run.expect(text.contains("keep   spaces\n  indented"), "<pre> keeps its spacing and lines")
        run.expect(output.paragraphStyle(of: "keep   spaces")?.textBlocks.first is NoteMarkdownFillBlock, "in a code box")
        run.expect(output.font(of: "markdown")?.isBold == true, "Markdown after the HTML is unaffected")
        run.expect(output.paragraphStyle(of: "After")?.alignment != .center, "and not centered")

        var notices: [String] = []
        unsafe output.enumerateAttribute(NoteMarkdownRenderer.noticeKey,
                                         in: NSRange(location: 0, length: output.length)) { value, _, _ in
            if let message = value as? String { notices.append(message) }
        }
        run.expectEqual(notices, ["HTML <span> is not rendered",
                                  "HTML <video> is not rendered", "HTML <script> is not run or applied"],
                        "each thing left out is flagged where it stood, and nothing else is")
        run.expect(output.paragraphStyle(of: "cell b")?.textBlocks.first is NSTextTableBlock,
                   "an HTML table is laid out as a table")
    }),

    ("HTML tables: a grid with header cells, spans, and alignment", { run, _ in
        let output = render("""
        <table>
          <thead><tr><th>Name</th><th align="right">Qty</th><th>Note</th></tr></thead>
          <tbody>
            <tr><td rowspan="2">Apples</td><td style="text-align: right">3</td><td>red</td></tr>
            <tr><td colspan="2">both <b>columns</b></td></tr>
            <tr><td>short row</td></tr>
          </tbody>
        </table>

        After.
        """)
        func cell(_ text: String) -> NSTextTableBlock? {
            output.paragraphStyle(of: text)?.textBlocks.first as? NSTextTableBlock
        }
        guard let name = cell("Name"), let apples = cell("Apples"), let both = cell("both"),
              let short = cell("short row") else {
            run.fail("not every cell is a table cell: \(output.string.debugDescription)"); return
        }
        run.expectEqual(name.table.numberOfColumns, 3, "three columns")
        run.expect(name.table === both.table && name.table === short.table, "one table")
        run.expect(output.font(of: "Name")?.isBold == true, "<th> is bold")
        run.expectEqual(output.paragraphStyle(of: "Name")?.alignment, .center, "and centered by default")
        run.expectEqual(output.paragraphStyle(of: "Qty")?.alignment, .right, "unless it says otherwise")
        run.expectEqual(output.paragraphStyle(of: "3")?.alignment, .right, "text-align in a style is honored")
        run.expect(name.backgroundColor != nil && apples.backgroundColor == nil, "header cells are shaded")
        run.expectEqual([apples.startingRow, apples.rowSpan, apples.startingColumn], [1, 2, 0], "rowspan")
        run.expectEqual([both.startingRow, both.startingColumn, both.columnSpan], [2, 1, 2],
                        "a cell steps past one spanning down into its row")
        run.expect(output.font(of: "columns")?.isBold == true, "inline HTML in a cell is styled")
        run.expectEqual([short.startingRow, short.startingColumn], [3, 0], "a short row")
        var cellsInLastRow = 0
        unsafe output.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: output.length)) { value, _, _ in
            if let block = (value as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock, block.startingRow == 3 {
                cellsInLastRow += 1
            }
        }
        run.expectEqual(cellsInLastRow, 3, "is filled out with empty cells")
        run.expect(output.paragraphStyle(of: "After")?.textBlocks.isEmpty == true, "the note carries on after the table")
        run.expect(!output.string.contains("<t"), "no tags are shown")
    }),

    ("HTML tables: Markdown set off by blank lines lands in its cell", { run, _ in
        let output = render("""
        <table>
        <tr>
        <td>

        **Bold** and ==lit== and [[Other Note]]

        - one
        - [x] two

        ```
        code here
        ```

        </td>
        <td>plain</td>
        </tr>
        </table>

        Outside
        """)
        func block(_ text: String) -> NSTextTableBlock? {
            output.paragraphStyle(of: text)?.textBlocks.first as? NSTextTableBlock
        }
        let first = block("Bold")
        run.expect(first != nil, "the paragraph is in a cell: \(output.string.debugDescription)")
        run.expect(block("• one") === first && block("☑ two") === first && block("code here") === first,
                   "and so are the list, with its markers, and the code block")
        run.expect(output.font(of: "Bold")?.isBold == true, "the Markdown is styled")
        run.expect(output.attributes(of: "lit")?[.backgroundColor] != nil, "highlights work in cells")
        run.expect(output.attributes(of: "Other Note")?[.link] != nil, "and so do wiki links")
        run.expect(output.font(of: "code here")?.isFixedPitch == true, "code is in code type")
        run.expectEqual(block("plain")?.startingColumn, 1, "the next cell is beside it")
        run.expect(block("Outside") == nil, "and the note carries on after the table")
    }),

    ("HTML tables: indented markup, stray text, nesting, and no closing tag", { run, _ in
        // Indented four spaces after a blank line, a row reads to the parser as code.
        let indented = render("  <table>\n    <tr><td>a</td></tr>\n\n    <tr><td>b</td></tr>\n  </table>\n")
        let a = indented.paragraphStyle(of: "a")?.textBlocks.first as? NSTextTableBlock
        let b = indented.paragraphStyle(of: "b")?.textBlocks.first as? NSTextTableBlock
        run.expect(a != nil && b != nil && a?.table === b?.table, "the rows stay one table: \(indented.string.debugDescription)")
        run.expectEqual(b?.startingRow, 1, "in order")
        run.expect(!indented.string.contains("<tr>"), "no markup is shown as code")

        let stray = render("<table><caption>Title</caption>loose<tr><td>x</td></tr></table>")
        run.expect(stray.paragraphStyle(of: "loose")?.textBlocks.isEmpty == true, "text outside a cell is outside the table")
        run.expect(stray.string.range(of: "loose")!.lowerBound < stray.string.range(of: "x")!.lowerBound, "above it")
        run.expectEqual(stray.paragraphStyle(of: "Title")?.alignment, .center, "a caption is centered above it")

        let nested = render("<table><tr><td>outer<table><tr><td>in1</td><td>in2</td></tr></table></td></tr></table>")
        let outer = nested.paragraphStyle(of: "outer")?.textBlocks.first as? NSTextTableBlock
        run.expect(outer != nil && nested.paragraphStyle(of: "in1")?.textBlocks.first === outer,
                   "a nested table is shown inside its cell")
        run.expect(nested.string.contains("in1\u{2003}in2"), "as plain rows")
        run.expect(nested.attributes(of: "A table inside")?[NoteMarkdownRenderer.noticeKey] != nil, "with a notice")

        let unclosed = render("<table><tr><td>open\n\nlater paragraph")
        run.expect(unclosed.paragraphStyle(of: "later")?.textBlocks.first is NSTextTableBlock,
                   "a table never closed runs to the end of the note, as in a browser")

        let empty = render("<table></table>\n\n<table><tr></tr></table>\n\nText")
        run.expectEqual(empty.string.trimmingCharacters(in: .whitespacesAndNewlines), "Text", "empty tables show nothing")

        let huge = render("<table><tr><td colspan=\"99999\" rowspan=\"-4\">wide</td></tr></table>")
        let wide = huge.paragraphStyle(of: "wide")?.textBlocks.first as? NSTextTableBlock
        run.expect((wide?.table.numberOfColumns ?? 0) <= 100 && wide?.rowSpan == 1, "absurd spans are clamped")
    }),

    ("HTML tables: every shape lays out and draws without incident", { run, _ in
        let samples = [
            "<table><tr><td rowspan=0>all</td><td>a</td></tr><tr><td>b</td></tr><tr><td colspan=3>c</td></tr></table>",
            "<blockquote><table><tr><td>quoted</td></tr></table></blockquote>",
            "- item\n\n  <table><tr><td>in a list</td></tr></table>",
            "> <table><tr><td>in a quote</td></tr></table>",
            "| md | table |\n|---|---|\n| 1 | 2 |\n<table><tr><td>html after md</td></tr></table>",
            "<table><tr><td>\n\n| md | in cell |\n|---|---|\n| 1 | 2 |\n\n> quote in cell\n\n---\n\n# Heading\n\n</td></tr></table>",
            "<table><tr><th>h</th></tr><tr><td><img src=\"https://x/y.png\"> <video></video></td></tr></table>",
            "<table><tr><td><ul><li>x</li><li>y</li></ul><pre>pre\n  kept</pre><hr><h3>hd</h3></td></tr></table>",
            "<table><tr><td>a</td></tr><table><tr><td>second</td></tr></table>",
            "<td>no table</td><tr>no table</tr>"
        ]
        for sample in samples {
            let pane = NoteMarkdownPane(store: nil)
            pane.show(source: sample, notesFolder: nil)
            // One with an image renders in the background.
            var waited = 0
            while pane.textView.string.isEmpty, waited < 200 {
                try await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            pane.textView.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
            if let manager = unsafe pane.textView.layoutManager, let container = unsafe pane.textView.textContainer {
                manager.ensureLayout(for: container)
            }
            if let bitmap = pane.textView.bitmapImageRepForCachingDisplay(in: pane.textView.bounds) {
                pane.textView.cacheDisplay(in: pane.textView.bounds, to: bitmap)
            }
            run.expect(!pane.textView.string.isEmpty, "\(sample.debugDescription) renders")
        }
        let deep = render("<table><tr><td>\n\n- a\n  - b\n    - c\n\n</td></tr></table>")
        run.expect(deep.string.contains("\u{2003}\u{2003}• c"), "nested list items in a cell are indented")
    }),

    ("Images: shown from the notes folder, and flagged with the reason otherwise", { run, scratch in
        let folder = try scratch.folder("markdown-images")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("pics"), withIntermediateDirectories: true)
        let picture = NSImage(size: NSSize(width: 900, height: 300), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill(); return true
        }
        let png = NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try png.write(to: folder.appendingPathComponent("pics/wide one.png"))
        try folder.writing("fake.png", "this is not an image")

        let options = NoteMarkdownRenderer.Options(fontSize: 13, maxImageWidth: 300, notesFolder: folder)
        func rendered(_ markdown: String, _ options: NoteMarkdownRenderer.Options = options) -> NSAttributedString {
            NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(markdown), options: options)
        }
        func attachments(_ text: NSAttributedString) -> [NSTextAttachment] {
            var found: [NSTextAttachment] = []
            unsafe text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let attachment = value as? NSTextAttachment { found.append(attachment) }
            }
            return found
        }
        func notices(_ text: NSAttributedString) -> [String] {
            var found: [String] = []
            unsafe text.enumerateAttribute(NoteMarkdownRenderer.noticeKey, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let message = value as? String { found.append(message) }
            }
            return found
        }

        let shown = rendered("Before ![wide](pics/wide%20one.png) after, <img src=\"pics/wide one.png\" width=\"60\"> and ![](./pics/../pics/wide%20one.png)")
        let pictures = attachments(shown)
        run.expectEqual(pictures.count, 3, "Markdown and HTML images in the folder are both loaded")
        run.expectEqual(notices(shown), [], "with nothing flagged")
        run.expectEqual(pictures.first?.bounds.size, NSSize(width: 300, height: 100), "a wide image is scaled down to fit, in proportion")
        run.expectEqual(pictures.dropFirst().first?.bounds.size, NSSize(width: 60, height: 20), "an HTML width is honored")
        run.expect(shown.string.contains("Before ") && shown.string.contains(" after"), "the text around them is intact")

        let cases: [(markdown: String, expected: String)] = [
            ("![web](https://example.com/a.png)", "Image not shown: nvNotes does not load images from the web (“web”)"),
            ("![](data:image/png;base64,AAAA)", "Image not shown: embedded image data is not supported"),
            ("![gone](pics/missing.png)", "Image not shown: the file was not found (“gone”)"),
            ("![up](../outside.png)", "Image not shown: it is outside the notes folder, the only place nvNotes can read (“up”)"),
            ("![abs](/etc/hosts)", "Image not shown: it is outside the notes folder, the only place nvNotes can read (“abs”)"),
            ("![fake](fake.png)", "Image not shown: the file is not an image nvNotes can read (“fake”)"),
            ("<img alt=\"bare\">", "Image not shown: it names no file (“bare”)"),
        ]
        for example in cases {
            let output = rendered("Text \(example.markdown) text")
            run.expectEqual(notices(output), [example.expected], "\(example.markdown) is flagged with its reason")
            run.expectEqual(attachments(output).count, 0, "and nothing is drawn for it")
        }
        run.expectEqual(notices(rendered("![x](pics/wide%20one.png)", .init(fontSize: 13))),
                        ["Image not shown: the note's folder is not known (“x”)"], "with no folder, nothing can be loaded")

        // End to end through the view, off the main thread.
        let pane = NoteMarkdownPane(store: nil)
        pane.show(source: "![wide](pics/wide%20one.png)", notesFolder: folder)
        run.expect(pane.textView.string.isEmpty, "a note with an image is rendered in the background, not inline")
        var waited = 0
        while pane.textView.string.isEmpty, waited < 400 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        run.expectEqual(attachments(pane.textView.attributedString()).count, 1, "and its image arrives in the view")
    }),

    ("Markdown: headings can be linked to within the note", { run, _ in
        run.expectEqual(NoteMarkdownRenderer.anchor(forHeading: "Getting Started!"), "getting-started", "anchor form")
        run.expectEqual(NoteMarkdownRenderer.anchor(forHeading: "API v2.0 (beta)"), "api-v20-beta", "punctuation dropped")
        let output = render("# Top\n\n- ## In A List\n\nBody [jump](#in-a-list).\n")
        run.expectEqual(output.attributes(of: "Top")?[NoteMarkdownRenderer.anchorKey] as? String, "top", "a heading carries its anchor")
        run.expectEqual(output.attributes(of: "In A List")?[NoteMarkdownRenderer.anchorKey] as? String, "in-a-list",
                        "computed from the heading alone, not its list marker")
        run.expectEqual((output.attributes(of: "jump")?[.link] as? URL)?.fragment, "in-a-list", "and the link names it")
        run.expect(output.attributes(of: "Body")?[NoteMarkdownRenderer.anchorKey] == nil, "ordinary text is not an anchor")
    }),

    ("Markdown: awkward and malformed input renders without incident", { run, _ in
        let awkward = ["", " ", "\n\n\n", "#", "# ", "```", "```\nunclosed", "> ", "- ", "1. ", "|", "| a |\n|", "---",
                       "[broken](", "![](x.png)", "<div>\n<b>html", "**unclosed", "* * *", "\t\tcode?",
                       String(repeating: "> ", count: 60) + "deep",
                       String(repeating: "  ", count: 40) + "- deep item",
                       String(repeating: "| a ", count: 80) + "|\n" + String(repeating: "|---", count: 80) + "|\n"]
        for source in awkward {
            let output = render(source)
            run.expect(output.length >= 0, "rendered \(source.prefix(20).debugDescription)")
        }

        // Random recombinations of Markdown's own syntax. Every character that comes out
        // must be drawable: a font on all of it, and a paragraph style wherever a box is.
        var generator = SeededGenerator(seed: 99)
        let pieces = ["# ", "## ", "- ", "  - ", "1. ", "> ", "```\n", "|", " | ", "|---|", "*", "**", "_", "`",
                      "[", "](", ")", "![", "\n", "\n\n", "  \n", "word", " text ", "---\n", "<b>", "~~",
                      "[ ] ", "[x] ", "\\", "&amp;", "\u{1F600}", "caf\u{E9}",
                      "<b>", "</b>", "<div align=center>", "</div>", "<ul>", "<li>", "</ul>", "<pre>", "</pre>",
                      "<blockquote>", "</blockquote>", "<img src=x.png>", "![a](b.png)", "<br>", "<!--", "-->",
                      "<table>", "<td>", "<script>", "</script>", "<h3>", "</h3>", "<", ">", "</li>", "</ol>", "<hr>"]
        var unstyled = 0
        for _ in 0..<400 {
            let source = (0..<Int.random(in: 1...40, using: &generator))
                .map { _ in pieces.randomElement(using: &generator)! }.joined()
            let output = render(source)
            unsafe output.enumerateAttribute(.font, in: NSRange(location: 0, length: output.length)) { value, _, _ in
                if value == nil { unstyled += 1 }
            }
        }
        run.expectEqual(unstyled, 0, "every rendered character has a font")
    }),

    ("Images: a \"..\" path cannot reach outside the notes folder", { run, scratch in
        let folder = try scratch.folder("image-traversal")
        let outside = scratch.root.appendingPathComponent("outside.png")
        let picture = NSImage(size: NSSize(width: 4, height: 4))
        picture.lockFocus(); NSColor.red.set(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); picture.unlockFocus()
        guard let tiff = picture.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { run.fail("no PNG"); return }
        try png.write(to: outside)
        try png.write(to: folder.appendingPathComponent("inside.png"))

        let escape = folder.path(percentEncoded: false) + "/../outside.png"
        let options = NoteMarkdownRenderer.Options(fontSize: 13, notesFolder: folder)
        for markdown in ["![x](<\(escape)>)", "<img src=\"file://\(escape)\">"] {
            let rendered = NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse(markdown), options: options)
            run.expect(rendered.string.contains("outside the notes folder"),
                       "\(markdown) is refused, not loaded — got \(rendered.string.debugDescription)")
        }
        let inside = folder.path(percentEncoded: false) + "/sub/../inside.png"
        let rendered = NoteMarkdownRenderer.render(NoteMarkdownRenderer.parse("![x](<\(inside)>)"), options: options)
        run.expect(rendered.string.contains("\u{FFFC}"), "a \"..\" that stays inside still loads")
    }),

    ("Note: an edit that only changes normalization still reaches the body", { run, _ in
        let note = Note(record: NoteFileRecord(url: URL(fileURLWithPath: "/n/Accent.txt"), title: "Accent",
                                               body: "caf\u{E9}", modificationDate: .distantPast, fileSize: 5))
        note.updateBodyFromEditor("cafe\u{301}")
        run.expectEqual(Array(note.body.unicodeScalars), Array("cafe\u{301}".unicodeScalars),
                        "the decomposed spelling replaces the precomposed one")
    }),
]

// MARK: - Editor

@MainActor
let editorTests: [TestCase] = [

    ("Editor: a plain-text note has no view picker and no second view", { run, _ in
        let fixture = EditorFixture(text: "plain", markdown: false)
        run.expect(fixture.container.viewModeBar == nil, "no bar is installed")
        fixture.container.setViewMode(.markdown)
        run.expectEqual(fixture.container.viewMode, .text, "asking for the static view does nothing")
        run.expect(fixture.container.markdownPane == nil, "and builds nothing")
        run.expect(!fixture.container.scrollView.isHidden, "the editor stays on screen")
        run.expectEqual(fixture.container.scrollView.frame.height, fixture.container.bounds.height,
                        "and fills the pane, as before")
    }),

    ("Editor: a Markdown note opens as text and switches to a read-only rendering", { run, _ in
        let source = "# Title\n\nSome **bold** text.\n"
        let fixture = EditorFixture(text: source, markdown: true)
        let container = fixture.container

        guard let bar = container.viewModeBar else { run.fail("no view picker was installed"); return }
        run.expectEqual(container.viewMode, .text, "it opens showing its text")
        run.expectEqual(bar.mode, .text, "with the picker on \"View as Text\"")
        run.expect(!container.scrollView.isHidden, "the editor is visible")
        run.expectEqual(container.scrollView.frame.minY, bar.frame.maxY,
                        "the editor ends where the picker bar begins")
        run.expectEqual(bar.frame.height, NoteViewModeBar.preferredHeight, "the bar has its height")

        container.setViewMode(.markdown)
        container.layoutSubtreeIfNeeded()
        guard let pane = container.markdownPane else { run.fail("no static view was built"); return }
        run.expectEqual(bar.mode, .markdown, "the picker follows")
        run.expect(container.scrollView.isHidden, "the editor is hidden")
        run.expect(!pane.scrollView.isHidden, "the static view is shown")
        run.expectEqual(pane.scrollView.frame, container.scrollView.frame, "in exactly the editor's place")
        run.expect(!pane.textView.isEditable, "the static view cannot be edited")
        run.expect(pane.textView.isSelectable, "but its text can be selected and copied")
        run.expect(pane.textView.string.contains("Title") && !pane.textView.string.contains("#"),
                   "it shows the rendering, not the source")

        // The one thing that must never happen: the rendering reaching the note.
        run.expectEqual(fixture.textView.string, source, "the editor's text is untouched by the switch")
        pane.textView.insertText("typed into the static view", replacementRange: NSRange(location: 0, length: 0))
        run.expect(!pane.textView.string.contains("typed into"), "typing in the static view changes nothing")
        run.expectEqual(fixture.textView.string, source, "least of all the note")

        container.setViewMode(.text)
        run.expect(!container.scrollView.isHidden && pane.scrollView.isHidden, "switching back restores the editor")
        run.expect(fixture.textView.isEditable, "which is editable again")
        run.expectEqual(fixture.textView.string, source, "with the note exactly as it was")
    }),

    ("View menu: the item switches the open Markdown note, and the store says which view shows", { run, scratch in
        let folder = try scratch.folder("view-menu")
        _ = try folder.writing("Doc.md", "# Title\n")
        _ = try folder.writing("Other.md", "other\n")
        let store = await launchStore(over: folder)
        guard let note = store.allNotes.first(where: { $0.title == "Doc" }),
              let other = store.allNotes.first(where: { $0.title == "Other" }) else { run.fail("notes missing"); return }
        store.select(note)
        store.isShowingStaticMarkdown = true            // left over from a previous note
        let fixture = EditorFixture(text: note.body, markdown: true, store: store, note: note)
        let container = fixture.container
        run.expect(!store.isShowingStaticMarkdown, "a Markdown note opens as text, and the store says so")

        func chooseMenuItem() { NotificationCenter.default.post(name: .nvNotesToggleViewMode, object: nil) }
        chooseMenuItem()
        run.expectEqual(container.viewMode, .markdown, "the menu item switches to the static view")
        run.expectEqual(container.viewModeBar?.mode, .markdown, "the picker follows")
        run.expect(store.isShowingStaticMarkdown, "and the store reports it, for the item's title")
        chooseMenuItem()
        run.expectEqual(container.viewMode, .text, "the same item switches back")
        run.expect(!store.isShowingStaticMarkdown, "and the store follows")

        container.viewModeBar?.onModeChosen?(.markdown)
        run.expect(store.isShowingStaticMarkdown, "the picker keeps the store current too")

        // An editor whose note is no longer the selected one must not answer.
        store.select(other)
        chooseMenuItem()
        run.expectEqual(container.viewMode, .markdown, "an editor for a note that is no longer open ignores the item")
        await store.clearSourceFolder()
    }),

    ("Notices: each stands in a box of its own, with its text clear of the glyph", { run, _ in
        let rendered = NoteMarkdownRenderer.render(
            NoteMarkdownRenderer.parse("Before ![alt](https://example.com/a.png) after.\n\n- item <video>clip</video> end\n\n| a |\n|---|\n| <video>x</video> |\n"),
            options: NoteMarkdownRenderer.Options(fontSize: 13, fillCornerRadius: 5))
        let text = rendered.string as NSString
        var boxes: [(message: String, block: NoteMarkdownFillBlock?, hasFill: Bool)] = []
        unsafe rendered.enumerateAttribute(NoteMarkdownRenderer.noticeKey,
                                           in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
            guard let message = value as? String else { return }
            let style = unsafe rendered.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let paragraph = text.paragraphRange(for: range)
            // A boxed notice is alone in its paragraph.
            let alone = text.substring(with: paragraph).trimmingCharacters(in: .newlines) == message
            let block = style?.textBlocks.last as? NoteMarkdownFillBlock
            boxes.append((message, alone ? block : nil,
                          unsafe rendered.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil))
        }
        run.expectEqual(boxes.count, 3, "three things were left out, and three are flagged")
        guard boxes.count == 3 else { return }

        for box in boxes.prefix(2) {
            guard let block = box.block else { run.fail("\(box.message): not in a box of its own"); continue }
            run.expect(block.noticeGlyphPointSize > 0, "the box draws the warning glyph")
            run.expect(block.backgroundColor != nil && !box.hasFill, "the box is the fill; the text has none of its own")
            run.expect(block.width(for: .padding, edge: .minY) >= 3 && block.width(for: .padding, edge: .maxY) >= 3,
                       "the fill reaches past the text above and below")
            run.expect(block.width(for: .padding, edge: .minX) > block.noticeGlyphPointSize + NoteMarkdownFillBlock.noticeGlyphInset,
                       "every line of the text starts clear of the glyph's column")
        }
        run.expect(boxes[0].block !== boxes[1].block, "each notice has its own box")
        run.expect(text.contains("Before\n") && text.contains("\nafter."), "the sentence around a notice is kept, either side of it")
        run.expect(text.contains("item\n") && text.contains("clip end"), "an unrendered tag's own text is still shown")
        run.expect((rendered.paragraphStyle(of: "clip end")?.firstLineHeadIndent ?? 0) > 0,
                   "text after a notice in a list item stays under the item's text")
        run.expect(boxes[2].block == nil && boxes[2].hasFill, "in a table cell the notice is tinted in the line instead")

        // Drawn for real: the boxes, glyphs, and a table cell's inline notice.
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        unsafe view.textStorage?.setAttributedString(rendered)
        unsafe view.layoutManager?.ensureLayout(for: view.textContainer!)
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        run.expect(true, "notices draw without incident, wrapped over several lines")
    }),

    ("Editor: the static view follows edits and the keyboard follows the view", { run, _ in
        let fixture = EditorFixture(text: "first version", markdown: true)
        let container = fixture.container

        fixture.window.makeFirstResponder(fixture.textView)
        fixture.textView.setSelectedRange(NSRange(location: 5, length: 0))
        container.setViewMode(.markdown)
        guard let pane = container.markdownPane else { run.fail("no static view was built"); return }
        run.expect(fixture.window.firstResponder === pane.textView,
                   "the keyboard leaves the hidden editor for the static view")
        run.expect(pane.textView.string.contains("first version"), "the first rendering")

        container.setViewMode(.text)
        run.expect(fixture.window.firstResponder === fixture.textView, "and comes back with it")
        run.expectEqual(fixture.textView.selectedRange(), NSRange(location: 5, length: 0),
                        "to the insertion point it left")

        fixture.textView.string = "second version"
        container.setViewMode(.markdown)
        run.expect(pane.textView.string.contains("second version"), "an edit shows in the next rendering")

        // An external edit lands in the hidden editor; the rendering is told to follow.
        fixture.textView.string = "third version, from another app"
        container.refreshMarkdownIfShowing()
        run.expect(pane.textView.string.contains("third version"), "an external edit re-renders in place")
    }),

    ("Editor: a large Markdown note renders off the main thread and still arrives", { run, _ in
        let source = String(repeating: "## Section\n\nA paragraph with **bold** text and `code`.\n\n", count: 400)
        run.expect(source.utf8.count > Preferences.markdownSynchronousParseByteLimit, "the fixture is over the limit")
        let fixture = EditorFixture(text: source, markdown: true)
        fixture.container.setViewMode(.markdown)
        guard let pane = fixture.container.markdownPane else { run.fail("no static view was built"); return }

        var waited = 0
        while pane.textView.string.isEmpty, waited < 400 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        run.expect(pane.textView.string.contains("Section"), "the rendering appears once parsed")
        run.expectEqual(fixture.textView.string, source, "and the note is untouched")
    }),

    ("Editor: a background rendering arrives fully laid out, at the view's width, and can be replaced", { run, _ in
        let first = String(repeating: "## First\n\nA paragraph with **bold** text and a [link](https://example.com).\n\n", count: 600)
        let fixture = EditorFixture(text: first, markdown: true)
        let container = fixture.container
        container.setViewMode(.markdown)
        guard let pane = container.markdownPane else { run.fail("no static view was built"); return }
        @MainActor func waitFor(_ text: String) async throws {
            var waited = 0
            while !pane.textView.string.contains(text), waited < 600 {
                try await Task.sleep(for: .milliseconds(25))
                waited += 1
            }
        }
        try await waitFor("First")
        container.layoutSubtreeIfNeeded()
        guard let manager = unsafe pane.textView.layoutManager, let textContainer = unsafe pane.textView.textContainer,
              let storage = unsafe pane.textView.textStorage else { run.fail("the view has no text system"); return }
        run.expect(manager is NoteMarkdownLayoutManager, "the rendering's layout manager draws the fills")
        run.expectEqual(manager.firstUnlaidCharacterIndex(), storage.length, "it arrives laid out to the end")
        run.expectEqual(textContainer.size.width, pane.scrollView.contentSize.width - Preferences.bodyHorizontalInset * 2,
                        "for the width the view actually has, so nothing is redone")
        let used = manager.usedRect(for: textContainer)
        let expectedHeight = max(used.maxY + Preferences.bodyVerticalInset * 2, pane.scrollView.contentSize.height)
        run.expect(abs(pane.textView.frame.height - expectedHeight) < 0.01, "the view is as tall as its text")

        // An external edit renders again; the first rendering is let go of.
        fixture.textView.string = first.replacingOccurrences(of: "First", with: "Second")
        container.refreshMarkdownIfShowing()
        try await waitFor("Second")
        run.expect(pane.textView.string.contains("Second") && !pane.textView.string.contains("First"),
                   "the newer rendering replaces it")
        try await Task.sleep(for: .milliseconds(100))
        run.expect(unsafe pane.textView.textContainer != nil && pane.textView.string.contains("Second"),
                   "and stays, once the old one is freed")
        // The small, synchronous path writes into whichever text system the view now has.
        fixture.textView.string = "# Small\n"
        container.refreshMarkdownIfShowing()
        run.expect(pane.textView.string.contains("Small"), "a small note still renders at once afterward")
        run.expect(unsafe (pane.textView.layoutManager as? NoteMarkdownLayoutManager) != nil, "with the same drawing")
    }),

    ("Editor: a slow rendering brings up the spinner, which gives way to the rendering", { run, _ in
        let source = String(repeating: "## Section\n\nA paragraph with **bold** text and `code`.\n\n- a\n- b\n\n", count: 4000)
        let fixture = EditorFixture(text: source, markdown: true)
        let container = fixture.container
        fixture.window.makeFirstResponder(fixture.textView)
        container.setViewMode(.markdown)
        guard let pane = container.markdownPane else { run.fail("no static view was built"); return }
        run.expect(container.markdownLoadingView == nil, "no spinner at once: a quick render never shows one")

        try await Task.sleep(for: .seconds(NoteEditorContainer.markdownLoadingDelay
                                           + NoteEditorContainer.markdownLoadingFadeDuration + 0.15))
        guard pane.scrollView.isHidden else { run.fail("the rendering finished too fast to test the spinner"); return }
        run.expect(container.markdownLoadingView != nil, "a slow one does")
        run.expectEqual(container.markdownLoadingView?.alphaValue, 1, "faded fully in")
        run.expect(container.scrollView.isHidden, "and the editor beneath it is hidden once covered")
        run.expect(fixture.window.firstResponder === fixture.window, "taking the keyboard with it")

        var waited = 0
        while pane.scrollView.isHidden, waited < 600 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        run.expect(!pane.scrollView.isHidden, "the rendering arrives")
        run.expect(container.markdownLoadingView == nil, "and the spinner is dismissed")
        run.expect(fixture.window.firstResponder === pane.textView, "the keyboard goes to the rendering")
        try await Task.sleep(for: .seconds(NoteEditorContainer.markdownLoadingFadeDuration + 0.15))
        run.expect(!container.subviews.contains { $0 is NoteMarkdownLoadingView }, "and gone once faded out")
    }),

    ("Editor: switching back to text during the spinner restores the editor", { run, _ in
        let source = String(repeating: "## Section\n\nA paragraph with **bold** text and `code`.\n\n", count: 5000)
        let fixture = EditorFixture(text: source, markdown: true)
        let container = fixture.container
        container.setViewMode(.markdown)
        try await Task.sleep(for: .seconds(NoteEditorContainer.markdownLoadingDelay
                                           + NoteEditorContainer.markdownLoadingFadeDuration + 0.15))
        guard let pane = container.markdownPane, pane.scrollView.isHidden else {
            run.fail("the rendering finished too fast to test the spinner"); return
        }
        container.setViewMode(.text)
        run.expect(!container.scrollView.isHidden, "the editor is back at once")
        run.expect(container.markdownLoadingView == nil, "the spinner is dismissed")

        // The background render landing later must not bring the static view back.
        try await Task.sleep(for: .seconds(4))
        run.expect(pane.scrollView.isHidden, "the static view stays hidden")
        run.expect(!container.scrollView.isHidden, "and the editor stays up")
        run.expectEqual(fixture.textView.string, source, "with the note untouched")
    }),

    ("Editor: Find from the static view switches to text first, and opens after", { run, _ in
        let fixture = EditorFixture(text: "# Find me\n\nneedle in a haystack, needle again\n", markdown: true)
        let container = fixture.container
        container.setViewMode(.markdown)
        run.expect(!container.isFindBarVisible, "no find bar in the static view")

        var findStarted = false
        var modeWhenFindStarted: NoteViewMode?
        var editorHiddenWhenFindStarted: Bool?
        container.switchToTextView {
            findStarted = true
            modeWhenFindStarted = container.viewMode
            editorHiddenWhenFindStarted = container.scrollView.isHidden
            container.findController.show()
        }
        // What the request does before it returns: the views are swapped…
        run.expectEqual(container.viewMode, .text, "the switch to text is immediate")
        run.expect(!container.scrollView.isHidden, "the editor is already back on screen")
        // …and the find bar has NOT started — its slide is held for a later run-loop turn.
        run.expect(!findStarted, "the find bar is not opened in the same turn as the switch")
        run.expect(!container.isFindBarVisible, "so nothing is animating while the views swap")

        var waited = 0
        while !findStarted, waited < 200 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        run.expect(findStarted, "the find bar opens once the switch has been drawn")
        run.expectEqual(modeWhenFindStarted, .text, "by which time the editor is the view showing")
        run.expectEqual(editorHiddenWhenFindStarted, false, "and visible")
        run.expect(container.isFindBarVisible, "the find bar is open over the editor")

        // Going back to the static view takes the bar away again, since it cannot search it.
        container.setViewMode(.markdown)
        run.expect(!container.isFindBarVisible, "returning to the static view closes the find bar")
    }),

    ("Editor: a deferred Find is dropped if the view has changed back", { run, _ in
        let fixture = EditorFixture(text: "text", markdown: true)
        let container = fixture.container
        container.setViewMode(.markdown)
        var ran = false
        container.switchToTextView { ran = true }
        container.setViewMode(.markdown)          // the person changes their mind at once
        try await Task.sleep(for: .milliseconds(150))
        run.expect(!ran, "the pending action does not fire against the static view")
    }),

    ("Picker bar: full width, equal segments, same height as the status bar", { run, _ in
        let fixture = EditorFixture(text: "# x", markdown: true)
        guard let bar = fixture.container.viewModeBar,
              let control = bar.subviews.compactMap({ $0 as? NSSegmentedControl }).first else {
            run.fail("no picker bar"); return
        }
        run.expectEqual(NoteViewModeBar.preferredHeight,
                        Preferences.statusBarHeight + Preferences.statusBarDividerHeight,
                        "the picker bar is exactly as tall as the sidebar's status bar")
        run.expectEqual(bar.frame.width, fixture.container.bounds.width, "the bar spans the pane")

        let drawn = control.alignmentRect(forFrame: control.frame)
        run.expectEqual(drawn.minX, Preferences.viewModeBarHorizontalInset, "the picker starts at the inset")
        run.expectEqual(bar.bounds.width - drawn.maxX, Preferences.viewModeBarHorizontalInset, "and ends at it")
        run.expectEqual(control.segmentDistribution, .fillEqually, "its segments share the width equally")
        run.expectEqual(control.segmentCount, 2, "there are two")
        // Unflipped view: minY is the gap below; the rule takes 1pt off the gap above.
        let below = drawn.minY
        let above = bar.bounds.height - Preferences.statusBarDividerHeight - drawn.maxY
        run.expect(above >= 2 && below >= above, "there is space above (\(above)) and at least as much below (\(below))")
    }),

    ("Row badge: shown per the preference, without moving anything else in the row", { run, _ in
        @MainActor func note(_ title: String, _ fileExtension: String) -> Note {
            Note(record: NoteFileRecord(url: URL(fileURLWithPath: "/n/\(title).\(fileExtension)"),
                                        title: title, body: "preview", modificationDate: .distantPast, fileSize: 7))
        }
        let markdown = note("A long title that has to truncate somewhere before the timestamp", "md")
        let plain = note("Plain", "TXT")

        run.expect(NoteBadgeVisibility.all.shows(.text) && NoteBadgeVisibility.all.shows(.markdown), "all: both")
        run.expect(NoteBadgeVisibility.textOnly.shows(.text) && !NoteBadgeVisibility.textOnly.shows(.markdown), "text only")
        run.expect(!NoteBadgeVisibility.markdownOnly.shows(.text) && NoteBadgeVisibility.markdownOnly.shows(.markdown), "Markdown only")
        run.expect(!NoteBadgeVisibility.off.shows(.text) && !NoteBadgeVisibility.off.shows(.markdown), "off: neither")
        run.expect(!UserDefaults.standard.bool(forKey: Preferences.showNoteBadgesKey),
                   "badges are off by default")
        run.expectEqual(NoteBadgeVisibility(rawValue: UserDefaults.standard.string(forKey: Preferences.noteBadgeVisibilityKey) ?? ""),
                        .markdownOnly, "and, once on, show on Markdown notes only")
        run.expectEqual(NoteBadgeVisibility.menuChoices, [.markdownOnly, .textOnly, .all],
                        "the menu offers no \"no notes\" choice")
        run.expectEqual(NoteBadgeVisibility.all.effective(showing: false), .off, "unchecked: no badges")
        run.expectEqual(NoteBadgeVisibility.textOnly.effective(showing: true), .textOnly, "checked: the choice")
        run.expectEqual(NoteBadgeVisibility.off.effective(showing: true), .markdownOnly,
                        "a leftover \"none\" reads as the default when checked")
        run.expectEqual(NoteRowBadgeView.Kind.text.label, ".txt", "text label")
        run.expectEqual(NoteRowBadgeView.Kind.markdown.label, ".md", "Markdown label")

        let cell = NoteRowCell(frame: NSRect(x: 0, y: 0, width: 322, height: Preferences.rowHeight))
        guard let badge = cell.subviews.compactMap({ $0 as? NoteRowBadgeView }).first else {
            run.fail("the row has no badge view"); return
        }
        let labels = cell.subviews.compactMap { $0 as? NSTextField }      // title, date, preview
        @MainActor func frames() -> [NSRect] { cell.layoutSubtreeIfNeeded(); return labels.map { $0.frame } }

        cell.configure(note: markdown, badges: .off)
        let without = frames()
        run.expect(badge.isHidden, "no badge when the preference is off")

        cell.applyBadge(for: markdown, badges: .all)
        let with = frames()
        let markdownBadgeFrame = badge.frame
        // The badge as drawn: the view is larger than its fill, by the room its shadow needs.
        let fill = badge.alignmentRect(forFrame: badge.frame)
        run.expect(badge.frame.width > fill.width && badge.frame.minY < fill.minY,
                   "the view leaves room around the fill for its shadow")
        run.expect(!badge.isHidden, "a badge when it is on, applied in place")
        run.expectEqual(badge.kind, .markdown, "saying .md for a Markdown note")
        run.expectEqual(with[0], without[0], "the title does not move or narrow")
        run.expectEqual(with[1], without[1], "nor the timestamp")
        run.expectEqual(with[2].origin, without[2].origin, "the preview keeps its origin")
        run.expectEqual(with[2].height, without[2].height, "and its height")
        run.expect(with[2].width < without[2].width, "and gives up a little width")
        run.expect(with[2].maxX <= fill.minX, "ending short of the badge")
        run.expect(fill.maxY <= with[1].minY, "the badge is below the timestamp")
        run.expect(abs(fill.midY - with[2].midY) <= 0.5, "centered on the preview's two lines")
        run.expectEqual(fill.maxX, 322 - Preferences.rowHorizontalPadding, "flush with the row's right margin")

        cell.applyBadge(for: markdown, badges: .textOnly)
        run.expect(badge.isHidden, "a Markdown note loses its badge under \"text only\"")
        run.expectEqual(frames()[2], without[2], "and the preview gets its width back")

        cell.configure(note: plain, badges: .textOnly)
        let plainFrames = frames()
        run.expect(!badge.isHidden && badge.kind == .text, "a .TXT note is badged .txt")
        run.expectEqual(badge.frame, markdownBadgeFrame, "in exactly the place and size the .md badge had")
        run.expectEqual(plainFrames[2].width, with[2].width, "so the preview is the same width either way")
    }),

    ("Bottom bars: content sits one point above center", { run, _ in
        let fixture = EditorFixture(text: "# x", markdown: true)
        guard let bar = fixture.container.viewModeBar,
              let control = bar.subviews.compactMap({ $0 as? NSSegmentedControl }).first else {
            run.fail("no picker bar"); return
        }
        let drawn = control.alignmentRect(forFrame: control.frame)
        let below = drawn.minY
        let above = bar.bounds.height - Preferences.statusBarDividerHeight - drawn.maxY
        run.expectEqual(Preferences.bottomBarContentLift, 1, "the lift is one point")
        run.expect(abs((below - above) - 2 * Preferences.bottomBarContentLift) <= 0.5,
                   "the picker has two points more beneath it (\(below)) than above it (\(above))")
    }),

    ("Find: matches never overlap, and modes mean what they say", { run, _ in
        func count(_ query: String, in text: String, ignoreCase: Bool = true,
                   mode: NoteFindMatchMode = .contains) -> Int {
            NoteFindEngine.matches(of: query, in: text as NSString, ignoreCase: ignoreCase, mode: mode).count
        }
        run.expectEqual(count("aa", in: "aaaaa"), 2, "overlapping candidates are counted once")
        run.expectEqual(count("Needle", in: "needle NEEDLE Needle"), 3, "case is ignored when asked")
        run.expectEqual(count("Needle", in: "needle NEEDLE Needle", ignoreCase: false), 1, "and respected otherwise")
        run.expectEqual(count("note", in: "note notes footnote", mode: .wholeWords), 1, "whole words only")
        run.expectEqual(count("note", in: "note notes footnote", mode: .beginsWith), 2, "word beginnings")
        run.expectEqual(count("", in: "anything"), 0, "an empty query matches nothing")
    }),
]
