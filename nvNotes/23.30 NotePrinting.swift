// MARK: - NotePrinting.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// File ▸ Print… and File ▸ Page Setup…, built entirely on AppKit's printing system.
//
// What AppKit does, and what this file supplies
// ─────────────────────────────────────────────
// `NSPrintOperation` runs the standard print panel, with its live preview, copies, page
// range, paper size, orientation, scaling, PDF menu, and printer presets. Pagination is
// AppKit's too: an `NSTextView` already moves each page break up to the nearest line
// (`adjustPageHeight`), so no line is cut in half. The header (title and date) and footer
// (page numbers) are AppKit's standard ones, switched by `NSPrintInfo.AttributeKey.headerAndFooter`.
//
// What it cannot know is the note, so this file provides:
//
// • `NotePrintView` — a print-only text view, never shown on screen, holding what is to be
//   printed. It REFLOWS to the page: each time the panel paginates (on opening, and again
//   whenever the paper, orientation, or scale changes) it resizes itself to the printable
//   width, so text wraps to the paper rather than being shrunk from the window's width.
//   It is drawn in the light appearance, without a background, whatever the window shows.
//
// • `NotePrintAccessory` — the panel's "nvNotes" section: what to print (the rendered
//   Markdown or its plain text, for a Markdown note), whether the title heads the first
//   page, and AppKit's header and footer. It names the keys these change, so the panel
//   redraws its preview when one does, and gives the panel's summary its lines.
//
// • Print Selection — when the note body has a selection, the panel's "Selection" page
//   option prints just that.
//
// • Page Setup — kept across launches (`Preferences.pageSetupData`), as a document app's is.

import AppKit

// MARK: - NotePrintContent

/// What the print panel's "Print" pop-up offers for a Markdown note.
@objc enum NotePrintContent: Int {
    /// The rendered view — what View ▸ View as Markdown (Static) shows.
    case rendered
    /// The note's text, as the editor shows it.
    case plainText
}

// MARK: - NotePrinter

@MainActor
enum NotePrinter {

