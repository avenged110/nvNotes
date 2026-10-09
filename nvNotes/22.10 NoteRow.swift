// MARK: - NoteRow.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The cell for one notes-list row: three AppKit labels, laid out by hand.
//
//   ┌────────────────────────────────────────────────┐
//   │ Meeting Notes                    Aug 27, 2026  │  ← title (bold) + modified date
//   │ Discussed the migration plan and agreed to     │  ← preview line 1
//   │ revisit the schedule in two weeks. Action…     │  ← preview line 2, tail-truncated
//   └────────────────────────────────────────────────┘
//
// Double-clicking a row — or Rename from its contextual menu — makes the title label
// editable in place; see "Renaming" below and 22.00 NotesListView.swift.
//
// NSTableCellView, not hosted SwiftUI
// ───────────────────────────────────
// AppKit draws the selection highlight inside the table's own drawing pass. Hosted
// SwiftUI content cannot join that pass — it re-renders asynchronously on reload — so the
// highlight and the text color land on different frames and one visibly lags the other.
//
// The native mechanism has no such seam: `NSTableRowView` pushes `backgroundStyle` down to
// its cell views while drawing the selection, and `NSTextFieldCell` resolves the dynamic
// label colors against that style at draw time — same pass, same state, as the highlight.
// Nothing here sets a color on selection change or is even told one happened; the labels
// get their semantic colors once, at construction.
//
// The same draw-time mechanism gives the preview and date their SELECTED colors: a
// selected row should read as one solid block, so `NoteRowLabelCell` reports `labelColor`
// whenever its background style is emphasized. Every label asks exactly one question —
// `backgroundStyle` — and asks it while drawing; a rule keyed to SELECTION rather than
// emphasis would not get redrawn when an unemphasized row is deselected, and would keep
// its selected color.
//
// Renaming, without the text moving
// ─────────────────────────────────
// The rename field IS the title label — the same NSTextField, with `isEditable` switched
// on. But one NSTextField is drawn by two engines: `NSStringDrawing` as a label, TextKit
// (in the field editor) while typing, each with its own insets. `NoteTitleFieldCell`
// computes ONE rect from integers and gives it to both states: it draws the static title
// into that rect itself, and hands the field editor the same rect with container inset
// and line-fragment padding zeroed. The rect is exactly one line tall, so there is no
// vertical slack to center differently within, and nothing is measured against a bezel or
// scrollability flag.
//
// The field's FRAME is `rowTitleEditBezelPadding` larger than the title band on every
// side — the ring the box is drawn into — and the rect above is inset by that amount, so
// the box appears around text that has not moved. The box is drawn BY the cell
// (`isBezeled` is never on): a rename always happens on the selected row, so a stock bezel
// would let the accent highlight through, and `NSTextFieldCell` also positions the field
// editor differently once bezeled.

import AppKit

// MARK: - NoteRowCell

/// One row of the notes list. Reused across rows via NSTableView's cell-reuse queue.
final class NoteRowCell: NSTableCellView, NSTextFieldDelegate {

    static let reuseIdentifier = NSUserInterfaceItemIdentifier("NoteRowCell")

    // MARK: Subviews

    /// The title, which doubles as the inline rename field. See the file header.
    private let titleField = NSTextField(frame: .zero)
    private let dateField = NSTextField(labelWithString: "")
    private let previewField = NSTextField(labelWithString: "")

    // MARK: Displayed State
    //
    // Tracked so `configure` can skip unchanged assignments — an NSTextField invalidates
    // layout on every `stringValue` assignment whether or not the string differs.

    private var currentNoteID: UUID?
    private var currentTitle: String?
    private var currentPreview: String?
    private var currentDateText: String?

    // MARK: Rename Callbacks

    /// Called with the field's text when an edit ends by any route. The row is not renamed
    /// here — the coordinator owns that, because it also owns the note.
    var onCommitTitle: (@MainActor (String) -> Void)?
    /// Called when an edit is abandoned with Escape.
    var onCancelTitle: (@MainActor () -> Void)?

