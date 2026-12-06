// MARK: - MarkdownView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The two views of a Markdown note, and the bar beneath it that chooses between them.
//
// A `.md` note opens exactly as a `.txt` note does: in the editor, as the plain text it
// is on disk. Beneath it sits a two-segment control — "View as Text" and "View as Markdown
// (Static)". The second swaps the editor for a rendered, read-only view of the same
// text; the first swaps back. A `.txt` note gets none of this: no bar, no second view, and
// not one of the objects in this file is created for it.
//
// A second view, not a second mode of the editor
// ──────────────────────────────────────────────
// The rendered text lives in its OWN text view, shown in the editor's place while the
// editor is hidden — not assigned into the editor's storage. The editor's storage is the
// note: every change to it is reported to the store and written to disk, its undo stack
// is the note's edit history, and the find bar reads it. Putting rendered text there
// would mean guarding each of those against it, and one missed guard writes the rendering
// over the file. Kept apart, the editor does not know the static view exists; it comes
// back with its insertion point, scroll position, and undo stack exactly as it left them.
//
// The static view is read-only by construction (`isEditable = false`), so editing means
// going back to "View as Text" — which is the stated behavior, not a limitation of it.
//
// Find
// ────
// The find bar searches the editor's text, so there is nothing for it to search here.
// A find command given in the static view switches to the editor FIRST and opens the bar
// after — see `NoteEditorContainer.switchToTextView(then:)` for why "after" is a run-loop
// turn later rather than the next line.
//
// Rendering — parsing, styling, loading images, and laying the result out — happens off
// the main thread for all but the smallest notes, which then appear in a few milliseconds
// whatever their size; see `NoteMarkdownPane.show(source:notesFolder:)`.
//
// The pieces: `NoteViewMode`, `NoteViewModeBar` (the control), `NoteMarkdownPane` (the
// static view and its rendering), and the `NoteEditorContainer` extension that swaps them.

import AppKit
import Synchronization

// MARK: - NoteViewMode

/// Which of a Markdown note's two views is showing. Always `.text` for any other note.
enum NoteViewMode: Int {
    case text
    case markdown
}

// MARK: - NoteViewModeBar

/// The bar beneath a Markdown note holding the "View as" control.
///
/// Chrome, painted like the find bar at the other end of the note: the window's own
/// background, with a 1pt rule on the edge that meets the body.
final class NoteViewModeBar: NSView {

    /// The person chose a segment. Not sent for a programmatic `mode` change.
    var onModeChosen: ((NoteViewMode) -> Void)?

    private let control = NSSegmentedControl(
        labels: ["View as Text", "View as Markdown (Static)"],
        trackingMode: .selectOne,
        target: nil,
        action: nil)

    /// The segment shown as selected.
    var mode: NoteViewMode {
        get { NoteViewMode(rawValue: control.selectedSegment) ?? .text }
        set { control.selectedSegment = newValue.rawValue }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        control.segmentStyle = .automatic
        // The two segments share the bar's width equally, whatever their labels measure.
        control.segmentDistribution = .fillEqually
        control.controlSize = .small
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        control.selectedSegment = NoteViewMode.text.rawValue
        control.target = self
        control.action = #selector(segmentChosen)
        control.setAccessibilityLabel("View note as")
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(control)

        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: Preferences.viewModeBarHorizontalInset),
            control.trailingAnchor.constraint(
                equalTo: trailingAnchor, constant: -Preferences.viewModeBarHorizontalInset),
            // Centered in the bar proper — the area below its top rule — and then lifted;
            // see `Preferences.bottomBarContentLift`.
            control.centerYAnchor.constraint(
                equalTo: centerYAnchor,
                constant: Preferences.statusBarDividerHeight / 2 - Preferences.bottomBarContentLift)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static var preferredHeight: CGFloat {
        Preferences.viewModeBarHeight + Preferences.statusBarDividerHeight
    }

    @objc private func segmentChosen() {
        onModeChosen?(mode)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        // The top edge, in this unflipped view's coordinates.
        NSRect(x: 0, y: bounds.height - Preferences.statusBarDividerHeight,
               width: bounds.width, height: Preferences.statusBarDividerHeight).fill()
    }

    override var isOpaque: Bool { true }
}

// MARK: - NoteMarkdownTextView

/// The static view's text view. A named type for the reason `NoteTextView` is one: the
/// search field finds the note body by class when the keyboard is sent there, and Escape
/// has to mean here what it means in the editor.
final class NoteMarkdownTextView: NSTextView {

    weak var store: NoteStore?
    /// The pane that owns this view. For File ▸ Print…, which reuses its rendering.
    weak var pane: NoteMarkdownPane?

    /// Escape closes the note, as it does from the editor — see
    /// `NoteTextView.cancelOperation`. There is never a find bar to close first: the bar
    /// is not available in this view.
    override func cancelOperation(_ sender: Any?) {
        store?.closeSelectedNoteAndFocusSearchField()
    }

    /// Edit ▸ Undo and Redo, disabled: the view is read-only, so it has nothing to undo.
    /// Answered here, where the menu looks first, so they never go on to the window —
    /// whose undo manager may hold something else entirely, such as a deleted note. ⌘Z
    /// and ⇧⌘Z do not get this far; see `AppDelegate.undoKeyResponse(to:in:store:)`.
    @objc func undo(_ sender: Any?) {}
    @objc func redo(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if Self.refusedActions.contains(item.action) { return false }
        return super.validateUserInterfaceItem(item)
    }

    private static let refusedActions: Set<Selector?> = [#selector(undo(_:)), #selector(redo(_:))]
}

// MARK: - NoteMarkdownLayoutManager

/// Draws the static view's inline fills — inline code, highlighted text, and notices —
/// with rounded corners.
///
/// A `.backgroundColor` attribute is filled by the layout manager as plain rectangles,
/// one per line fragment, and has no radius to set; this is the one hook where the fill
/// can be replaced. Code BLOCKS are rounded elsewhere — they are text blocks, which draw
/// themselves (`NoteMarkdownFillBlock`).
final class NoteMarkdownLayoutManager: NSLayoutManager {

