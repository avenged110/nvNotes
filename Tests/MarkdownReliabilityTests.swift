// MARK: - MarkdownReliabilityTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The static view's selection across re-renderings, link navigation against the search,
// cancelling renderings, images decoded for the size they are drawn at, the style cache,
// and heading anchors as GitHub makes them.

import AppKit
import ImageIO
import Synchronization
import UniformTypeIdentifiers
@testable import nvNotes

// MARK: - Helpers

/// A static view in a window that is never shown, wide enough to lay text out.
@MainActor
private func makePane(store: NoteStore? = nil) -> (pane: NoteMarkdownPane, window: NSWindow) {
    let pane = NoteMarkdownPane(store: store)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView!.addSubview(pane.scrollView)
    pane.scrollView.frame = window.contentView!.bounds
    return (pane, window)
}

/// Shows `source` and waits for it to be in the view. False if it never arrived.
@MainActor
private func show(_ source: String, in pane: NoteMarkdownPane, folder: URL? = nil) async throws -> Bool {
    var ready = false
    pane.show(source: source, notesFolder: folder) { ready = true }
    var waited = 0
    while !ready, waited < 1200 {
        try await Task.sleep(for: .milliseconds(10))
        waited += 1
    }
    return ready
}

/// Clicks the link on the first occurrence of `shown` in the static view.
@MainActor
private func click(_ shown: String, in pane: NoteMarkdownPane) -> Bool {
    let index = (pane.textView.string as NSString).range(of: shown).location
    guard index != NSNotFound,
          let link = unsafe pane.textView.textStorage?.attribute(.link, at: index, effectiveRange: nil)
    else { return false }
    _ = pane.textView(pane.textView, clickedOnLink: link, at: index)
    return true
}

private func attachments(_ text: NSAttributedString) -> [NSTextAttachment] {
    var found: [NSTextAttachment] = []
    unsafe text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
        if let attachment = value as? NSTextAttachment { found.append(attachment) }
    }
    return found
}

/// Writes a `width` × `height` bitmap of `type` with the given image properties.
private func writeBitmap(to url: URL, width: Int, height: Int, type: UTType, properties: [CFString: Any] = [:]) {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    CGImageDestinationFinalize(destination)
}

/// A note well past the size that is rendered in the background, and cut into pieces.
private func largeNote(paragraphs: Int, word: String = "Section") -> String {
    String(repeating: "## \(word)\n\nA paragraph with **bold**, *slanted*, `code` and a [link](https://example.com).\n\n",
           count: paragraphs)
}

/// A finished rendering handed to another thread, which only reads it.
private struct StyledText: @unchecked Sendable {
    let text: NSAttributedString
}

// MARK: - Tests