    /// True between `beginEditing()` and the edit resolving. Also the at-most-once guard
    /// on resolution: Return, Escape, and losing focus can each end one edit, and any of
    /// them may fire after another already has — `endEditing()` clears this FIRST, so a
    /// late arrival finds nothing to resolve. Keeps the title label out of the
    /// selected-content color treatment while it is a field with its own white interior.
    private(set) var isEditingTitle = false

    // MARK: - Construction

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildSubviews()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func buildSubviews() {
        let pad = Preferences.rowHorizontalPadding
        let vpad = Preferences.rowVerticalPadding
        let bezel = Preferences.rowTitleEditBezelPadding
        // Pulls the date and preview frames out by the amount `NSTextFieldCell` will inset
        // their text, so all three labels put their GLYPHS on the `pad` column rather than
        // their frames. See `NoteRowLabelCell.textInset`.
        let labelInset = NoteRowLabelCell.textInset

        // ── Title / rename field ─────────────────────────────────────────────────
        titleField.cell = NoteTitleFieldCell(textCell: "")
        titleField.delegate = self
        titleField.font = .systemFont(ofSize: Preferences.rowTitleFontSize, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.usesSingleLineMode = true
        titleField.cell?.wraps = false
        // Set once, for both states. Scrollable lets a title longer than the field be
        // panned through while renaming; it has no effect on the label state, since
        // `NoteTitleFieldCell` draws and truncates the static title itself.
        titleField.cell?.isScrollable = true
        titleField.alignment = .natural
        titleField.focusRingType = .default
        titleField.translatesAutoresizingMaskIntoConstraints = false
        applyDisplayAppearanceToTitleField()

        // ── Modified date ────────────────────────────────────────────────────────
        // The cell is replaced before anything else is assigned, because the properties
        // below live ON the cell and a later swap would discard them.
        dateField.cell = NoteRowLabelCell(textCell: "")
        dateField.isEditable = false
        dateField.isSelectable = false
        dateField.font = .systemFont(ofSize: Preferences.rowDateFontSize)
        // Secondary, like the preview: the same color whether or not the row is selected,
        // except on an EMPHASIZED row, where `NoteRowLabelCell` promotes it along with the
        // preview in the pass that draws the highlight. (The accent color needed a
        // selection-keyed special case that went stale on deselect.)
        dateField.textColor = .secondaryLabelColor
        dateField.lineBreakMode = .byClipping
        dateField.usesSingleLineMode = true
        dateField.alignment = .right
        dateField.translatesAutoresizingMaskIntoConstraints = false
        // The date must never be the part that gets truncated — the title absorbs the
        // pressure.
        dateField.setContentCompressionResistancePriority(.required, for: .horizontal)
        dateField.setContentHuggingPriority(.required, for: .horizontal)

        // ── Preview ──────────────────────────────────────────────────────────────
        previewField.cell = NoteRowLabelCell(textCell: "")
        previewField.isEditable = false
        previewField.isSelectable = false
        previewField.font = .systemFont(ofSize: Preferences.rowPreviewFontSize)
        previewField.textColor = .secondaryLabelColor
        previewField.maximumNumberOfLines = Preferences.rowPreviewLineCount
        previewField.lineBreakMode = .byTruncatingTail
        previewField.cell?.wraps = true
        previewField.alignment = .natural
        previewField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleField)
        addSubview(dateField)
        addSubview(previewField)

        // Each frame below is expressed as the column its TEXT should land on, adjusted by
        // whatever the drawing cell takes back: `bezel` for the title (whose cell draws
        // its own glyphs and is inflated by `bezel` to hold the rename box), `labelInset`
        // for the date and preview (whose cells do not). This puts the preview's first
        // character directly under the title's.
        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad - bezel),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: vpad - bezel),
            titleField.heightAnchor.constraint(
                equalToConstant: Preferences.rowTitleLineHeight + bezel * 2),

            dateField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(pad - labelInset)),
            dateField.leadingAnchor.constraint(
                greaterThanOrEqualTo: titleField.trailingAnchor, constant: 4),
            dateField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            previewField.leadingAnchor.constraint(equalTo: leadingAnchor,
                                                  constant: pad - labelInset),
            previewField.trailingAnchor.constraint(equalTo: trailingAnchor,
                                                   constant: -(pad - labelInset)),
            previewField.topAnchor.constraint(
                equalTo: topAnchor,
                constant: vpad + Preferences.rowTitleLineHeight + Preferences.rowTitleToPreviewSpacing),
            previewField.heightAnchor.constraint(
                equalToConstant: Preferences.rowPreviewLineHeight * CGFloat(Preferences.rowPreviewLineCount))
        ])

        // The row supplies the width; the title must yield to the date rather than push it
        // off the end.
        titleField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    // MARK: - Configuration

    /// Applies `note` to the row's labels, assigning only what actually changed.
    func configure(note: Note) {
        // Derived once, up front: used for both the change comparison and the display, so
        // the two can never disagree about what is shown.
        let dateText = NoteRowDateFormatter.string(for: note.modificationDate)
        let isNewNote = currentNoteID != note.id

        // A cell recycled onto a different note cannot carry an edit session with it.
        if isNewNote && isEditingTitle { cancelEditingWithoutCommitting() }

        // The field editor holds the authoritative text while a rename is in progress;
        // overwriting it from the model would discard what is being typed.
        if (isNewNote || currentTitle != note.title) && !isEditingTitle {
            titleField.stringValue = note.title
        }
        if isNewNote || currentDateText != dateText { dateField.stringValue = dateText }
        if isNewNote || currentPreview != note.preview { previewField.stringValue = note.preview }

        currentNoteID = note.id
        currentTitle = note.title
        currentDateText = dateText
        currentPreview = note.preview
    }

    // MARK: - Selected-Content Colors

    /// Forwards the row's background style to every label.
    ///
    /// `NSTableCellView` propagates it only to its `textField`/`imageView` outlets; these
    /// three labels are the cell's own. Each cell then resolves `labelColor` and friends
    /// against the style at DRAW time, in the same pass that fills the selection. See the
    /// file header.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyBackgroundStyleToLabels() }
    }

    private func applyBackgroundStyleToLabels() {
        // The title is excluded while being renamed: it then has its own light interior,
        // and selected-content white text would be invisible against it.
        titleField.cell?.backgroundStyle = isEditingTitle ? .normal : backgroundStyle
        dateField.cell?.backgroundStyle = backgroundStyle
        previewField.cell?.backgroundStyle = backgroundStyle
    }

    // MARK: - Renaming

    /// Turns the title label into an editable field and gives it the keyboard.
    ///
    /// Safe to call on a cell that is already editing — it is then a no-op, which matters
    /// because the table re-applies the edit state whenever an edited row is reconfigured.
    func beginEditing() {
        guard !isEditingTitle else { return }
        isEditingTitle = true

        titleField.isEditable = true
        titleField.isSelectable = true
        // The field's own bezel is NOT turned on: `NSTextFieldCell` insets the field
        // editor once bezeled, which would shift the title as the box appears.
        // `NoteTitleFieldCell` draws the box itself, and nothing AppKit measures changes
        // between the two states.
        titleField.isBezeled = false
        titleField.isBordered = false
        titleField.drawsBackground = false
        titleField.textColor = .labelColor
        // The cell stops drawing the static title while this is set; the field editor is
        // about to be laid over the same rect and would otherwise be drawing on top of it.
        titleCell?.isEditingTitle = true
        applyBackgroundStyleToLabels()

        // The cell view is already in the window by the time a row can be double- or
        // context-clicked, so no retry machinery is needed here.
        unsafe window?.makeFirstResponder(titleField)
        // Selecting the existing value means typing replaces it; a click still places an
        // insertion point.
        titleField.currentEditor()?.selectAll(nil)
    }

    /// Ends the edit the way Return does: the field editor's text is reported as a commit
    /// and the row goes back to being a label.
    ///
    /// Behind File ▸ Rename used as a toggle. The field editor holds the authoritative
    /// text until editing ends, so it is read rather than the cell.
    func commitEditing() {
        commit(titleField.currentEditor()?.string ?? titleField.stringValue)
    }

    /// Resolves the edit as a commit of `value`, at most once per edit session. Every
    /// route that commits — Return, ⌘R, and the deferred end-of-editing on a click away —
    /// lands here.
    private func commit(_ value: String) {
        guard isEditingTitle else { return }
        endEditing()
        onCommitTitle?(value)
    }

    /// Returns the title to being a plain label. Does not commit or cancel — the caller
    /// has already decided which of those happened.
    func endEditing() {
        guard isEditingTitle else { return }
        isEditingTitle = false
        titleCell?.isEditingTitle = false
        applyDisplayAppearanceToTitleField()
        applyBackgroundStyleToLabels()
    }

    /// Ends an edit session without reporting it, for a cell being recycled out from under
    /// one. The in-progress text is discarded rather than committed: a rename the person
    /// never confirmed should not be applied because the row happened to scroll away.
    private func cancelEditingWithoutCommitting() {
        endEditing()
        if let title = currentTitle { titleField.stringValue = title }
    }

    /// The title as a plain label: no bezel, no editing, no background of its own.
    ///
    /// Nothing about the TEXT is touched here — where the title is drawn and whether it is
    /// truncated are `NoteTitleFieldCell`'s decisions, made the same way in both states.
    private func applyDisplayAppearanceToTitleField() {
        titleField.isEditable = false
        titleField.isSelectable = false
        titleField.isBezeled = false
        titleField.isBordered = false
        titleField.drawsBackground = false
        titleField.textColor = .labelColor
    }

    private var titleCell: NoteTitleFieldCell? { titleField.cell as? NoteTitleFieldCell }

    // MARK: NSTextFieldDelegate

    func controlTextDidEndEditing(_ obj: Notification) {
        // Clicking away commits rather than discards, as macOS list-renames do.
        //
        // Deferred one main-queue turn: this notification is posted synchronously while
        // AppKit tears the field editor down, and the handler mutates the store. Safe
        // because resolution is idempotent.
        let value = titleField.stringValue
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.commit(value) }
        }
    }

    func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            // The field editor holds the authoritative text until editing ends, so read it
            // rather than the cell.
            commit(textView.string)
            return true

        case #selector(NSResponder.cancelOperation(_:)):
            guard isEditingTitle else { return true }
            cancelEditingWithoutCommitting()
            onCancelTitle?()
            return true

        default:
            return false
        }
    }
}