    /// The page setup every print starts from. Read from the saved setup once, then kept
    /// current by Page Setup and by each print.
    static var pageSetup: NSPrintInfo = {
        if let data = Preferences.pageSetupData,
           let saved = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSPrintInfo.self, from: data) {
            return saved
        }
        return NSPrintInfo.shared.copy() as! NSPrintInfo
    }()

    private static func savePageSetup(from info: NSPrintInfo) {
        // Only what Page Setup governs is carried forward — not copies, a page range, or
        // "Selection", which belong to one print.
        let kept = NSPrintInfo(dictionary: [:])
        kept.paperName = info.paperName
        kept.paperSize = info.paperSize
        kept.orientation = info.orientation
        kept.topMargin = info.topMargin
        kept.bottomMargin = info.bottomMargin
        kept.leftMargin = info.leftMargin
        kept.rightMargin = info.rightMargin
        kept.scalingFactor = info.scalingFactor
        if let printer = NSPrinter(name: info.printer.name) { kept.printer = printer }
        pageSetup = kept
        Preferences.pageSetupData = try? NSKeyedArchiver.archivedData(withRootObject: kept,
                                                                     requiringSecureCoding: true)
    }

    // MARK: Page Setup

    /// The Page Setup sheet on screen, held until it ends: the sheet API does not promise
    /// to keep it alive. Also stops a second ⇧⌘P from stacking another sheet on the first.
    private static var presentedPageLayout: NSPageLayout?

    static func runPageSetup() {
        // One sheet at a time: not over the print panel, an alert, or Page Setup itself.
        guard presentedPageLayout == nil, noteWindow?.attachedSheet == nil else { return }
        let info = pageSetup.copy() as! NSPrintInfo
        let layout = NSPageLayout()
        let finish: (Bool) -> Void = { accepted in if accepted { savePageSetup(from: info) } }
        if let window = noteWindow {
            presentedPageLayout = layout
            layout.beginSheet(using: info, on: window) { response in
                presentedPageLayout = nil
                finish(response == .changed)
            }
        } else {
            finish(layout.runModal(with: info) == NSApplication.ModalResponse.OK.rawValue)
        }
    }

    // MARK: Print

    /// Opens the print panel for `note`, as a sheet on the main window.
    static func print(_ note: Note, store: NoteStore) {
        // A second ⌘P while the panel, Page Setup, or an alert is up is ignored rather
        // than stacking another sheet on the window.
        guard noteWindow?.attachedSheet == nil else { return }
        let info = pageSetup.copy() as! NSPrintInfo
        // The text view fits the page's width itself (`NotePrintView.knowsPageRange`);
        // `.fit` only guards against anything wider, such as an image.
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = Preferences.printHeaderAndFooter

        // A note too large for the static view is too large to render for print as well:
        // it prints as text, and the panel does not offer the choice.
        let canRender = note.isMarkdown && note.body.utf8.count <= Preferences.markdownRenderByteLimit
        let isShowingRendered = canRender && store.isShowingStaticMarkdown
        let source = NotePrintSource(note: note,
                                     notesFolder: store.sourceFolderURL,
                                     selection: currentSelection(),
                                     onScreenRendering: isShowingRendered ? onScreenRendering(of: note.body) : nil)
        let content: NotePrintContent = isShowingRendered ? .rendered : .plainText
        // A rendering that is slow to make is made before the panel opens, off the main
        // thread; see `NotePrintSource.prepareRendering()`. Canceled, nothing is printed.
        if content == .rendered, !source.prepareRendering() { return }
        let view = NotePrintView(source: source, content: content,
                                 includesTitle: Preferences.printIncludesTitle)

        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = note.title
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true

        let panel = operation.printPanel
        panel.options = [.showsCopies, .showsPageRange, .showsPaperSize, .showsOrientation,
                         .showsScaling, .showsPreview, .showsPageSetupAccessory]
        // Offered only when there is a selection to print.
        if source.selection != nil { panel.options.insert(.showsPrintSelection) }
        panel.addAccessoryController(NotePrintAccessory(view: view, offersRendering: canRender))

        let completion = PrintCompletion { success in
            if success { savePageSetup(from: operation.printInfo) }
        }
        if let window = noteWindow {
            // `unsafe` for the `contextInfo` parameter, a C `void *`, passed nil and never
            // read. This is NSPrintOperation's only way to run as a sheet: the closure-based
            // `NSPrintPanel.beginSheet(using:on:completionHandler:)` presents the panel
            // alone, without the operation's preview, pagination, and accessory.
            unsafe operation.runModal(for: window, delegate: completion,
                               didRun: #selector(PrintCompletion.printOperationDidRun(_:success:contextInfo:)),
                               contextInfo: nil)
        } else {
            completion.finish(operation.run())
        }
    }

    /// The text selected in the note body — the editor's or the static view's — if any.
    ///
    /// Read through `attributedString()`, which returns the view's text strongly, rather
    /// than through the `unowned(unsafe)` `textStorage` property.
    private static func currentSelection() -> NotePrintSelection? {
        guard let textView = noteWindow?.firstResponder as? NSTextView,
              textView is NoteTextView || textView is NoteMarkdownTextView else { return nil }
        let text = textView.attributedString()
        let range = textView.selectedRange()
        guard range.length > 0, NSMaxRange(range) <= text.length else { return nil }
        let selected = text.attributedSubstring(from: range)
        // From the editor, the characters only: on-screen markup (find highlights, link
        // styling) is not part of the note, and the print view restyles them as body text.
        return textView is NoteMarkdownTextView ? .rendered(selected) : .plain(selected.string)
    }

    /// The static view's rendering of `body`, when that view is on screen and finished,
    /// copied so the print is not rendered again from scratch — seconds, for a large note
    /// — and is unaffected by a re-render while the panel is open.
    private static func onScreenRendering(of body: String) -> NSAttributedString? {
        guard let root = noteWindow?.contentView,
              let view = firstVisibleMarkdownView(in: root) else { return nil }
        return view.pane?.finishedRendering(of: body, fontSize: Preferences.bodyFontSize)
    }

    private static func firstVisibleMarkdownView(in view: NSView) -> NoteMarkdownTextView? {
        if let found = view as? NoteMarkdownTextView { return found.isHiddenOrHasHiddenAncestor ? nil : found }
        for child in view.subviews {
            if let found = firstVisibleMarkdownView(in: child) { return found }
        }
        return nil
    }

    /// The window the note is in, which the sheets attach to and the selection is read
    /// from. Normally the main window; when the app has none — it is not active, as when a
    /// menu is pressed through accessibility — the visible window holding the note editor,
    /// so the panel is still a sheet on it rather than a free-standing window.
    static var noteWindow: NSWindow? {
        if let main = NSApp.mainWindow { return main }
        return NSApp.windows.first { window in
            window.isVisible && window.contentView.map { containsNoteEditor($0) } == true
        }
    }

    private static func containsNoteEditor(_ view: NSView) -> Bool {
        view is NoteTextView || view.subviews.contains { containsNoteEditor($0) }
    }

    /// The print sheet's completion target. Keeps itself alive until it is called.
    private final class PrintCompletion: NSObject {
        private let onFinish: (Bool) -> Void
        private var retainSelf: PrintCompletion?

        init(_ onFinish: @escaping (Bool) -> Void) {
            self.onFinish = onFinish
            super.init()
            retainSelf = self
        }

        func finish(_ success: Bool) {
            onFinish(success)
            retainSelf = nil
        }

        @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool,
                                        contextInfo: UnsafeMutableRawPointer?) {
            finish(success)
        }
    }
}