    /// Where the text container sits in the text view — the view's `textContainerOrigin`,
    /// which is main-actor and so cannot be asked for from the fill callback below. Set
    /// by the pane, which also sets the inset it comes from.
    var containerOrigin: NSPoint = .zero

    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>,
                                          count rectCount: Int,
                                          forCharacterRange charRange: NSRange,
                                          color: NSColor) {
        // This method fills the SELECTION as well, which must stay square. A fill is
        // inline code's only when the text there carries that very color as its
        // background attribute.
        guard rectCount > 0,
              let storage = unsafe textStorage, charRange.location < storage.length,
              let background = unsafe storage.attribute(.backgroundColor, at: charRange.location,
                                                        effectiveRange: nil) as? NSColor,
              background == color else {
            unsafe super.fillBackgroundRectArray(rectArray, count: rectCount,
                                                 forCharacterRange: charRange, color: color)
            return
        }

        // The rectangles handed in are as tall as their LINE — which includes any
        // paragraph spacing beneath the text, and is as tall as an image when the line
        // holds one. The fill belongs to the text, so each is rebuilt around the text's
        // own baseline: from its ascender to its descender, and a little past both.
        let font = unsafe storage.attribute(.font, at: charRange.location, effectiveRange: nil) as? NSFont
        let glyphs = unsafe glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let origin = containerOrigin

        color.setFill()
        // Inline code is a line of text high, so it takes a tighter radius than a block.
        let radius = min(Preferences.markdownFillCornerRadius, 3)
        for index in 0..<rectCount {
            // A hair wider than the glyphs, so the rounding does not crowd the first and
            // last characters.
            var rect = unsafe rectArray[index].insetBy(dx: -1.5, dy: 0)
            if let font, let baseline = baseline(ofLineAt: rect, origin: origin, within: glyphs) {
                let top = floor(baseline - font.ascender - Self.fillVerticalPadding)
                let bottom = ceil(baseline - font.descender + Self.fillVerticalPadding)
                rect.origin.y = top
                rect.size.height = bottom - top
            }
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
    }

    /// How far an inline fill reaches above the ascenders and below the descenders.
    private static let fillVerticalPadding: CGFloat = 1.5

    /// The baseline, in view coordinates, of the line that the fill rectangle `rect`
    /// lies on — found through the first of `glyphs` on that line.
    private func baseline(ofLineAt rect: NSRect, origin: NSPoint, within glyphs: NSRange) -> CGFloat? {
        guard glyphs.length > 0 else { return nil }
        var result: CGFloat?
        unsafe enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, _, lineGlyphs, stop in
            let line = lineRect.offsetBy(dx: origin.x, dy: origin.y)
            guard rect.midY >= line.minY, rect.midY < line.maxY else { return }
            let glyph = max(lineGlyphs.location, glyphs.location)
            result = line.minY + self.location(forGlyphAt: glyph).y
            unsafe stop.pointee = true
        }
        return result
    }
}

// MARK: - NoteMarkdownPane

/// The rendered, read-only view of a Markdown note: a text view in its own scroll view,
/// and the rendering that fills it.
@MainActor
final class NoteMarkdownPane: NSObject, NSTextViewDelegate {

    let scrollView = NSScrollView()
    let textView: NoteMarkdownTextView

    /// The source the view currently shows, or is in the middle of rendering. Compared
    /// against on every showing, so returning to an unchanged note renders nothing.
    private var renderedSource: String?

    /// Bumped per render request. A parse that finishes after a newer one was asked for
    /// sees the mismatch and is dropped.
    private var generation = 0