// MARK: - NoteRowLabelCell

/// The cell for the row's date and preview labels, whose text color depends on
/// `backgroundStyle` — computed at DRAW time, in the same pass that fills the highlight,
/// so there is no second update to race it. See the file header.
///
/// AppKit maps `secondaryLabelColor`/`tertiaryLabelColor` onto dimmed selected-content
/// variants, so on a selected row the preview and date would stay grayed against the
/// accent fill. This makes both primary instead, so a selected row reads as one solid
/// block. The setter records the unselected color (what `buildSubviews` assigns).
///
/// `backgroundStyle` reports EMPHASIS, not selection: a selected row is `.normal` the
/// moment focus leaves it, indistinguishable from unselected — which is right, since both
/// labels are `secondaryLabelColor` then. A rule keyed to selection would go stale on
/// deselect of an unemphasized row, which triggers no redraw.
private final class NoteRowLabelCell: NSTextFieldCell {

    /// The color to draw with when the row is not selected.
    private var unselectedTextColor: NSColor = .secondaryLabelColor

    /// How far inside its frame `NSTextFieldCell` starts drawing text, horizontally.
    ///
    /// The title is drawn by `NoteTitleFieldCell` flush with its rect, while these labels
    /// go through `NSTextFieldCell`'s ordinary path, which applies `NSTextContainer`'s
    /// default 2pt `lineFragmentPadding`. Two frames on the same column therefore put
    /// their text on different columns unless the date and preview frames are pulled in by
    /// this amount in `buildSubviews`. It is not reachable through
    /// `drawingRect(forBounds:)`, so the compensation goes on the frames.
    static let textInset: CGFloat = 2