// MARK: - NotePrintSelection

/// Selected text to print, by where it was selected.
enum NotePrintSelection {
    /// From the editor: characters, styled as body text when printed.
    case plain(String)
    /// From the static view: the rendering, kept as it is.
    case rendered(NSAttributedString)
}

// MARK: - NotePrintSource

/// Everything a print is made from, captured when File ▸ Print… is chosen, so an edit made
/// while the panel is open does not change the print underneath it.
@MainActor
final class NotePrintSource {
    let title: String
    let body: String
    /// A Markdown note within `Preferences.markdownRenderByteLimit`.
    let canRender: Bool
    let notesFolder: URL?
    /// The selection in the note body, or nil for none.
    let selection: NotePrintSelection?
    private let onScreenRendering: NSAttributedString?

    init(note: Note, notesFolder: URL?, selection: NotePrintSelection?,
         onScreenRendering: NSAttributedString?) {
        title = note.title
        body = note.body
        canRender = note.isMarkdown && note.body.utf8.count <= Preferences.markdownRenderByteLimit
        self.notesFolder = notesFolder
        self.selection = selection
        self.onScreenRendering = onScreenRendering
    }

    /// A rendering made for this print, by `prepareRendering()` or `rendered`.
    private var madeRendering: NSAttributedString?

    /// The rendering: the static view's own when it was on screen, otherwise made the
    /// first time it is asked for, so a plain-text print never pays for one.
    ///
    /// Made here, on the main thread, only when that is quick: anything slower has been
    /// made already by `prepareRendering()`, which every path to a rendered print calls
    /// first. Made here regardless as the last resort, so a print is never missing it.
    var rendered: NSAttributedString {
        if let existing = onScreenRendering ?? madeRendering { return existing }
        let made = NoteMarkdownRenderer.renderNote(body, options: renderOptions)
        madeRendering = made
        return made
    }

    private var renderOptions: NoteMarkdownRenderer.Options {
        NoteMarkdownRenderer.Options(fontSize: Preferences.bodyFontSize,
                                     fillCornerRadius: Preferences.markdownFillCornerRadius,
                                     maxImageWidth: Preferences.markdownMaxImageWidth,
                                     notesFolder: notesFolder)
    }

    /// Whether rendering is quick enough to do on the main thread when asked: the static
    /// view's own rule (see `NoteMarkdownPane.show`) — a small note with no images, whose
    /// files would each be a read. Worked out once.
    private lazy var rendersQuickly: Bool = body.utf8.count <= Preferences.markdownSynchronousParseByteLimit
        && !body.contains("![") && body.range(of: "<img", options: .caseInsensitive) == nil