    init(store: NoteStore?) {
        // TextKit 1: tables, quote bars, and code-block backgrounds are `NSTextBlock`s,
        // which TextKit 2 does not lay out.
        textView = NoteMarkdownTextView(usingTextLayoutManager: false)
        super.init()

        // Swapped in before any text exists. See `NoteMarkdownLayoutManager`.
        let layoutManager = NoteMarkdownLayoutManager()
        layoutManager.containerOrigin = NSPoint(x: Preferences.bodyHorizontalInset,
                                                y: Preferences.bodyVerticalInset)
        unsafe textView.textContainer?.replaceLayoutManager(layoutManager)

        textView.store = store
        textView.pane = self
        textView.delegate = self
        textView.isEditable = false
        textView.isSelectable = true            // so text can be copied out
        textView.isRichText = true
        textView.importsGraphics = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.displaysLinkToolTips = true
        textView.linkTextAttributes = [
            .foregroundColor: Preferences.noteLinkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: Preferences.bodyHorizontalInset,
                                             height: Preferences.bodyVerticalInset)

        // Wraps to the view's width and scrolls only vertically, as the editor does.
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        unsafe textView.textContainer?.widthTracksTextView = true
        unsafe textView.textContainer?.containerSize = NSSize(width: 0,
                                                              height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
    }

    // MARK: Rendering

    /// A finished rendering, already laid out, on its way back to the main actor: a whole
    /// TextKit 1 stack that no view has seen yet. Built and laid out by one background
    /// task, which keeps no reference to it; only ever touched on the main actor after.
    ///
    /// AppKit allows a layout manager, text storage, and text container to be used off the
    /// main thread so long as no view is attached and one thread at a time uses them —
    /// checked with the Main Thread Checker, which found no UI call in the whole pass.
    struct LaidOutRendering: @unchecked Sendable {
        let storage: NSTextStorage
        let manager: NoteMarkdownLayoutManager
        let container: NSTextContainer
        /// The view width it was laid out for.
        let viewWidth: CGFloat
    }

    /// Builds and fully lays out `rendered` for a text view whose width is `viewWidth`.
    /// Off the main thread: it is the slow part of showing a large note — about 1.4 s per
    /// MB, measured — and the hand-over afterward takes a few milliseconds.
    ///
    /// Laid out a stretch at a time, so a cancelled render stops within a stretch rather
    /// than finishing seconds of layout nobody will see. Nil when cancelled.
    nonisolated static func layOut(_ rendered: NSAttributedString, viewWidth: CGFloat,
                                           cancellation: NoteMarkdownRenderer.Cancellation) -> LaidOutRendering? {
        let storage = NSTextStorage(attributedString: rendered)
        let manager = NoteMarkdownLayoutManager()
        manager.containerOrigin = NSPoint(x: Preferences.bodyHorizontalInset, y: Preferences.bodyVerticalInset)
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: viewWidth - Preferences.bodyHorizontalInset * 2,
                                                     height: CGFloat.greatestFiniteMagnitude))
        // As the view's own container does, so it follows the view if its width changes.
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        // Layout is contiguous, so each step continues from where the last one stopped.
        let length = storage.length
        var laidOut = 0
        while laidOut < length {
            guard !cancellation.isCancelled else { return nil }
            laidOut = min(length, laidOut + layoutStepLength)
            manager.ensureLayout(forCharacterRange: NSRange(location: 0, length: laidOut))
        }
        // The rest: whatever follows the last character, such as the extra line fragment.
        manager.ensureLayout(for: container)
        return LaidOutRendering(storage: storage, manager: manager, container: container, viewWidth: viewWidth)
    }

    /// Characters laid out between checks for cancellation: about a tenth of a second.
    nonisolated private static let layoutStepLength = 64 * 1024

    /// Parses, styles, and lays out `source`, or nil once `cancellation` is cancelled.
    nonisolated private static func renderAndLayOut(_ source: String,
                                                    options: NoteMarkdownRenderer.Options,
                                                    viewWidth: CGFloat,
                                                    cancellation: NoteMarkdownRenderer.Cancellation) -> LaidOutRendering? {
        renderingSlots.wait()
        defer { renderingSlots.signal() }
        activeRenderings.add(1, ordering: .relaxed)
        defer { activeRenderings.subtract(1, ordering: .relaxed) }
        // Checked again after the wait: a rendering superseded while it waited never starts.
        guard !cancellation.isCancelled,
              let rendered = NoteMarkdownRenderer.renderNote(source, options: options, cancellation: cancellation)
        else { return nil }
        return layOut(rendered, viewWidth: viewWidth, cancellation: cancellation)
    }

    /// Where background renderings run.
    ///
    /// A queue rather than a detached task: a rendering blocks its thread for seconds — in
    /// layout, and waiting on the parser's lock — which the shared pool that runs Swift
    /// tasks must never be made to do.
    ///
    /// A newer rendering cancels the one before (see `inFlight`), which returns as soon as
    /// it notices — except from a parse already under way, which Foundation cannot
    /// interrupt: seconds, for a large note that cannot be cut into pieces. So renderings
    /// run two at a time (`renderingSlots`): the newest need never wait out an older
    /// one's parse, yet a note rewritten by another program faster than it can be parsed
    /// never stacks up more than one abandoned parse in time and memory.
    nonisolated private static let renderQueue = DispatchQueue(label: "nvNotes.markdown-rendering",
                                                               qos: .userInitiated, attributes: .concurrent)

    /// Room for the current rendering and one abandoned one still finishing its parse.
    nonisolated private static let renderingSlots = DispatchSemaphore(value: 2)

    /// How many background renderings are running — holding one of `renderingSlots` — for
    /// the tests to see that a cancelled one stops, and that no more than two run.
    nonisolated static let activeRenderings = Atomic<Int>(0)

    /// The width the text view has, or will have once it is first laid out.
    ///
    /// The static view sits exactly over the editor and is laid out with it even while
    /// hidden, so laying out what holds it gives the real width before the view has ever
    /// shown. Failing that (no superview yet), the body's known width: the window is a
    /// fixed size. A wrong guess costs time, not correctness — the view lays the text out
    /// again at its real width.
    private var expectedTextViewWidth: CGFloat {
        unsafe scrollView.superview?.layoutSubtreeIfNeeded()
        let width = scrollView.contentSize.width
        return width > 0 ? width : Preferences.windowWidth - Preferences.sidebarWidth - 1
    }

    /// Puts a background-built rendering in the view, keeping its layout.
    ///
    /// Two things measured here matter. The view is ALREADY configured — inset,
    /// selectability, and the rest were set on it empty, in `init`: set on a view holding
    /// a large laid-out note, those two alone cost nine seconds, as AppKit redid its work
    /// across the whole text. And the view is sized from the finished layout itself: it is
    /// not told that layout it did not do is complete, and would stay one screen tall.
    private func apply(_ rendering: LaidOutRendering) {
        renderedGeneration = generation
        // The selection belongs to the view, not to the text, and survives the swap — so a
        // selection near the end of a longer rendering would outlive its text, and Copy
        // or the Services check would raise a range exception (measured). Emptied while
        // the old text is still attached, where (0, 0) is a valid range to move to.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        // The storage owns the stack beneath it — layout manager, then container — and a
        // text view keeps alive only a text system it made itself. Without this the
        // rendering is freed the moment it is handed over, leaving the view empty.
        //
        // The view's previous container is let go of FIRST. Otherwise it still names this
        // view as it is freed, and takes the view's container away with it: measured, the
        // view was left with no container at all.
        unsafe textView.textContainer?.textView = nil
        // The width it was laid out for, BEFORE the container joins the view: it tracks the
        // view's width, and a view not yet laid out — any first showing — is zero wide,
        // which would discard the whole layout. The window is a fixed size, so this is the
        // width the view takes anyway.
        textView.setFrameSize(NSSize(width: rendering.viewWidth, height: textView.frame.height))
        rendering.container.textView = textView
        handedOverStorage = rendering.storage
        let used = rendering.manager.usedRect(for: rendering.container)
        let height = used.maxY + Preferences.bodyVerticalInset * 2
        textView.setFrameSize(NSSize(width: rendering.viewWidth,
                                     height: max(height, scrollView.contentSize.height)))
        textView.needsDisplay = true
    }

    /// Shows `source` rendered. Does nothing when that is what is already showing.
    ///
    /// A small note is parsed, styled, and shown before this returns, so the view is
    /// never seen empty. Anything else is parsed, styled, AND laid out off the main
    /// thread — about 3.6 s per MB in all, measured — and swapped in when ready, in a few
    /// milliseconds whatever its size; until then the view keeps what it had (the
    /// previous rendering after an external edit, nothing on a first showing). A note that
    /// refers to images always takes the background path, whatever its size: loading one
    /// is a file read.
    ///
    /// - Parameter notesFolder: Where the note lives, for its images. See
    ///   `NoteMarkdownRenderer.Options.notesFolder`.
    ///
    /// - Parameter revision: The editor's `markdownTextRevision` when `source` was read
    ///   from it. The same revision as the last showing means the same text, known without
    ///   reading it: comparing a 5 MB note took a third of a second on the main thread,
    ///   measured. Without one, or with another, the text itself is compared.
    ///
    /// - Parameter onReady: Called once the view holds the rendering of `source` — before
    ///   this returns when that is synchronous or already the case, otherwise when the
    ///   background render lands. Not called for a render superseded by a newer one.
    func show(source: String, notesFolder: URL?, revision: Int? = nil,
              onReady originalReady: (@MainActor () -> Void)? = nil) {
        var onReady = originalReady
        // A newer render supersedes an older one's text, not whoever was waiting on it:
        // they wait for this one instead.
        if let waiting = pendingReady {
            let mine = onReady
            onReady = { waiting(); mine?() }
            pendingReady = nil
        }

        // Read at each showing: View ▸ Make Text Bigger / Smaller changes it at any time.
        let fontSize = Preferences.noteTextSize
        // Whether `source` is the text shown — by revision when it can be, which is free,
        // and only otherwise character by character. Asked at most once below.
        let previousRevision = renderedRevision
        let previousSource = renderedSource
        let isSameSource = { (revision != nil && revision == previousRevision)
            || Self.isSameText(source, previousSource) }
        let isShowing = notesFolder == renderedFolder && fontSize == renderedFontSize && isSameSource()
        // Recorded either way: the text this revision stands for is the text showing.
        renderedRevision = revision
        guard !isShowing else {
            // Already showing it — or still rendering it, in which case the ready call
            // waits for that render.
            if generation != renderedGeneration {
                pendingReady = onReady
            } else {
                onReady?()
            }
            return
        }
        // A size change alone renders the same characters again, so the line at the top
        // can be put back at the top, as the editor does; the clip view alone would keep
        // a point offset that lands somewhere else at the new size.
        let sizeChangeOnly = renderedFontSize != nil && fontSize != renderedFontSize
            && notesFolder == renderedFolder && isSameSource()
        pendingTopCharacterIndex = sizeChangeOnly ? topVisibleCharacterIndex : nil
        renderedSource = source
        renderedFolder = notesFolder
        renderedFontSize = fontSize
        generation += 1
        // Whatever is still rendering is for text no longer wanted.
        inFlight?.cancel()
        inFlight = nil

        let byteCount = source.utf8.count
        guard byteCount <= Preferences.markdownRenderByteLimit else {
            // Said in the view itself: the picker stays where it is, and "View as Text"
            // still shows the whole note. See `Preferences.markdownRenderByteLimit`.
            unsafe textView.textStorage?.setAttributedString(NSAttributedString(
                string: "This note is too large to display as formatted Markdown. "
                    + "Select View as Text to read or edit it.",
                attributes: [.font: NSFont.systemFont(ofSize: fontSize),
                             .foregroundColor: NSColor.secondaryLabelColor]))
            renderedGeneration = generation
            onReady?()
            return
        }

        let options = NoteMarkdownRenderer.Options(
            fontSize: fontSize,
            fillCornerRadius: Preferences.markdownFillCornerRadius,
            maxImageWidth: Preferences.markdownMaxImageWidth,
            notesFolder: notesFolder)

        // Looked for only in a note small enough to render here — a larger one goes to the
        // background anyway — since the search reads the whole note on the main thread:
        // measured, some 70 ms for a 5 MB note, and ten times that for some strings.
        let rendersHere = byteCount <= Preferences.markdownSynchronousParseByteLimit
            && !source.contains("![") && source.range(of: "<img", options: .caseInsensitive) == nil
        guard !rendersHere else {
            apply(NoteMarkdownRenderer.renderNote(source, options: options))
            restorePendingTopCharacter()
            onReady?()
            return
        }

        pendingReady = onReady
        let requested = generation
        let viewWidth = expectedTextViewWidth
        let cancellation = NoteMarkdownRenderer.Cancellation()
        inFlight = cancellation
        Task { @MainActor [weak self] in
            // Parsed, styled, AND laid out in the background, so the main thread only
            // swaps the finished text in: a few milliseconds whatever the note's size.
            let rendering = await withCheckedContinuation { continuation in
                Self.renderQueue.async {
                    continuation.resume(returning: Self.renderAndLayOut(
                        source, options: options, viewWidth: viewWidth, cancellation: cancellation))
                }
            }
            // Nil only when cancelled, which only a newer request or `cancel()` does —
            // and both move the generation on.
            guard let self, self.generation == requested, let rendering else { return }
            self.inFlight = nil
            self.apply(rendering)
            self.restorePendingTopCharacter()
            let ready = self.pendingReady
            self.pendingReady = nil
            ready?()
        }
    }

    /// The character at the top of the view before a re-render for a new text size, to be
    /// put back at the top once it lands. See `show`.
    private var pendingTopCharacterIndex: Int?

    /// The character at the top-left of the visible text, or nil at the very top.
    private var topVisibleCharacterIndex: Int? {
        guard let layoutManager = unsafe textView.layoutManager,
              let container = unsafe textView.textContainer,
              unsafe textView.textStorage?.length ?? 0 > 0 else { return nil }
        let y = textView.visibleRect.minY - textView.textContainerOrigin.y
        guard y > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    private func restorePendingTopCharacter() {
        guard let index = pendingTopCharacterIndex else { return }
        pendingTopCharacterIndex = nil
        scrollLineToTop(containing: index)
    }

    /// Scrolls so the line holding the character at `index` is the top line in view, or
    /// as near the top as the end of the text allows.
    private func scrollLineToTop(containing index: Int) {
        guard let layoutManager = unsafe textView.layoutManager,
              let length = unsafe textView.textStorage?.length, length > 0 else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(index, length - 1))
        let line = unsafe layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        // Clamped here rather than left to the clip view, so a line near the end never
        // scrolls the text past its last screenful.
        let lowest = max(0, textView.bounds.height - textView.visibleRect.height)
        textView.scroll(NSPoint(x: 0, y: min(line.minY + textView.textContainerOrigin.y, lowest)))
    }

    /// The text system of the rendering showing, when it was built in the background. See
    /// `apply(_:)`.
    private var handedOverStorage: NSTextStorage?

    /// The `onReady` of the render in flight, if any.
    private var pendingReady: (@MainActor () -> Void)?

    /// Stops the background render in flight, if any. See `renderQueue`.
    private var inFlight: NoteMarkdownRenderer.Cancellation?

    /// The folder `renderedSource` was rendered against.
    private var renderedFolder: URL?

    /// The text size `renderedSource` was rendered at.
    private var renderedFontSize: CGFloat?

    /// The editor revision `renderedSource` was read at, if one was given.
    private var renderedRevision: Int?

    /// Whether `text` is `shown`, character for character. Compared as UTF-16 — what a
    /// string from a text view holds — and literally: about three times as fast as `==`,
    /// which compares by Unicode equivalence (measured: 0.1 s against 0.34 s for 5 MB).
    /// Two spellings of an accent that differ only that way merely render again.
    private static func isSameText(_ text: String, _ shown: String?) -> Bool {
        guard let shown, text.utf16.count == shown.utf16.count else { return false }
        return text.utf16.elementsEqual(shown.utf16)
    }

    /// The `generation` whose rendering the view holds. Behind `generation` while a
    /// background render is in flight.
    private var renderedGeneration = 0

    private func apply(_ rendered: NSAttributedString) {
        renderedGeneration = generation
        unsafe textView.textStorage?.setAttributedString(rendered)
    }

    /// A copy of the rendering the view holds, if it is the finished rendering of exactly
    /// `source` at `fontSize` — for File ▸ Print…, which would otherwise render the note
    /// again, and which prints at its own size whatever size the view shows. Nil while
    /// a render is in flight (the view may still show an older one) and for a note over
    /// `Preferences.markdownRenderByteLimit`, whose view holds a message instead.
    func finishedRendering(of source: String, fontSize: CGFloat) -> NSAttributedString? {
        guard renderedGeneration == generation, renderedFontSize == fontSize,
              Self.isSameText(source, renderedSource),
              source.utf8.count <= Preferences.markdownRenderByteLimit else { return nil }
        return textView.attributedString().copy() as? NSAttributedString
    }

    /// Drops any render still in flight. Called as the note is torn down.
    func cancel() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        pendingReady = nil
        textView.delegate = nil
        textView.store = nil
    }

    // MARK: Links

    /// Follows a link the way its destination allows, and always answers true: AppKit's
    /// default for a link it is not told was handled is to hand it to the system, which
    /// for a relative path or an anchor opens nothing or the wrong thing.
    ///
    ///   - A web or mail address opens in the default application.
    ///   - "#heading" scrolls to that heading in this note.
    ///   - "Other Note.md" — a bare filename — opens that note, if the folder has it.
    ///   - "[[Other Note]]" opens the note with that title; if there is none, the title is
    ///     put in the search field, where Return creates it.
    ///   - Anything else is declined with a beep rather than silently ignored.
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL?
        switch link {
        case let value as URL: url = value
        case let value as String: url = URL(string: value)
        default: url = nil
        }
        guard let url else { NSSound.beep(); return true }

        if let target = NoteMarkdownRenderer.wikiLinkTarget(url) {
            openWikiLink(to: target)
            return true
        }

        switch url.scheme?.lowercased() {
        case "http", "https", "mailto":
            NSWorkspace.shared.open(url)
        case nil:
            let path = url.path(percentEncoded: false)
            if path.isEmpty, let fragment = url.fragment(percentEncoded: false) {
                if !scrollToHeading(anchor: fragment) { NSSound.beep() }
            } else if !openNote(named: path) {
                NSSound.beep()
            }
        default:
            NSSound.beep()
        }
        return true
    }

    /// Scrolls to the heading whose anchor is `anchor`, and points it out.
    ///
    /// Headings that share an anchor are told apart as GitHub tells them apart — the
    /// second "Setup" is "#setup-1" — counted here, over the headings in order, rather
    /// than when rendering: a large note is rendered in pieces that cannot count the
    /// headings in the pieces before them.
    private func scrollToHeading(anchor: String) -> Bool {
        guard let storage = unsafe textView.textStorage else { return false }
        let wanted = anchor.lowercased()
        var occurrences: [String: Int] = [:]
        var found: NSRange?
        unsafe storage.enumerateAttribute(NoteMarkdownRenderer.headingKey,
                                          in: NSRange(location: 0, length: storage.length)) { value, heading, stop in
            guard value != nil else { return }
            var headingAnchor: String?
            var anchored = heading
            unsafe storage.enumerateAttribute(NoteMarkdownRenderer.anchorKey, in: heading) { value, range, innerStop in
                guard let value = value as? String else { return }
                headingAnchor = value
                anchored = range
                unsafe innerStop.pointee = true
            }
            // A heading that is nothing but a notice has no words to be linked by.
            guard let headingAnchor else { return }
            if NoteMarkdownRenderer.uniqueAnchor(headingAnchor, among: &occurrences) == wanted {
                found = anchored
                unsafe stop.pointee = true
            }
        }
        guard let found else { return false }
        // To the top of the view, as a browser takes an anchor, rather than only far
        // enough to bring it into sight — which left a heading below on the bottom line.
        scrollLineToTop(containing: found.location)
        textView.showFindIndicator(for: found)
        return true
    }

    /// Opens the note a wiki link names: by title, or failing that by filename, ignoring
    /// case. A "#heading" part is dropped — only a link within this note scrolls to one.
    private func openWikiLink(to target: String) {
        guard let store = textView.store else { NSSound.beep(); return }
        let title = String(target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0])
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { NSSound.beep(); return }
        if let note = store.allNotes.first(where: {
            $0.title.compare(title, options: .caseInsensitive) == .orderedSame
        }) {
            Self.open(note, in: store)
        } else if !openNote(named: title) {
            // Closing the note clears the query, so the title goes in after.
            store.closeSelectedNoteAndFocusSearchField()
            store.searchText = title
            // The query just set re-ran the filter, which opens the note the title is a
            // prefix of — "Meeting" opened "Meeting notes", leaving the field empty. This
            // is a title to CREATE, so nothing is chosen: as when a typed completion is
            // refused (see `MainWindowToolbar.restoreTypedText`).
            store.select(nil)
        }
    }

    /// Opens the note in this folder whose filename is `path`. Only a bare filename: a
    /// path with directories in it names something outside the flat notes folder.
    private func openNote(named path: String) -> Bool {
        let name = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        guard !name.isEmpty, !name.contains("/"), let store = textView.store else { return false }
        guard let note = store.allNotes.first(where: {
            $0.url.lastPathComponent.compare(name, options: .caseInsensitive) == .orderedSame
        }) else { return false }
        Self.open(note, in: store)
        return true
    }

    /// Opens `note` as a click in the list would.
    ///
    /// A note the current search does not list would open with no row selected and the
    /// old query still applied, so the search is cleared first and the note opens in the
    /// full list.
    private static func open(_ note: Note, in store: NoteStore) {
        if !store.filteredNotes.contains(where: { $0 === note }), !store.searchText.isEmpty {
            store.searchText = ""
        }
        store.select(note)
    }
}