    override var textColor: NSColor? {
        get {
            // `labelColor`, not a literal white: a system label color resolves correctly
            // in every appearance (increased-contrast, light-on-dark) against the
            // background style.
            if backgroundStyle == .emphasized { return .labelColor }
            return unselectedTextColor
        }
        set { unselectedTextColor = newValue ?? .secondaryLabelColor }
    }
}

// MARK: - NoteTitleFieldCell

/// The title label's cell. It draws the static title itself, in the same rect it hands
/// the field editor, so entering and leaving a rename cannot move the text.
///
/// A label (`NSStringDrawing`) and a title being edited (TextKit in the field editor)
/// each have their own idea of where the text belongs — a bezel inset, a 2pt
/// line-fragment padding, an independent vertical centering. This cell computes one rect,
/// `drawingRect(forBounds:)`, from integers:
///
///   • horizontally, inset by `Preferences.rowTitleEditBezelPadding` (the ring the box is
///     drawn into, which the field's frame is large enough to pay for);
///   • vertically, a band exactly `lineHeight` tall, on rounded pixels.
///
/// Both states get that rect and nothing else: the label draws with
/// `.usesLineFragmentOrigin` (zero line-fragment padding, first glyph at `rect.minX`);
/// the field editor gets the same rect with `textContainerInset` and `lineFragmentPadding`
/// zeroed. The band being exactly one line removes the vertical question entirely.
///
/// `isEditingOrSelecting` guards against the inset being applied twice — AppKit calls
/// back into `drawingRect` from inside `super.select`/`super.edit`.
private final class NoteTitleFieldCell: NSTextFieldCell {