    /// Makes sure `rendered` is ready to hand over without delay, making it now if it is
    /// not: at once when that is quick, otherwise in the background while the main thread
    /// waits — behind a progress panel, if it takes long enough to need one. False only
    /// when the person cancels from that panel.
    func prepareRendering() -> Bool {
        guard canRender, onScreenRendering == nil, madeRendering == nil else { return true }
        guard !rendersQuickly else { _ = rendered; return true }
        guard let made = NotePrintRenderingWait.render(body, options: renderOptions,
                                                       over: NotePrinter.noteWindow) else { return false }
        madeRendering = made
        return true
    }

    static var plainAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: Preferences.bodyFontSize),
         .paragraphStyle: Preferences.bodyParagraphStyle,
         .foregroundColor: NSColor.textColor]
    }

    func plainText(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: Self.plainAttributes)
    }

    /// The title as the first page's heading.
    var titleHeading: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = Preferences.bodyFontSize
        return NSAttributedString(string: title + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: Preferences.bodyFontSize * 1.6, weight: .bold),
            .paragraphStyle: style,
            .foregroundColor: NSColor.textColor
        ])
    }
}

// MARK: - NotePrintView

/// The print-only text view. See the file header.
@MainActor
final class NotePrintView: NSTextView {

    private let source: NotePrintSource

    /// What a Markdown note prints as. Ignored unless the note can be rendered.
    var content: NotePrintContent { didSet { if content != oldValue { contentIsCurrent = false } } }
    var includesTitle: Bool { didSet { if includesTitle != oldValue { contentIsCurrent = false } } }

    private var contentIsCurrent = false
    private var shownSelectionOnly: Bool?

    // The text system, held strongly. A text view created with `init(frame:textContainer:)`
    // does not own the stack beneath it — `textContainer` is an `assign` property — so
    // without these the storage would be freed as soon as `init` returned. Holding them
    // also lets this class use them directly instead of through the view's
    // `unowned(unsafe)` `textStorage`, `layoutManager`, and `textContainer`.
    private let storage = NSTextStorage()
    private let manager = NoteMarkdownLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 468, height: CGFloat.greatestFiniteMagnitude))

    init(source: NotePrintSource, content: NotePrintContent, includesTitle: Bool) {
        self.source = source
        self.content = content
        self.includesTitle = includesTitle

        // TextKit 1, as the static view is: its tables, quotes, and code blocks are
        // `NSTextBlock`s, and its rounded fills come from its layout manager.
        storage.addLayoutManager(manager)
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        super.init(frame: NSRect(x: 0, y: 0, width: 468, height: 0), textContainer: container)

        isEditable = false
        isSelectable = false
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        isHorizontallyResizable = false
        isVerticallyResizable = true
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Paper is white: the labels and fills resolve to their light-appearance colors
        // even when the window is dark.
        appearance = NSAppearance(named: .aqua)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        fatalError("Use init(source:content:includesTitle:)")
    }

    override var printJobTitle: String { source.title }

    /// See `NotePrintSource.prepareRendering()`.
    func prepareRendering() -> Bool { source.prepareRendering() }

    /// Brings the text up to date with the panel's choices.
    private func updateContentIfNeeded(selectionOnly: Bool) {
        let wantsSelection = selectionOnly && source.selection != nil
        guard !contentIsCurrent || shownSelectionOnly != wantsSelection else { return }
        contentIsCurrent = true
        shownSelectionOnly = wantsSelection

        let text = NSMutableAttributedString()
        if wantsSelection, let selection = source.selection {
            switch selection {
            case .plain(let characters): text.append(source.plainText(characters))
            case .rendered(let rendering): text.append(rendering)
            }
        } else {
            if includesTitle { text.append(source.titleHeading) }
            text.append(source.canRender && content == .rendered
                        ? source.rendered : source.plainText(source.body))
        }
        storage.setAttributedString(text)
    }

    /// Called by AppKit each time it paginates — when the panel opens and again for every
    /// change to the paper, orientation, scale, or a choice in the accessory. The view is
    /// fitted to the page here and AppKit then paginates it as usual (hence `false`).
    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        let info = NSPrintOperation.current?.printInfo ?? NotePrinter.pageSetup
        updateContentIfNeeded(selectionOnly: info.isSelectionOnly)

        // The printable width, in the view's own units: at 50% scale twice as much fits.
        let scale = max(info.scalingFactor, 0.01)
        let pageWidth = (info.paperSize.width - info.leftMargin - info.rightMargin) / scale
        setFrameSize(NSSize(width: max(pageWidth, 72), height: frame.height))
        manager.ensureLayout(for: container)
        // At least a point tall, so an empty note still prints one (blank) page rather
        // than none.
        setFrameSize(NSSize(width: frame.width, height: max(ceil(manager.usedRect(for: container).maxY), 1)))
        // `unsafe` for `range`, an `NSRangePointer` this override receives and passes on
        // untouched. Required: NSTextView overrides this method itself (checked at run
        // time), so returning `false` without it would skip its own pagination setup.
        return unsafe super.knowsPageRange(range)
    }
}