// MARK: - NoteEditorContainer + View Mode

extension NoteEditorContainer {

    /// Gives the container its "View as" bar, docked beneath the note body. Called once,
    /// when the editor is built for a Markdown note.
    func installViewModeBar(store: NoteStore?) {
        guard viewModeBar == nil else { return }
        let bar = NoteViewModeBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        viewModeBar = bar
        markdownStore = store

        // The body now ends at the bar's top instead of the container's bottom.
        bodyBottomConstraint?.isActive = false
        let bodyBottom = scrollView.bottomAnchor.constraint(equalTo: bar.topAnchor)
        bodyBottomConstraint = bodyBottom
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: NoteViewModeBar.preferredHeight),
            bodyBottom
        ])

        bar.onModeChosen = { [weak self] mode in self?.setViewMode(mode) }
        applyChromeAppearance()

        // A Markdown note always opens as text, and the View menu words its item from this.
        store?.isShowingStaticMarkdown = false
        // The View menu's item. Selector-based, so AppKit drops the registration with
        // the view.
        NotificationCenter.default.addObserver(
            self, selector: #selector(toggleViewModeFromMenu(_:)),
            name: .nvNotesToggleViewMode, object: nil)
        // Every change to the editor's characters — typing, undo, an external edit — is
        // processed by its text storage, which is never replaced. Selector-based, as above.
        NotificationCenter.default.addObserver(
            self, selector: #selector(editorTextStorageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: unsafe textView.textStorage)
    }

    @objc private func editorTextStorageDidProcessEditing(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        markdownTextRevision &+= 1
    }

    /// View ▸ View as Markdown (Static) / View as Text.
    @objc private func toggleViewModeFromMenu(_ notification: Notification) {
        // An editor on its way out — its note deselected, its view not yet released —
        // still hears the notification, and must not answer for the note that replaced it.
        guard unsafe window != nil, let note = textView.note,
              markdownStore?.selectedNote === note else { return }
        setViewMode(viewMode == .text ? .markdown : .text)
    }

    /// Swaps the editor and the static view, and is idempotent. Immediate, unless the
    /// rendering is slow enough to bring up the spinner — see
    /// `showMarkdownLoadingIfStillWaiting`.
    func setViewMode(_ mode: NoteViewMode) {
        guard viewModeBar != nil, mode != viewMode else { return }
        viewMode = mode
        markdownLoadingToken += 1
        viewModeBar?.mode = mode
        markdownStore?.isShowingStaticMarkdown = mode == .markdown

        switch mode {
        case .markdown:
            // The bar searches the editor, which is about to be hidden. Closed without
            // its slide: the view under it is changing in the same frame.
            findController.hide(animated: false)

            let pane = markdownPane ?? makeMarkdownPane()
            // From the editor, not from the note: the editor is what the person has
            // typed, whether or not the store has caught up with it.
            //
            // The editor stays on screen until the rendering is in the static view. A
            // render that goes to the background — a large note, or one with images —
            // used to un-hide an EMPTY view, and the window drew one blank frame before the
            // text arrived. Usually that happened only on the first showing per launch,
            // while the renderer was still cold.
            pane.show(source: textView.string, notesFolder: notesFolderForMarkdown,
                      revision: markdownTextRevision) { [weak self] in
                // Switched back, or the note closed, while the render was in flight.
                guard let self, self.viewMode == .markdown, self.markdownPane === pane else { return }
                self.revealMarkdownPane(pane)
                // The editor stays usable while a background render is out, so it may have
                // been typed into meanwhile. Brought up to date; the view keeps what it
                // shows until the newer rendering lands.
                self.refreshMarkdownIfShowing()
            }
            if pane.scrollView.isHidden {
                // Still rendering in the background.
                let token = markdownLoadingToken
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.markdownLoadingDelay) { [weak self] in
                    MainActor.assumeIsolated { self?.showMarkdownLoadingIfStillWaiting(token: token) }
                }
            }

        case .text:
            guard let pane = markdownPane else { return }
            let keyboardWasInPane = unsafe window?.firstResponder === pane.textView
                || spinnerStillHoldsKeyboard
            pane.scrollView.isHidden = true
            scrollView.isHidden = false
            // Under the spinner, if there is one, which fades off it.
            dismissMarkdownLoading()
            if keyboardWasInPane { unsafe window?.makeFirstResponder(textView) }
        }
    }

    /// Swaps the static view in for the editor, fully laid out and drawn in the same
    /// pass.
    ///
    /// Un-hiding alone left its layout, and the text's, to the next display cycle. The
    /// first time per launch that cycle ran long enough — fonts and the Markdown text
    /// blocks being set up for the first time — for a frame to be committed with the view
    /// still blank. Laid out and drawn here, before control returns to the run loop, the
    /// first frame that shows it already has its text.
    private func revealMarkdownPane(_ pane: NoteMarkdownPane) {
        guard pane.scrollView.isHidden else { return }
        let keyboardWasInEditor = unsafe window?.firstResponder === textView
            || spinnerStillHoldsKeyboard

        pane.scrollView.isHidden = false
        layoutSubtreeIfNeeded()
        if let layoutManager = unsafe pane.textView.layoutManager,
           let container = unsafe pane.textView.textContainer {
            layoutManager.ensureLayout(for: container)
        }
        scrollView.isHidden = true
        displayIfNeeded()

        // A hidden view keeps the keyboard if nothing takes it away, and typing would
        // then edit a note that is not on screen.
        if keyboardWasInEditor { unsafe window?.makeFirstResponder(pane.textView) }
        // Drawn beneath the spinner, if there is one, which now fades off it.
        dismissMarkdownLoading()
    }

    // MARK: Loading Spinner

    /// How long a switch to the static view may wait for its rendering before the spinner
    /// appears. Under it, the editor simply stays up until the rendering replaces it,
    /// which reads as instant; a note that renders this fast never sees the spinner.
    static let markdownLoadingDelay: TimeInterval = 0.15

    /// The length of the spinner's fade in and out.
    static let markdownLoadingFadeDuration: TimeInterval = 0.2

    /// Crossfades from the editor to the spinner, if the switch that scheduled this is
    /// still the latest and its rendering has still not arrived.
    ///
    /// The spinner's view is opaque and sits ABOVE the editor and the static view, so
    /// fading it alone is a true crossfade with whatever is beneath: there is never a
    /// moment where both are half transparent and the background shows through.
    func showMarkdownLoadingIfStillWaiting(token: Int) {
        guard token == markdownLoadingToken, viewMode == .markdown, unsafe window != nil,
              let pane = markdownPane, pane.scrollView.isHidden, markdownLoadingView == nil
        else { return }

        let loading = NoteMarkdownLoadingView()
        loading.translatesAutoresizingMaskIntoConstraints = false
        loading.appearance = scrollView.appearance
        loading.alphaValue = 0
        addSubview(loading, positioned: .below, relativeTo: findBar)
        NSLayoutConstraint.activate([
            loading.topAnchor.constraint(equalTo: scrollView.topAnchor),
            loading.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            loading.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            loading.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor)
        ])
        markdownLoadingView = loading

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.markdownLoadingFadeDuration
            loading.animator().alphaValue = 1
        }, completionHandler: { [weak self, weak loading] in
            MainActor.assumeIsolated {
                // Fully covered now, the editor is hidden, so typing cannot reach a note
                // that is out of sight. The keyboard is handed on when the spinner goes.
                guard let self, let loading, self.markdownLoadingView === loading,
                      self.viewMode == .markdown else { return }
                if unsafe self.window?.firstResponder === self.textView {
                    self.markdownLoadingTookKeyboard = true
                    unsafe self.window?.makeFirstResponder(nil)
                }
                self.scrollView.isHidden = true
            }
        })
    }

    /// The spinner took the keyboard and nothing has taken it since — a click in the
    /// search field meanwhile is not undone.
    private var spinnerStillHoldsKeyboard: Bool {
        guard markdownLoadingTookKeyboard, let window = unsafe window else { return false }
        return window.firstResponder === window
    }

    /// Fades the spinner out over whatever is now beneath it — the rendering, or the
    /// editor after a switch back — and removes it. Nothing when there is no spinner.
    func dismissMarkdownLoading() {
        markdownLoadingTookKeyboard = false
        guard let loading = markdownLoadingView else { return }
        markdownLoadingView = nil
        loading.isDismissing = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.markdownLoadingFadeDuration
            loading.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { loading.removeFromSuperview() }
        })
    }

    /// Re-renders the static view if it is showing and the editor's text has changed
    /// under it — which only an external edit can do, since the editor is hidden.
    func refreshMarkdownIfShowing() {
        guard viewMode == .markdown else { return }
        markdownPane?.show(source: textView.string, notesFolder: notesFolderForMarkdown,
                           revision: markdownTextRevision)
    }

    /// The folder the open note is in, which is where its images are looked for.
    private var notesFolderForMarkdown: URL? {
        textView.note?.url.deletingLastPathComponent()
    }

    /// Switches to the editor and runs `action` once the switch is on screen.
    ///
    /// For the find commands, which need the editor and animate the find bar in. Started
    /// in the same turn as the swap, the slide's first frames would be computed while the
    /// window was still laying out and drawing the editor it had just un-hidden, and
    /// would stutter. So the swap is laid out and drawn here, synchronously, and the
    /// action is scheduled for the next run-loop iteration — by a timer rather than a
    /// plain `async`, which can be drained in the same pass (see
    /// `NoteTextView.continueFullLayout`) — by which point the frame showing the editor
    /// has been committed and the slide has the main thread to itself.
    func switchToTextView(then action: @escaping @MainActor () -> Void) {
        setViewMode(.text)
        layoutSubtreeIfNeeded()
        displayIfNeeded()

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
            MainActor.assumeIsolated {
                // The note may have been closed, or the view switched back, in between.
                guard let self, unsafe self.window != nil, self.viewMode == .text else { return }
                action()
            }
        }
    }

    private func makeMarkdownPane() -> NoteMarkdownPane {
        let pane = NoteMarkdownPane(store: markdownStore)
        markdownPane = pane

        let paneScrollView = pane.scrollView
        paneScrollView.translatesAutoresizingMaskIntoConstraints = false
        paneScrollView.isHidden = true
        // Follows the body's light-appearance pin; see `applyBodyAppearance`.
        paneScrollView.appearance = scrollView.appearance
        // Beneath the find bar and the view-mode bar in z-order, as the editor is.
        addSubview(paneScrollView, positioned: .below, relativeTo: findBar)

        // The editor's frame exactly, so the two occupy the same space whichever shows.
        NSLayoutConstraint.activate([
            paneScrollView.topAnchor.constraint(equalTo: scrollView.topAnchor),
            paneScrollView.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            paneScrollView.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            paneScrollView.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor)
        ])
        return pane
    }
}