    /// AppKit's default `NSTextContainer.lineFragmentPadding`, restored on end of editing.
    private static let defaultLineFragmentPadding: CGFloat = 2

    private var isEditingOrSelecting = false

    /// Set by `NoteRowCell` around a rename. The static title is not drawn while it is set:
    /// the field editor covers the same rect, and drawing under it would show through the
    /// editor's own selection highlight.
    var isEditingTitle = false {
        didSet { unsafe controlView?.needsDisplay = true }
    }

    /// Total width and height this cell's horizontal inset consumes, over and above the
    /// text itself. Used only to report the field's intrinsic size; see `cellSize`.
    private static var insetExtent: CGFloat { Preferences.rowTitleEditBezelPadding * 2 }

    /// One line of the cell's font, rounded up. `NSLayoutManager.defaultLineHeight(for:)`
    /// is the number TextKit uses to size a line fragment, so the label band and the field
    /// editor's first line are exactly the same height.
    private var lineHeight: CGFloat {
        guard let font else { return Preferences.rowTitleLineHeight }
        return ceil(NoteTitleFieldCell.layoutMetrics.defaultLineHeight(for: font))
    }

    /// A layout manager kept only to answer `defaultLineHeight(for:)`; never attached to
    /// anything.
    private static let layoutMetrics = NSLayoutManager()