@MainActor
let markdownReliabilityTests: [TestCase] = [

    ("Static view: a shorter re-rendering leaves no selection past its end", { run, _ in
        let (pane, window) = makePane()
        let long = largeNote(paragraphs: 300)
        guard try await show(long, in: pane) else { run.fail("the first rendering never arrived"); return }
        window.makeFirstResponder(pane.textView)
        let longLength = (pane.textView.string as NSString).length
        pane.textView.setSelectedRange(NSRange(location: longLength - 5, length: 3))

        // Still over the background threshold, but a fraction of the length.
        guard try await show(String(long.prefix(9000)), in: pane) else { run.fail("the second never arrived"); return }
        let length = (pane.textView.string as NSString).length
        let selection = pane.textView.selectedRange()
        run.expect(length < longLength - 5, "the fixture is shorter than where the selection was")
        run.expect(NSMaxRange(selection) <= length, "the selection is within the text: \(selection) of \(length)")
        // Both raised a range exception before, with the selection left past the end.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("nvNotesTests.selection"))
        defer { pasteboard.releaseGlobally() }
        _ = pane.textView.writeSelection(to: pasteboard, type: .string)
        _ = pane.textView.validRequestor(forSendType: .string, returnType: nil)
        run.expect(true, "copying and the Services check run without incident")

        // The same from a long rendering to one made at once, and to the size notice.
        for (source, name) in [("# Short\n", "a small note"),
                               (String(repeating: "x", count: Preferences.markdownRenderByteLimit + 1), "the size notice")] {
            guard try await show(long, in: pane) else { run.fail("the long rendering never arrived"); return }
            let end = (pane.textView.string as NSString).length
            pane.textView.setSelectedRange(NSRange(location: end - 5, length: 3))
            guard try await show(source, in: pane) else { run.fail("\(name) never arrived"); return }
            let shown = (pane.textView.string as NSString).length
            run.expect(NSMaxRange(pane.textView.selectedRange()) <= shown, "\(name): the selection is within the text")
            _ = pane.textView.writeSelection(to: pasteboard, type: .string)
            _ = pane.textView.validRequestor(forSendType: .string, returnType: nil)
        }
        pane.cancel()
    }),

    ("Static view: links open notes in the list, and a missing one is only searched for", { run, scratch in
        let folder = try scratch.folder("link-navigation")
        try folder.writing("Home.md", "See [[Meeting]], [[Trip]], and the [file link](Trip.md).\n")
        try folder.writing("Meeting notes.md", "minutes\n")
        try folder.writing("Trip.md", "plan\n")
        try folder.writing("Zebra.md", "stripes\n")
        let store = await launchStore(over: folder)
        guard let home = store.allNotes.first(where: { $0.title == "Home" }),
              let trip = store.allNotes.first(where: { $0.title == "Trip" }) else { run.fail("notes missing"); return }
        let (pane, _) = makePane(store: store)
        pane.show(source: home.body, notesFolder: folder)

        // A missing note whose title begins another's.
        store.select(home)
        run.expect(click("Meeting", in: pane), "the Meeting link is there")
        run.expectEqual(store.searchText, "Meeting", "the missing title is searched for")
        run.expect(store.selectedNote == nil,
                   "and nothing is opened — not \(store.selectedNote?.title ?? "")")

        // A note the search hides, by wiki link and by file name.
        for shown in ["Trip", "file link"] {
            store.searchText = "Hom"
            store.select(home)
            run.expect(!store.filteredNotes.contains { $0 === trip }, "the search hides Trip")
            run.expect(click(shown, in: pane), "the \(shown) link is there")
            run.expect(store.selectedNote === trip, "\(shown): the note opens")
            run.expectEqual(store.searchText, "", "\(shown): the search that hid it is cleared")
            run.expect(store.filteredNotes.contains { $0 === trip }, "\(shown): so it is listed, and selected there")
        }

        // A note the search lists: the search stays.
        store.searchText = "Trip"
        store.select(home)
        run.expect(store.filteredNotes.contains { $0 === trip } && store.filteredNotes.contains { $0 === home },
                   "the search lists both notes")
        _ = click("Trip", in: pane)
        run.expect(store.selectedNote === trip, "the note opens")
        run.expectEqual(store.searchText, "Trip", "and the search that lists it is left alone")
        pane.cancel()
    }),

    ("Rendering: a cancelled render stops early and produces nothing", { run, _ in
        let options = NoteMarkdownRenderer.Options(fontSize: 13)
        let note = largeNote(paragraphs: 6000)   // about 600 KB, cut into pieces
        let already = NoteMarkdownRenderer.Cancellation()
        already.cancel()
        run.expect(NoteMarkdownRenderer.renderNote(note, options: options, cancellation: already) == nil,
                   "cancelled before it starts")

        @MainActor func timed(cancelAfter delay: Duration?) async -> (Bool, Duration) {
            let cancellation = NoteMarkdownRenderer.Cancellation()
            let clock = ContinuousClock()
            let start = clock.now
            if let delay {
                Task.detached { try? await Task.sleep(for: delay); cancellation.cancel() }
            }
            let finished = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning:
                        NoteMarkdownRenderer.renderNote(note, options: options, cancellation: cancellation) != nil)
                }
            }
            return (finished, clock.now - start)
        }
        let (completed, whole) = await timed(cancelAfter: nil)
        run.expect(completed, "uncancelled, it finishes")
        let (finished, cancelled) = await timed(cancelAfter: .milliseconds(30))
        run.expect(!finished, "cancelled partway, it produces nothing")
        run.expect(cancelled < whole / 2, "and stops early: \(cancelled) against \(whole)")

        // A note that cannot be cut is rendered whole, and still stops.
        let list = String(repeating: "- item with **bold** text\n", count: 30_000)
        let cancellation = NoteMarkdownRenderer.Cancellation()
        Task.detached { try? await Task.sleep(for: .milliseconds(30)); cancellation.cancel() }
        let listResult = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning:
                    NoteMarkdownRenderer.renderNote(list, options: options, cancellation: cancellation) == nil)
            }
        }
        run.expect(listResult, "an uncut note cancelled partway produces nothing")

        // Styling and layout, each cancelled a moment after it starts, give up long
        // before they would finish — not merely discarding the result at the end.
        @MainActor func stepTimes(_ step: @escaping @Sendable (NoteMarkdownRenderer.Cancellation) -> Bool)
            async -> (whole: Duration, cancelled: Duration, cancelledResult: Bool) {
            let clock = ContinuousClock()
            func time(_ cancellation: NoteMarkdownRenderer.Cancellation) async -> (Duration, Bool) {
                let start = clock.now
                let produced = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: step(cancellation)) }
                }
                return (clock.now - start, produced)
            }
            let (whole, _) = await time(NoteMarkdownRenderer.Cancellation())
            let lateCancel = NoteMarkdownRenderer.Cancellation()
            Task.detached { try? await Task.sleep(for: .milliseconds(5)); lateCancel.cancel() }
            let (cancelled, produced) = await time(lateCancel)
            return (whole, cancelled, produced)
        }
        let parsedList = NoteMarkdownRenderer.parse(list)
        let styling = await stepTimes { cancellation in
            NoteMarkdownRenderer.render(parsedList, options: options, cancellation: cancellation) != nil
        }
        run.expect(!styling.cancelledResult, "styling cancelled partway produces nothing")
        run.expect(styling.cancelled < styling.whole / 4,
                   "and stops early: \(styling.cancelled) against \(styling.whole)")
        let styled = StyledText(text: NoteMarkdownRenderer.renderNote(note, options: options))
        let layout = await stepTimes { cancellation in
            NoteMarkdownPane.layOut(styled.text, viewWidth: 600, cancellation: cancellation) != nil
        }
        run.expect(!layout.cancelledResult, "layout cancelled partway produces nothing")
        run.expect(layout.cancelled < layout.whole / 4, "and stops early: \(layout.cancelled) against \(layout.whole)")

        // Uncancelled, the result is what it always was.
        let fresh = NoteMarkdownRenderer.Cancellation()
        run.expectEqual(NoteMarkdownRenderer.renderNote(note, options: options, cancellation: fresh)?.string,
                        NoteMarkdownRenderer.renderNote(note, options: options).string,
                        "a render that is not cancelled is unchanged")
    }),

    ("Static view: a superseded or abandoned rendering never lands", { run, _ in
        let (pane, _) = makePane()
        var firstReady = 0
        pane.show(source: largeNote(paragraphs: 3000, word: "Older"), notesFolder: nil) { firstReady += 1 }
        // Small enough to render at once, replacing the one in flight.
        pane.show(source: "# Newer\n", notesFolder: nil)
        run.expect(pane.textView.string.contains("Newer"), "the newer text shows at once")
        run.expectEqual(firstReady, 1, "and whoever waited on the older is told the view is ready")
        try await Task.sleep(for: .seconds(2))
        run.expect(pane.textView.string.contains("Newer") && !pane.textView.string.contains("Older"),
                   "the older rendering never replaces it")

        // About 3 MB: many seconds to render in a test build, so a rendering that kept
        // running after it was cancelled would still be counted long after.
        let huge = largeNote(paragraphs: 30_000, word: "Gone")
        let clock = ContinuousClock()
        @MainActor func renderingsStop(within limit: Duration) async throws -> Bool {
            let start = clock.now
            while NoteMarkdownPane.activeRenderings.load(ordering: .relaxed) > 0 {
                guard clock.now - start < limit else { return false }
                try await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        guard try await renderingsStop(within: .seconds(30)) else { run.fail("an earlier rendering never ended"); return }

        // Closed while rendering: it stops, and nothing arrives.
        let (closed, _) = makePane()
        var closedReady = false
        closed.show(source: huge, notesFolder: nil) { closedReady = true }
        try await Task.sleep(for: .milliseconds(150))   // well under way
        run.expectEqual(NoteMarkdownPane.activeRenderings.load(ordering: .relaxed), 1, "the rendering is running")
        closed.cancel()
        let closedStopped = try await renderingsStop(within: .seconds(1))
        run.expect(closedStopped, "and stops once the view is closed")
        run.expect(!closedReady && closed.textView.string.isEmpty, "the abandoned one never lands")

        // Replaced while rendering: the older stops, and the newer arrives.
        let (next, _) = makePane()
        next.show(source: huge, notesFolder: nil)
        try await Task.sleep(for: .milliseconds(150))
        let start = clock.now
        let replaced = try await show(largeNote(paragraphs: 100, word: "Latest"), in: next)
        run.expect(replaced && next.textView.string.contains("Latest") && !next.textView.string.contains("Gone"),
                   "the newer text arrives, and the older never")
        run.expect(clock.now - start < .seconds(2), "without waiting for the older: \(clock.now - start)")
        let olderStopped = try await renderingsStop(within: .seconds(1))
        run.expect(olderStopped, "which stops")

        // A note that cannot be cut is parsed in one go, which cannot be interrupted;
        // rewritten faster than that, its abandoned parses must not pile up.
        let uncut = String(repeating: "- an item that keeps the note in one piece\n", count: 15_000)
        var most = 0
        for round in 0..<6 {
            next.show(source: uncut + "- round \(round)\n", notesFolder: nil)
            for _ in 0..<5 {
                most = max(most, NoteMarkdownPane.activeRenderings.load(ordering: .relaxed))
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        var lastArrived = false
        next.show(source: uncut + "- final round\n", notesFolder: nil) { lastArrived = true }
        while !lastArrived {
            most = max(most, NoteMarkdownPane.activeRenderings.load(ordering: .relaxed))
            try await Task.sleep(for: .milliseconds(10))
            guard clock.now - start < .seconds(60) else { break }
        }
        run.expect(lastArrived && next.textView.string.contains("final round"), "the latest rewrite is shown")
        run.expect(most <= 2, "with at most two renderings running at once: \(most)")
        let rewritesStopped = try await renderingsStop(within: .seconds(5))
        run.expect(rewritesStopped, "and none left running")
        next.cancel()
    }),

    ("Static view: unchanged text is recognized without comparing it, and changed text is not missed", { run, _ in
        let (pane, _) = makePane()
        let note = largeNote(paragraphs: 200)   // rendered in the background
        var ready = false
        pane.show(source: note, notesFolder: nil, revision: 1) { ready = true }
        while !ready { try await Task.sleep(for: .milliseconds(10)) }
        let storage = unsafe pane.textView.textStorage

        // The same text again, by revision and by content: ready at once, nothing redone.
        for (revision, label) in [(1, "the same revision"), (2, "a new revision with the same text")] {
            var again = false
            pane.show(source: String(note.utf16), notesFolder: nil, revision: revision) { again = true }
            run.expect(again, "\(label): ready at once")
            run.expect(unsafe pane.textView.textStorage === storage, "\(label): not rendered again")
        }
        // Different text under a new revision is rendered, even at the same length.
        let sameLength = String(note.dropLast(5)) + "Zzzz\n"
        run.expectEqual(sameLength.utf16.count, note.utf16.count, "the fixture keeps the length")
        guard try await show(sameLength, in: pane) else { run.fail("never rendered"); return }
        run.expect(pane.textView.string.contains("Zzzz"), "a change at the very end is rendered")
        pane.cancel()

        // The editor counts every change to its characters, and nothing else.
        let textView = NoteTextView(usingTextLayoutManager: false)
        let scrollView = NSScrollView()
        scrollView.documentView = textView
        let container = NoteEditorContainer(scrollView: scrollView, textView: textView)
        container.installViewModeBar(store: nil)
        var revision = container.markdownTextRevision
        textView.string = "first"
        run.expect(container.markdownTextRevision != revision, "replacing the text counts")
        revision = container.markdownTextRevision
        textView.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        run.expect(container.markdownTextRevision != revision, "typing counts")
        revision = container.markdownTextRevision
        unsafe textView.textStorage?.addAttribute(.link, value: URL(string: "https://example.com")!,
                                                  range: NSRange(location: 0, length: 3))
        unsafe textView.textStorage?.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 3))
        run.expectEqual(container.markdownTextRevision, revision, "styling alone, as link scanning does, does not")
    }),

    ("Images: decoded for the size they are drawn at, sized as before", { run, scratch in
        let folder = try scratch.folder("image-decoding")
        writeBitmap(to: folder.appendingPathComponent("plain.png"), width: 400, height: 200, type: .png)
        writeBitmap(to: folder.appendingPathComponent("retina.png"), width: 400, height: 200, type: .png,
                    properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])
        writeBitmap(to: folder.appendingPathComponent("print.jpg"), width: 600, height: 300, type: .jpeg,
                    properties: [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300])
        writeBitmap(to: folder.appendingPathComponent("turned.jpg"), width: 400, height: 200, type: .jpeg,
                    properties: [kCGImagePropertyOrientation: 6])
        writeBitmap(to: folder.appendingPathComponent("turned-uneven.jpg"), width: 400, height: 200, type: .jpeg,
                    properties: [kCGImagePropertyOrientation: 6, kCGImagePropertyDPIWidth: 144,
                                 kCGImagePropertyDPIHeight: 72])
        writeBitmap(to: folder.appendingPathComponent("uneven.png"), width: 400, height: 200, type: .png,
                    properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 72])
        writeBitmap(to: folder.appendingPathComponent("still.gif"), width: 120, height: 60, type: .gif)
        writeBitmap(to: folder.appendingPathComponent("huge.png"), width: 4000, height: 2000, type: .png)
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let pdf = CGContext(folder.appendingPathComponent("vector.pdf") as CFURL, mediaBox: &box, nil)!
        pdf.beginPDFPage(nil); pdf.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); pdf.fill(box)
        pdf.endPDFPage(); pdf.closePDF()

        // Sized exactly as AppKit sizes them, where nothing limits the width.
        let roomy = NoteMarkdownRenderer.Options(fontSize: 13, maxImageWidth: 10_000, notesFolder: folder)
        for name in ["plain.png", "retina.png", "print.jpg", "turned.jpg", "turned-uneven.jpg", "uneven.png",
                     "still.gif", "huge.png", "vector.pdf"] {
            guard let expected = NSImage(contentsOf: folder.appendingPathComponent(name))?.size else {
                run.fail("\(name) did not load in AppKit"); continue
            }
            let rendered = NoteMarkdownRenderer.renderNote("![](\(name))", options: roomy)
            let shown = attachments(rendered).first
            run.expectEqual(shown?.bounds.size,
                            NSSize(width: expected.width.rounded(), height: expected.height.rounded()),
                            "\(name) keeps its size")
        }

        // Scaled down: decoded to the pixels a Retina display needs, not the file's own.
        let narrow = NoteMarkdownRenderer.Options(fontSize: 13, maxImageWidth: 300, notesFolder: folder)
        let rendered = NoteMarkdownRenderer.renderNote("![](huge.png) and again ![](huge.png)", options: narrow)
        let pictures = attachments(rendered)
        run.expectEqual(pictures.count, 2, "both are shown")
        run.expectEqual(pictures.first?.bounds.size, NSSize(width: 300, height: 150), "scaled to fit")
        let pixels = pictures.first?.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        run.expectEqual(pixels.map { [$0.width, $0.height] }, [600, 300], "decoded at twice the drawn size")
        run.expect(pictures.count == 2 && pictures[0].image === pictures[1].image, "and decoded once for both")

        let vector = attachments(NoteMarkdownRenderer.renderNote("![](vector.pdf)", options: narrow)).first?.image
        run.expect(vector?.representations.contains { $0 is NSPDFImageRep } == true, "a PDF stays a vector drawing")

        // Turned: the decoded pixels are upright, as the bounds are.
        let turned = attachments(NoteMarkdownRenderer.renderNote("![](turned.jpg)", options: roomy)).first?.image?
            .cgImage(forProposedRect: nil, context: nil, hints: nil)
        run.expectEqual(turned.map { [$0.width, $0.height] }, [200, 400], "an EXIF-turned photo is decoded upright")
    }),

    ("Rendering: cached styles keep each run's own link", { run, _ in
        let rendered = NoteMarkdownRenderer.renderNote("[one](https://a.example) **b** [two](https://b.example) plain **c**\n",
                                                       options: .init(fontSize: 13))
        func attribute(_ key: NSAttributedString.Key, of text: String) -> Any? {
            let range = (rendered.string as NSString).range(of: text)
            return unsafe rendered.attribute(key, at: range.location, effectiveRange: nil)
        }
        run.expectEqual((attribute(.link, of: "one") as? URL)?.host(), "a.example", "the first link")
        run.expectEqual((attribute(.link, of: "two") as? URL)?.host(), "b.example", "the second, not the first again")
        run.expect(attribute(.link, of: "plain") == nil, "plain text after a link carries none")
        run.expect(attribute(.link, of: "c") == nil, "nor bold text after one")
        run.expect((attribute(.font, of: "b") as? NSFont) === (attribute(.font, of: "c") as? NSFont),
                   "the two bold runs share one font")
    }),

    ("Headings: anchors are made unique as GitHub makes them, and skip notices", { run, _ in
        var occurrences: [String: Int] = [:]
        let anchors = ["a", "a", "a-1", "a", "b"].map { NoteMarkdownRenderer.uniqueAnchor($0, among: &occurrences) }
        run.expectEqual(anchors, ["a", "a-1", "a-1-1", "a-2", "b"], "GitHub's numbering")

        // Side by side, the same heading twice is still two headings.
        let twins = NoteMarkdownRenderer.renderNote("# Dup\n# Dup\n", options: .init(fontSize: 13))
        var headings = 0
        unsafe twins.enumerateAttribute(NoteMarkdownRenderer.headingKey,
                                        in: NSRange(location: 0, length: twins.length)) { value, _, _ in
            if value != nil { headings += 1 }
        }
        run.expectEqual(headings, 2, "two headings are told apart")

        let noticed = NoteMarkdownRenderer.renderNote("# Title <span class=\"x\">y</span>\n", options: .init(fontSize: 13))
        let titleRange = (noticed.string as NSString).range(of: "Title")
        run.expectEqual(unsafe noticed.attribute(NoteMarkdownRenderer.anchorKey, at: titleRange.location,
                                                 effectiveRange: nil) as? String,
                        "title-y", "the anchor is the heading's words alone")
        var noticeAnchored = false
        unsafe noticed.enumerateAttribute(NoteMarkdownRenderer.noticeKey,
                                          in: NSRange(location: 0, length: noticed.length)) { value, range, _ in
            guard value != nil else { return }
            if unsafe noticed.attribute(NoteMarkdownRenderer.anchorKey, at: range.location, effectiveRange: nil) != nil {
                noticeAnchored = true
            }
        }
        run.expect(!noticeAnchored, "and the notice is not part of it")
    }),

    ("Static view: a link to a repeated heading scrolls to the right one", { run, _ in
        let (pane, _) = makePane()
        let filler = String(repeating: "Filler paragraph.\n\n", count: 150)
        let source = "[first](#dup) [second](#dup-1) [third](#dup-2) [none](#dup-3)\n\n# Dup\n\n" + filler
            + "# Dup\n\n" + filler + "# Dup\n\n" + filler
        guard try await show(source, in: pane) else { run.fail("never rendered"); return }
        guard let manager = unsafe pane.textView.layoutManager,
              let container = unsafe pane.textView.textContainer else { run.fail("no text system"); return }
        manager.ensureLayout(for: container)
        let text = pane.textView.string as NSString
        var headingRects: [NSRect] = []
        var search = NSRange(location: 0, length: text.length)
        while true {
            let found = text.range(of: "Dup\n", options: [], range: search)
            guard found.location != NSNotFound else { break }
            let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: found.location, length: 3),
                                            actualCharacterRange: nil)
            headingRects.append(manager.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: pane.textView.textContainerOrigin.x, dy: pane.textView.textContainerOrigin.y))
            search = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
        }
        run.expectEqual(headingRects.count, 3, "three headings")
        for (index, link) in ["first", "second", "third"].enumerated() where index < headingRects.count {
            pane.textView.scroll(NSPoint(x: 0, y: 0))
            run.expect(click(link, in: pane), "the \(link) link is there")
            let visible = pane.textView.visibleRect
            run.expect(visible.intersects(headingRects[index]), "\(link) scrolls to heading \(index + 1)")
            let others = headingRects.enumerated().filter { $0.offset != index && visible.intersects($0.element) }
            run.expect(others.isEmpty, "\(link) shows no other heading")
        }
        pane.textView.scroll(NSPoint(x: 0, y: 0))
        _ = click("none", in: pane)
        run.expectEqual(pane.textView.visibleRect.minY, 0, "an anchor no heading has goes nowhere")
        pane.cancel()
    }),

    ("Rendering: the notice glyph is made once per size", { run, _ in
        let first = NoteMarkdownFillBlock.noticeGlyph(pointSize: 11)
        run.expect(first != nil, "there is a glyph")
        run.expect(first === NoteMarkdownFillBlock.noticeGlyph(pointSize: 11), "and the same one is handed out again")
        run.expect(first !== NoteMarkdownFillBlock.noticeGlyph(pointSize: 14), "another size is another glyph")
    }),
]