// MARK: - NoteMarkdownLoadingView

/// What the body shows while a slow static rendering is on its way: the text background,
/// with a spinner at its center. Opaque, so fading it is a crossfade with what is beneath.
final class NoteMarkdownLoadingView: NSView {

    private let spinner = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.setAccessibilityLabel("Loading formatted Markdown")
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        spinner.startAnimation(nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    /// Set as it starts fading out, from when the views beneath are live again.
    var isDismissing = false

    /// Clicks and scrolling land here rather than on the hidden views beneath — until it
    /// starts fading out, when they go through to the view it reveals.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isDismissing else { return nil }
        return super.hitTest(point) == nil ? nil : self
    }
}

// MARK: - NoteMarkdownWarmUp

/// Pays the static view's one-time setup cost shortly after launch, so the first switch to
/// "View as Markdown (Static)" is as quick as every later one.
///
/// The first static rendering of a launch took about 45 ms, against about 2.5 ms for every
/// one after it. Most of that is AppKit setting its text system up for the first time:
/// the text view classes, TextKit 1 layout with text blocks (tables, quotes, code), and the
/// fonts the renderer uses. That setup is per process, so doing it once on a throwaway view
/// does it for every real one. Measured: one warm-up on a tiny note brings the first real
/// rendering down from ~45 ms to ~3 ms.
///
/// Split in two so as little as possible lands on the main thread:
///  1. Parsing and styling the sample run in the background, at utility priority.
///  2. Laying out and drawing it in a text view must happen on the main thread (about
///     40 ms, once per launch). It is scheduled `delay` after launch, and in the default
///     run-loop mode only, so it never fires while the person is scrolling or dragging.
///
/// Skipped for a library with no Markdown notes: there is nothing to speed up.
@MainActor
enum NoteMarkdownWarmUp {