    // MARK: The One Rect

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        if isEditingOrSelecting { return rect }
        let pad = Preferences.rowTitleEditBezelPadding
        let height = lineHeight
        return NSRect(x: (rect.minX + pad).rounded(),
                      y: (rect.midY - height / 2).rounded(),
                      width: max(0, (rect.width - pad * 2).rounded(.down)),
                      height: height)
    }

    // MARK: Drawing

    // The rename box, drawn here rather than by AppKit's bezel. A rename only starts on the
    // selected row, so the field sits on a solid accent fill that a stock bezel would let
    // through; and `NSTextFieldCell` insets the field editor once bezeled, which would
    // shift the text. A never-bezeled cell that fills and borders itself avoids both.
    // `textBackgroundColor` matches every other text field in the app, and the fill covers
    // the whole frame so there is no accent-colored seam.
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        if isEditingTitle {
            let box = NSBezierPath(roundedRect: cellFrame.insetBy(dx: 0.5, dy: 0.5),
                                   xRadius: Self.chromeCornerRadius,
                                   yRadius: Self.chromeCornerRadius)
            NSColor.textBackgroundColor.setFill()
            box.fill()
            // Accent-colored border: the focus indication the suppressed bezel would have
            // given.
            NSColor.controlAccentColor.setStroke()
            box.lineWidth = 1
            box.stroke()
        }
        super.draw(withFrame: cellFrame, in: controlView)
    }

    /// Corner radius of the rename box. Matches the small-control radius macOS uses for
    /// text fields at this size.
    private static let chromeCornerRadius: CGFloat = 4

    /// Draws the title, tail-truncated, at the one rect.
    ///
    /// Replaces `NSTextFieldCell`'s interior drawing rather than adjusting it. The rect is
    /// taken from the CONTROL's bounds, not `cellFrame`: `NSCell` is inconsistent about
    /// which rect it hands `drawInterior` (some paths pass `drawingRect` already applied),
    /// so insetting whatever arrives would inset once or twice depending on the call path.
    /// The cell fills its field, so the control's bounds are the cell frame, and deriving
    /// from them applies the inset exactly once — on the same rect `select`/`edit` get.
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard !isEditingTitle else { return }
        let title = stringValue
        guard !title.isEmpty, let font else { return }
        let bounds = controlView.bounds

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .natural

        // The selected-content resolution `NSTextFieldCell` would have done, done here
        // because the drawing is. Reads `backgroundStyle`, pushed down by `NSTableRowView`
        // for this pass — same timing as the date and preview. See the file header.
        let color: NSColor = backgroundStyle == .emphasized
            ? .alternateSelectedControlTextColor
            : (textColor ?? .labelColor)

        NSAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]).draw(with: drawingRect(forBounds: bounds),
                options: [.usesLineFragmentOrigin],
                context: nil)
    }

    // MARK: Intrinsic Size
    //
    // `cellSize` measures the TEXT, and Auto Layout sizes the field to it. It must add
    // back the horizontal inset `drawingRect` takes away, or the field is laid out too
    // narrow and the title truncates early.

    override var cellSize: NSSize {
        var size = super.cellSize
        size.width += Self.insetExtent
        return size
    }

    override func cellSize(forBounds rect: NSRect) -> NSSize {
        var size = super.cellSize(forBounds: drawingRect(forBounds: rect))
        size.width += Self.insetExtent
        return size
    }

    // MARK: Editing

    override func select(withFrame rect: NSRect,
                         in controlView: NSView,
                         editor: NSText,
                         delegate: Any?,
                         start selStart: Int,
                         length selLength: Int) {
        // From the control's bounds, for the reason given on `drawInterior`.
        let adjusted = drawingRect(forBounds: controlView.bounds)
        prepareFieldEditor(editor)
        isEditingOrSelecting = true
        super.select(withFrame: adjusted, in: controlView, editor: editor,
                     delegate: delegate, start: selStart, length: selLength)
        isEditingOrSelecting = false
        normalizeFieldEditor(editor)
    }

    override func edit(withFrame rect: NSRect,
                       in controlView: NSView,
                       editor: NSText,
                       delegate: Any?,
                       event: NSEvent?) {
        // From the control's bounds, for the reason given on `drawInterior`.
        let adjusted = drawingRect(forBounds: controlView.bounds)
        prepareFieldEditor(editor)
        isEditingOrSelecting = true
        super.edit(withFrame: adjusted, in: controlView, editor: editor,
                   delegate: delegate, event: event)
        isEditingOrSelecting = false
        normalizeFieldEditor(editor)
    }

    /// Restores the shared window-wide field editor for the next control that borrows it,
    /// but deferred one run-loop turn: restoring synchronously would move the text two
    /// points for one frame, since AppKit calls this while the editor is still on screen.
    /// The guard skips the restore unless the editor is genuinely idle by then — another
    /// row may already have claimed it.
    override func endEditing(_ textObj: NSText) {
        super.endEditing(textObj)
        guard let textView = textObj as? NSTextView else { return }
        DispatchQueue.main.async {
            guard unsafe textView.superview == nil else { return }
            textView.textContainerInset = NSSize(width: 0, height: 0)
            unsafe textView.textContainer?.lineFragmentPadding = Self.defaultLineFragmentPadding
            textView.drawsBackground = false
        }
    }

    /// Re-applies the field editor settings that `super.select`/`super.edit` undo.
    ///
    /// `NSTextFieldCell` reassigns the container's padding to its 2pt default inside those
    /// methods, so zeroing beforehand does not stick; it is zeroed again here, after them.
    private func normalizeFieldEditor(_ editor: NSText) {
        guard let textView = editor as? NSTextView else { return }
        textView.textContainerInset = NSSize(width: 0, height: 0)
        unsafe textView.textContainer?.lineFragmentPadding = 0
    }

    private func prepareFieldEditor(_ editor: NSText) {
        guard let textView = editor as? NSTextView else { return }
        textView.textContainerInset = NSSize(width: 0, height: 0)
        unsafe textView.textContainer?.lineFragmentPadding = 0
        // The shared field editor arrives configured for whoever used it last. It must
        // paint its own interior: it covers the middle of the fill drawn in
        // `draw(withFrame:in:)`, and a transparent editor would let the row's accent
        // highlight through where the text is.
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
    }
}