// MARK: - NotePrintAccessory

/// The print panel's "nvNotes" section. See the file header.
@MainActor
final class NotePrintAccessory: NSViewController, NSPrintPanelAccessorizing {

    private let printView: NotePrintView
    private let offersRendering: Bool

    // KVO-observable, so the panel can watch them and redraw its preview.
    @objc dynamic var contentChoice: Int {
        didSet {
            let wanted = NotePrintContent(rawValue: contentChoice) ?? .plainText
            // A slow rendering is made now, off the main thread, rather than in the
            // preview's pagination, where it would freeze the panel. Canceled, the choice
            // goes back to Plain Text — a turn later, so the pop-up hears of it.
            if wanted == .rendered, !printView.prepareRendering() {
                DispatchQueue.main.async { [weak self] in
                    self?.contentChoice = NotePrintContent.plainText.rawValue
                }
                return
            }
            printView.content = wanted
        }
    }
    @objc dynamic var includesTitle: Bool {
        didSet {
            printView.includesTitle = includesTitle
            Preferences.printIncludesTitle = includesTitle
        }
    }
    @objc dynamic var printsHeaderAndFooter: Bool {
        didSet {
            printInfo?.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = printsHeaderAndFooter
            Preferences.printHeaderAndFooter = printsHeaderAndFooter
        }
    }

    /// The print operation's print info, which the panel hands over as `representedObject`.
    private var printInfo: NSPrintInfo? { representedObject as? NSPrintInfo }

    init(view: NotePrintView, offersRendering: Bool) {
        printView = view
        self.offersRendering = offersRendering
        contentChoice = view.content.rawValue
        includesTitle = view.includesTitle
        printsHeaderAndFooter = Preferences.printHeaderAndFooter
        super.init(nibName: nil, bundle: nil)
        title = "nvNotes"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let contentPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        contentPopUp.addItems(withTitles: ["Rendered Markdown", "Plain Text"])
        contentPopUp.bind(.selectedIndex, to: self, withKeyPath: #keyPath(contentChoice))

        let titleBox = NSButton(checkboxWithTitle: "Print note title", target: nil, action: nil)
        titleBox.bind(.value, to: self, withKeyPath: #keyPath(includesTitle))

        let headerBox = NSButton(checkboxWithTitle: "Print header and footer", target: nil, action: nil)
        headerBox.bind(.value, to: self, withKeyPath: #keyPath(printsHeaderAndFooter))

        var rows: [[NSView]] = []
        if offersRendering { rows.append([NSTextField(labelWithString: "Print:"), contentPopUp]) }
        rows.append([NSGridCell.emptyContentView, titleBox])
        rows.append([NSGridCell.emptyContentView, headerBox])

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20)
        ])
        // The print panel sizes its sections from the view's frame, not from constraints.
        let fitting = grid.fittingSize
        container.frame = NSRect(x: 0, y: 0, width: max(fitting.width + 40, 400), height: fitting.height + 24)
        preferredContentSize = container.frame.size
        view = container
    }

    // MARK: NSPrintPanelAccessorizing