    /// How long after launch the main-thread step waits, so it never competes with the
    /// window's first frames or the library load.
    private static let delay: TimeInterval = 2

    /// How many times to wait again for a library that has not finished loading.
    private static let maximumRetries = 5

    /// A note small enough to cost nothing, but touching every kind of block the renderer
    /// builds, since each sets up something of its own the first time.
    private static let sample = """
        # Heading
        Body with **bold**, *italic*, `code`, and a [link](https://example.com).

        - item

        > quote

        ```
        code block
        ```

        | a | b |
        |---|---|
        | 1 | 2 |
        """

    private static var hasRun = false

    /// Starts the warm-up. Called once, at launch.
    static func schedule(store: NoteStore) {
        guard !hasRun else { return }
        hasRun = true

        let options = NoteMarkdownRenderer.Options(
            fontSize: Preferences.noteTextSize,
            fillCornerRadius: Preferences.markdownFillCornerRadius,
            maxImageWidth: Preferences.markdownMaxImageWidth,
            notesFolder: nil)
        let sample = Self.sample
        Task { @MainActor [weak store] in
            // Step 1, off the main thread.
            let rendering = await Task.detached(priority: .utility) {
                RenderedSample(text: NoteMarkdownRenderer.render(
                    NoteMarkdownRenderer.parse(sample), options: options))
            }.value
            guard let store else { return }
            scheduleLayout(of: rendering, store: store, retriesLeft: maximumRetries)
        }
    }