// MARK: - Undo

/// A ⌘Z or ⇧⌘Z key press in `window`.
@MainActor
private func undoKey(shift: Bool = false, in window: NSWindow, modifiers extra: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero,
                     modifierFlags: (shift ? NSEvent.ModifierFlags([.command, .shift]) : .command).union(extra),
                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                     characters: shift ? "Z" : "z", charactersIgnoringModifiers: shift ? "Z" : "z",
                     isARepeat: false, keyCode: 6)!
}

@MainActor
let markdownUndoTests: [TestCase] = [

    ("Undo: nothing in the static view can undo the hidden editor's edits", { run, _ in
        // Built as `NoteEditorRepresentable.makeNSView` builds it, with its delegate.
        let coordinator = NoteEditorRepresentable.Coordinator()
        let textView = NoteTextView(usingTextLayoutManager: false)
        textView.delegate = coordinator
        textView.isRichText = false
        textView.isEditable = true
        textView.allowsUndo = true
        textView.string = "# Title\n\nBody\n"
        let scrollView = NSScrollView()
        scrollView.documentView = textView
        let container = NoteEditorContainer(scrollView: scrollView, textView: textView)
        container.installViewModeBar(store: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        window.makeFirstResponder(textView)

        run.expect(textView.undoManager === coordinator.editorUndoManager, "the editor keeps its own history")
        let history = coordinator.editorUndoManager
        // Grouped by hand, as no event loop runs here — in whichever manager the editor
        // really uses, so that if it were the window's, the undo below would find a
        // finished group there and the note would change.
        guard let typing = textView.undoManager else { run.fail("the editor has no undo"); return }
        typing.groupsByEvent = false
        typing.beginUndoGrouping()
        textView.insertText("TYPED", replacementRange: NSRange(location: 14, length: 0))
        typing.endUndoGrouping()
        run.expect(history.canUndo, "the typing is in it")
        run.expect(window.undoManager?.canUndo != true, "and not in the window's, which every other view answers with")
        let typed = textView.string

        container.setViewMode(.markdown)
        guard let pane = container.markdownPane else { run.fail("no static view"); return }
        run.expect(window.firstResponder === pane.textView, "the keyboard is in the static view")
        let undo = Selector(("undo:")), redo = Selector(("redo:"))
        for action in [undo, redo] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            run.expect(!pane.textView.validateUserInterfaceItem(item), "\(action) is disabled in the static view")
        }
        // Edit ▸ Undo goes to the first view along the chain that answers it, which is
        // the static view itself — and after it, the window.
        for responder in [pane.textView, nil] as [NSResponder?] {
            window.makeFirstResponder(responder)
            let start = window.firstResponder ?? window
            // Each checked on its own: a redo straight after an undo would put back what
            // the undo took.
            for action in [undo, redo] {
                _ = start.tryToPerform(action, with: nil)
                run.expectEqual(textView.string, typed, "\(action) from \(type(of: start)) leaves the note alone")
            }
        }
        run.expect(history.canUndo, "and the editor's history is still there")

        container.setViewMode(.text)
        window.makeFirstResponder(textView)
        _ = textView.tryToPerform(undo, with: nil)
        run.expectEqual(textView.string, "# Title\n\nBody\n", "back in the editor, Edit ▸ Undo still undoes its typing")
        _ = textView.tryToPerform(redo, with: nil)
        run.expectEqual(textView.string, typed, "and Redo redoes it")
    }),

    ("Undo: ⌘Z and ⇧⌘Z do nothing while the static view shows, except in a text field", { run, scratch in
        let folder = try scratch.folder("undo-keys")
        try folder.writing("Undo Keys Shown.md", "# Shown\n")
        try folder.writing("Undo Keys Gone.md", "undo keys gone\n")
        let store = await launchStore(over: folder)
        guard let shown = store.allNotes.first(where: { $0.title == "Undo Keys Shown" }),
              let gone = store.allNotes.first(where: { $0.title == "Undo Keys Gone" })
        else { run.fail("notes not loaded"); return }

        // The deletion is recorded in the window's undo manager, as in the app.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        guard let manager = window.undoManager else { run.fail("no window undo manager"); return }
        manager.groupsByEvent = false
        store.windowUndoManagerProvider = { manager }
        store.select(gone)
        manager.beginUndoGrouping()
        await store.delete(gone)
        manager.endUndoGrouping()
        run.expect(store.canUndoDeletion, "there is a deletion to restore")
        run.expectEqual(manager.undoActionName, NoteStore.deletionUndoActionName, "and it is the window's next undo")
        @MainActor func response(shift: Bool = false, _ extra: NSEvent.ModifierFlags = [],
                                 in target: NSWindow? = nil) -> AppDelegate.UndoKeyResponse {
            let target = target ?? window
            return AppDelegate.undoKeyResponse(to: undoKey(shift: shift, in: target, modifiers: extra),
                                               in: target, store: store)
        }
        // A window whose undo manager has nothing, where ⌘Z falls to restoring deletions.
        let emptyWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        emptyWindow.isReleasedWhenClosed = false

        store.select(shown)
        store.isShowingStaticMarkdown = true
        run.expectEqual(response(), .swallow, "⌘Z restores nothing in the static view")
        run.expectEqual(response(shift: true), .swallow, "and ⇧⌘Z does nothing either")
        run.expectEqual(response(in: emptyWindow), .swallow, "not even by the store's own restoring")
        run.expectEqual(response(.option), .pass, "another chord is not touched")

        // A text field being typed in keeps its own ⌘Z — short of the deletion.
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 22))
        window.contentView!.addSubview(field)
        window.makeFirstResponder(field)
        guard let fieldEditor = window.firstResponder as? NSTextView, fieldEditor.isFieldEditor else {
            run.fail("the field is not being edited"); return
        }
        run.expectEqual(response(), .swallow,
                        "in a field with nothing typed, ⌘Z does not pass on to the window's deletion")
        fieldEditor.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
        run.expectEqual(response(), .pass, "with typing in the field, ⌘Z there undoes it")
        _ = fieldEditor.tryToPerform(Selector(("undo:")), with: nil)
        run.expectEqual(field.stringValue, "", "(and the typing is what Edit ▸ Undo undoes)")
        run.expect(store.canUndoDeletion, "(not the deletion)")
        run.expectEqual(response(shift: true), .pass, "⇧⌘Z there redoes it")
        run.expectEqual(response(), .swallow, "and with the field's history spent, ⌘Z is taken again")

        // The search field keeps its typing in the window's undo manager itself.
        let search = NoteSearchField(frame: NSRect(x: 10, y: 40, width: 200, height: 22))
        window.contentView!.addSubview(search)
        window.makeFirstResponder(search)
        guard let searchEditor = window.firstResponder as? NSTextView, searchEditor.isFieldEditor else {
            run.fail("the search field is not being edited"); return
        }
        run.expectEqual(response(), .swallow, "in the search field, the deletion is not restored either")
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: search) { _ in }
        manager.setActionName("Typing")
        manager.endUndoGrouping()
        run.expectEqual(response(), .pass, "but its own typing, recorded in the window, is undone")
        window.makeFirstResponder(nil)
        run.expectEqual(response(), .swallow, "and the same typing is not undone from outside the field")
        manager.undo()      // the stand-in typing; the deletion is next again

        store.isShowingStaticMarkdown = false
        run.expectEqual(response(in: emptyWindow), .restoreDeletion,
                        "in the text view, ⌘Z restores the deletion as before")
        run.expectEqual(response(), .pass, "left to Edit ▸ Undo Delete while the window still holds it")
        run.expectEqual(response(shift: true, in: emptyWindow), .pass, "and ⇧⌘Z is left to the menu")

        // The flag outlives the note it was set for; closing that note ends it.
        store.isShowingStaticMarkdown = true
        store.select(nil)
        run.expectEqual(response(in: emptyWindow), .restoreDeletion, "with the note closed, ⌘Z restores again")

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        run.expectEqual(AppDelegate.undoKeyResponse(to: undoKey(in: panel), in: panel, store: store), .pass,
                        "an alert's ⌘Z is its own")

        let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                 appropriateFor: folder, create: false)
        if let trashed = trash?.appendingPathComponent("Undo Keys Gone.md"),
           (try? String(contentsOf: trashed, encoding: .utf8)) == "undo keys gone\n" {
            try? FileManager.default.removeItem(at: trashed)
        }
        await store.clearSourceFolder()
    }),
]