    nonisolated func keyPathsForValuesAffectingPreview() -> Set<String> {
        ["contentChoice", "includesTitle", "printsHeaderAndFooter"]
    }

    nonisolated func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        MainActor.assumeIsolated {
            var items: [[NSPrintPanel.AccessorySummaryKey: String]] = []
            if offersRendering {
                items.append([.itemName: "Print",
                              .itemDescription: contentChoice == NotePrintContent.rendered.rawValue
                                  ? "Rendered Markdown" : "Plain Text"])
            }
            items.append([.itemName: "Note Title", .itemDescription: includesTitle ? "On" : "Off"])
            items.append([.itemName: "Header and Footer", .itemDescription: printsHeaderAndFooter ? "On" : "Off"])
            return items
        }
    }
}

// MARK: - NotePrintRenderingWait

/// Renders a Markdown note for print off the main thread, and waits for it.
///
/// The two tiers of the static view (`NoteMarkdownPane.show`): a rendering that finishes
/// within `quickWait` is simply returned, with no UI at all; one that takes longer brings
/// up a small modal panel — a spinner and Cancel — until it lands. The panel's run loop
/// keeps the app drawing and answering meanwhile, as an alert does.
@MainActor
enum NotePrintRenderingWait {

    /// How long a rendering may take before the panel appears. The static view's spinner
    /// delay, so the two tiers divide at the same point.
    static let quickWait: TimeInterval = NoteEditorContainer.markdownLoadingDelay

    private static let queue = DispatchQueue(label: "nvNotes.print-rendering", qos: .userInitiated)

    /// The rendering of `body`, or nil if the person canceled.
    static func render(_ body: String, options: NoteMarkdownRenderer.Options,
                       over window: NSWindow?) -> NSAttributedString? {
        let cancellation = NoteMarkdownRenderer.Cancellation()
        let result = Result()
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            result.value = NoteMarkdownRenderer.renderNote(body, options: options, cancellation: cancellation)
            finished.signal()
        }
        // Tier one: quick enough that a brief wait here is all it takes.
        if finished.wait(timeout: .now() + quickWait) == .success { return result.value }

        // Tier two. The rendering's end is told to the modal loop from the main queue,
        // which that loop serves; it cannot arrive before the loop starts, since this
        // code holds the main thread until then. `waiting` keeps a late one — after a
        // cancel — from stopping some other modal session.
        let state = WaitState()
        DispatchQueue.global(qos: .userInitiated).async {
            finished.wait()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if state.waiting { NSApp.stopModal(withCode: .OK) }
                }
            }
        }
        let panel = makePanel(over: window)
        state.waiting = true
        let response = NSApp.runModal(for: panel)
        state.waiting = false
        panel.orderOut(nil)
        guard response == .OK else {
            cancellation.cancel()
            return nil
        }
        return result.value
    }

    /// The rendering, written on the render queue and read only after `finished` says it
    /// is done.
    private final class Result: @unchecked Sendable {
        var value: NSAttributedString?
    }

    @MainActor private final class WaitState {
        var waiting = false
    }

    @MainActor private final class CancelTarget: NSObject {
        @objc func cancel(_ sender: Any?) { NSApp.stopModal(withCode: .abort) }
    }
    private static let cancelTarget = CancelTarget()

    private static func makePanel(over window: NSWindow?) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 104),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Preparing to Print"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)

        let label = NSTextField(labelWithString: "Formatting the Markdown note for printing…")
        let cancel = NSButton(title: "Cancel", target: cancelTarget, action: #selector(CancelTarget.cancel(_:)))
        cancel.keyEquivalent = "\u{1B}"

        let row = NSStackView(views: [spinner, label])
        row.spacing = 8
        let stack = NSStackView(views: [row, cancel])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)

        // Centered over the note's window, in its upper part, where a sheet would be.
        if let window {
            let frame = panel.frame
            panel.setFrameOrigin(NSPoint(x: window.frame.midX - frame.width / 2,
                                         y: window.frame.maxY - frame.height - window.frame.height / 4))
        } else {
            panel.center()
        }
        return panel
    }
}