    /// `NSAttributedString` is not `Sendable`, but this one is built by a background task
    /// that keeps no reference to it, and is only ever read after the hand-off.
    private struct RenderedSample: @unchecked Sendable {
        let text: NSAttributedString
    }

    /// Step 2, on the main thread once launch has settled.
    private static func scheduleLayout(of rendering: RenderedSample,
                                       store: NoteStore, retriesLeft: Int) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak store] _ in
            MainActor.assumeIsolated {
                guard let store else { return }
                switch store.sourceFolderState {
                case .ready where !store.allNotes.isEmpty:
                    guard store.allNotes.contains(where: { $0.format == .markdown }) else { return }
                    layOut(rendering.text)
                default:
                    // Still loading: look again later, a bounded number of times.
                    guard retriesLeft > 0 else { return }
                    scheduleLayout(of: rendering, store: store, retriesLeft: retriesLeft - 1)
                }
            }
        }
        // `.default` only — not `.common` — so it waits out scrolling and menu tracking.
        RunLoop.main.add(timer, forMode: .default)
    }

    /// Puts the sample through the same view the static pane uses, laid out and drawn
    /// off screen, then lets it go.
    private static func layOut(_ rendering: NSAttributedString) {
        let pane = NoteMarkdownPane(store: nil)
        let textView = pane.textView
        textView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        unsafe textView.textStorage?.setAttributedString(rendering)
        if let layoutManager = unsafe textView.layoutManager,
           let container = unsafe textView.textContainer {
            layoutManager.ensureLayout(for: container)
        }
        if let bitmap = textView.bitmapImageRepForCachingDisplay(in: textView.bounds) {
            textView.cacheDisplay(in: textView.bounds, to: bitmap)
        }
        pane.cancel()
    }
}
