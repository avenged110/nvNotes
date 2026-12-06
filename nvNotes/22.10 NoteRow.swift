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

    /// The widest stamp `NoteRowDateFormatter` can produce, measured once in the date's
    /// font and cell: the longest month abbreviation with a two-digit day, and the
    /// longest time. Digits in the system font are tabular, so the day and year chosen
    /// do not change the answer.
    @MainActor private static let dateColumnWidth: CGFloat = {
        let cell = NoteRowLabelCell(textCell: "")
        cell.font = .systemFont(ofSize: Preferences.rowDateFontSize)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var samples = (1...12).compactMap { month in
            calendar.date(from: DateComponents(year: 2026, month: month, day: 28))
        }
        samples += [0, 12].compactMap { hour in
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: hour + 10, minute: 58))
        }
        let strings = samples.map { NoteRowDateFormatter.dateString(for: $0) }
            + samples.map { NoteRowDateFormatter.timeString(for: $0) }
        return strings.map { string -> CGFloat in
            cell.stringValue = string
            return cell.cellSize.width
        }.max().map { ceil($0) } ?? 80
    }()
    private let previewField = NSTextField(labelWithString: "")

    /// The ".txt" / ".md" tag beneath the timestamp, beside the preview. Hidden when the
    /// badge preference excludes this note's format.
    private let badgeView = NoteRowBadgeView()

    /// The preview's trailing edge: at the row's edge, or short of the badge. Exactly one
    /// is active. Two constraints rather than one with a changing constant, and switched
    /// rather than left to the badge's visibility, because a hidden view still takes part
    /// in Auto Layout — a hidden badge must not cost the preview any width.
    private var previewToEdgeConstraint: NSLayoutConstraint?
    private var previewToBadgeConstraint: NSLayoutConstraint?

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

        // A fixed size (see `NoteRowBadgeView`), pinned to the row's trailing edge under
        // the timestamp and centered on the preview's two-line block — so it is in the
        // same place in every row, whatever its label, the title, or the preview. Only
        // the preview's trailing edge answers to it; the row's height does not.
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeView.setContentHuggingPriority(.required, for: .horizontal)
        badgeView.isHidden = true

        addSubview(titleField)
        addSubview(dateField)
        addSubview(previewField)
        addSubview(badgeView)

        let previewToEdge = previewField.trailingAnchor.constraint(
            equalTo: trailingAnchor, constant: -(pad - labelInset))
        let previewToBadge = previewField.trailingAnchor.constraint(
            equalTo: badgeView.leadingAnchor,
            constant: -(Preferences.rowPreviewToBadgeSpacing - labelInset))
        previewToEdgeConstraint = previewToEdge
        previewToBadgeConstraint = previewToBadge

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
            // One width for every stamp — "1:47 AM" and "Nov 12, 2026" alike — so the
            // title's column, which ends where the date's begins, is the same in every row.
            dateField.widthAnchor.constraint(equalToConstant: Self.dateColumnWidth),
            dateField.leadingAnchor.constraint(equalTo: titleField.trailingAnchor, constant: 2),
            dateField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            // Flush with the timestamp's text above it, which sits `labelInset` inside
            // its field.
            badgeView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            badgeView.centerYAnchor.constraint(equalTo: previewField.centerYAnchor),

            previewField.leadingAnchor.constraint(equalTo: leadingAnchor,
                                                  constant: pad - labelInset),
            previewToEdge,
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
    func configure(note: Note, badges: NoteBadgeVisibility) {
        applyBadge(for: note, badges: badges)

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

    /// Shows, hides, or relabels the file-type badge. Separate from `configure` so a
    /// change to the badge preference can be applied to the rows on screen without
    /// reloading them.
    func applyBadge(for note: Note, badges: NoteBadgeVisibility) {
        let kind: NoteRowBadgeView.Kind = note.isMarkdown ? .markdown : .text
        let isShown = badges.shows(kind)
        if badgeView.kind != kind { badgeView.kind = kind }
        if badgeView.isHidden == isShown {
            badgeView.isHidden = !isShown
            // Deactivated before the other is activated, so the two never both hold.
            if isShown {
                previewToEdgeConstraint?.isActive = false
                previewToBadgeConstraint?.isActive = true
            } else {
                previewToBadgeConstraint?.isActive = false
                previewToEdgeConstraint?.isActive = true
            }
        }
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
        badgeView.isOnEmphasizedBackground = backgroundStyle == .emphasized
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

// MARK: - NoteBadgeVisibility

/// Which notes show a file-type badge in the list. Stored by raw value in
/// `Preferences.noteBadgeVisibilityKey`, so reordering the cases cannot reinterpret what
/// someone chose.
///
/// `.off` is never stored or offered: it is what the list uses when Settings' checkbox
/// (`Preferences.showNoteBadgesKey`) is unchecked — see `effective(showing:)`.
enum NoteBadgeVisibility: String, CaseIterable, Identifiable {
    case off = "none"
    case textOnly = "text"
    case markdownOnly = "markdown"
    case all

    var id: String { rawValue }

    /// The choices Settings' menu offers, in its order.
    static let menuChoices: [NoteBadgeVisibility] = [.markdownOnly, .textOnly, .all]

    /// What the list applies: this choice when badges are on, none when they are off. A
    /// stored `.off` (hand-edited, or left from before the checkbox) reads as the default
    /// choice, so checking the box always shows badges.
    func effective(showing isOn: Bool) -> NoteBadgeVisibility {
        guard isOn else { return .off }
        return self == .off ? .markdownOnly : self
    }

    /// The choice as worded in Settings.
    var title: String {
        switch self {
        case .all: return "all notes"
        case .textOnly: return "text notes only"
        case .markdownOnly: return "Markdown notes only"
        case .off: return "no notes"
        }
    }

    func shows(_ kind: NoteRowBadgeView.Kind) -> Bool {
        switch self {
        case .all: return true
        case .textOnly: return kind == .text
        case .markdownOnly: return kind == .markdown
        case .off: return false
        }
    }
}

// MARK: - NoteRowBadgeView

/// The file-type tag in a list row: ".txt" on brown or ".md" on blue, in white. It sits
/// under the timestamp, to the right of the preview.
///
/// Drawn by hand rather than built from a text field with a background: the fill hugs
/// the text more tightly than any control's own insets allow. It is the SAME size for
/// both labels — the wider one's, with the narrower centered in it — so the badge, and
/// the preview text that ends beside it, are in the same place in every row.
///
/// Shadows
/// ───────
/// The fill casts a soft drop shadow and the label a tighter one. Both are drawn in
/// `draw(_:)`, into a layer of the badge's own that is redrawn only when the badge itself
/// changes (`.onSetNeedsDisplay`): scrolling, selecting, and re-rendering the row around
/// it composite the finished bitmap and blur nothing. The shadow needs room outside the
/// fill, so the view is larger than the fill by `Preferences.rowBadgeShadowInsets` — and
/// reports the fill as its alignment rectangle, so Auto Layout places and sizes the fill
/// exactly as it did before there was a shadow.
final class NoteRowBadgeView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var alignmentRectInsets: NSEdgeInsets { Preferences.rowBadgeShadowInsets }

    /// The fill colors are dynamic, and the layer holds them as drawn.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private static let fillShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 1.5
        return shadow
    }()

    private static let labelShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 0.5
        return shadow
    }()

    enum Kind {
        case text
        case markdown

        var label: String {
            switch self {
            case .text: return ".txt"
            case .markdown: return ".md"
            }
        }

        var fill: NSColor {
            switch self {
            case .text: return .systemBrown
            case .markdown: return .systemBlue
            }
        }
    }

    var kind: Kind = .text {
        didSet {
            guard kind != oldValue else { return }
            needsDisplay = true
        }
    }

    /// True on a selected row. The fill is kept — it is what identifies the format — and
    /// outlined, so the blue badge does not dissolve into a blue selection.
    var isOnEmphasizedBackground = false {
        didSet { if isOnEmphasizedBackground != oldValue { needsDisplay = true } }
    }

    /// The timestamp's size, a weight heavier so white-on-color stays legible this small.
    private static let font = NSFont.systemFont(ofSize: Preferences.rowDateFontSize, weight: .semibold)

    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor.white, .shadow: labelShadow
    ]

    /// Each label measured once; there are only two.
    private static let labelSizes: [Kind: NSSize] = [
        .text: (Kind.text.label as NSString).size(withAttributes: attributes),
        .markdown: (Kind.markdown.label as NSString).size(withAttributes: attributes)
    ]

    /// The one size every badge has: the wider label's width, and a line of its type.
    private static let badgeSize: NSSize = {
        let widest = labelSizes.values.map(\.width).max() ?? 0
        let tallest = labelSizes.values.map(\.height).max() ?? 0
        return NSSize(width: ceil(widest) + Preferences.rowBadgeHorizontalPadding * 2,
                      height: ceil(tallest))
    }()

    override var intrinsicContentSize: NSSize { Self.badgeSize }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Preferences.rowBadgeCornerRadius
        // The fill: the view less the room kept for its shadow.
        let bounds = alignmentRect(forFrame: self.bounds)
        let box = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        Self.fillShadow.set()
        kind.fill.setFill()
        box.fill()
        NSGraphicsContext.restoreGraphicsState()

        if isOnEmphasizedBackground {
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                       xRadius: radius, yRadius: radius)
            NSColor.white.withAlphaComponent(0.75).setStroke()
            outline.lineWidth = 1
            outline.stroke()
        }

        let label = Self.labelSizes[kind] ?? .zero
        (kind.label as NSString).draw(
            at: NSPoint(x: bounds.minX + ((bounds.width - label.width) / 2).rounded(),
                        y: bounds.minY + ((bounds.height - label.height) / 2).rounded()),
            withAttributes: Self.attributes)
    }

    override func accessibilityLabel() -> String? {
        kind == .markdown ? "Markdown note" : "Text note"
    }
}