@MainActor
let deletionUndoTests: [TestCase] = [
    ("Undo: a deletion restored from the editor leaves no dead ⌘Z in the window", { run, scratch in
        let folder = try scratch.folder("undo-stale-deletion")
        try folder.writing("Stale First.txt", "stale first\n")
        try folder.writing("Stale Second.txt", "stale second\n")
        let store = await launchStore(over: folder)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        guard let manager = window.undoManager else { run.fail("no window undo manager"); return }
        manager.groupsByEvent = false
        store.windowUndoManagerProvider = { manager }

        for title in ["Stale First", "Stale Second"] {
            guard let note = store.allNotes.first(where: { $0.title == title }) else {
                run.fail("\(title) not loaded"); return
            }
            store.select(note)
            manager.beginUndoGrouping()
            await store.delete(note)
            manager.endUndoGrouping()
        }
        run.expectEqual(folder.visibleEntryNames, [], "both are in the Trash")

        // ⌘Z in an editor: the store restores the latest, leaving its window action behind.
        await store.undoLastDeletion()
        run.expectEqual(folder.visibleEntryNames, ["Stale Second.txt"], "the latest comes back first")

        // ⌘Z from the list then runs that action, which restores the next one.
        manager.undo()
        var waited = 0
        while folder.visibleEntryNames.count < 2, waited < 300 {
            try await Task.sleep(for: .milliseconds(10)); waited += 1
        }
        run.expectEqual(folder.visibleEntryNames, ["Stale First.txt", "Stale Second.txt"],
                        "the window's leftover action restores the other deletion, not nothing")
        run.expect(!store.canUndoDeletion, "and nothing is left to restore")

        // Should the test fail, whatever it left in the Trash is taken out again.
        let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                 appropriateFor: folder, create: false)
        for (name, text) in [("Stale First.txt", "stale first\n"), ("Stale Second.txt", "stale second\n")] {
            if let trashed = trash?.appendingPathComponent(name),
               (try? String(contentsOf: trashed, encoding: .utf8)) == text {
                try? FileManager.default.removeItem(at: trashed)
            }
        }
        await store.clearSourceFolder()
    }),
]