// MARK: - NoteRowDateFormatter

/// Formats the trailing "last modified" stamp.
///
/// Two formats, chosen by age: a time for today's notes, a date for everything else — so
/// "2:41 PM" distinguishes today's notes from each other where a repeated "Aug 27, 2026"
/// would not. Formatters are cached; this runs once per visible row on every reload.
@MainActor
enum NoteRowDateFormatter {

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "h:mm a"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMM d, yyyy"
        return f
    }()

    /// Start of the current day, and the instant that answer stops being true.
    ///
    /// `Calendar.current.isDateInToday(_:)` measures at 4.9µs — three times what formatting
    /// costs — and ran once per visible row per reload. The answer changes at most once a
    /// day, so it is resolved into a pair of instants and the test becomes two
    /// comparisons. `Calendar.current` is re-read when the window lapses (it is a
    /// snapshot), so a locale/calendar/time-zone change is picked up at the next day
    /// boundary.
    private static var dayStart: Date = .distantFuture
    private static var dayEnd: Date = .distantPast

    static func string(for date: Date) -> String {
        if date < dayStart || date >= dayEnd { refreshDayWindowIfNeeded(for: date) }

        if date >= dayStart && date < dayEnd {
            return timeFormatter.string(from: date)
        }
        return dateFormatter.string(from: date)
    }

    /// Recomputes today's bounds only when the cached window has actually expired against
    /// the clock, so an old note falling outside the window on every call does not rebuild
    /// it each time.
    private static func refreshDayWindowIfNeeded(for date: Date) {
        let now = Date()
        guard now < dayStart || now >= dayEnd else { return }
        let calendar = Calendar.current
        dayStart = calendar.startOfDay(for: now)
        dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
    }
}