// MARK: - NoteRowDateFormatter

/// Formats the trailing "last modified" stamp.
///
/// Two formats, chosen by age: a time for today's notes, a date for everything else — so
/// "2:41 PM" distinguishes today's notes from each other where a repeated "Aug 27, 2026"
/// would not. Formatters are cached; this runs once per visible row on every reload. The
/// rows on screen are re-dated when the day turns — see `NotesListView`.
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
    /// comparisons. "Today" is `CurrentDay`'s, the same value that makes the list re-date
    /// its rows at midnight, so the two cannot disagree about which day it is.
    private static var dayStart: Date = .distantFuture
    private static var dayEnd: Date = .distantPast

    static func string(for date: Date) -> String {
        let today = CurrentDay.shared.today
        if today != dayStart {
            dayStart = today
            dayEnd = Calendar.autoupdatingCurrent.date(byAdding: .day, value: 1, to: today) ?? today
        }

        if date >= dayStart && date < dayEnd {
            return timeFormatter.string(from: date)
        }
        return dateFormatter.string(from: date)
    }

    /// Each format on its own, for measuring the column the stamp sits in.
    static func timeString(for date: Date) -> String { timeFormatter.string(from: date) }
    static func dateString(for date: Date) -> String { dateFormatter.string(from: date) }
}
