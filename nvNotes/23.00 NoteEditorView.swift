// MARK: - NoteEditorView.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The note body, on the right side of the window.
//
// NSTextView in its OWN NSScrollView, not a hosted SwiftUI tree
// ────────────────────────────────────────────────────────────
// NSTextView is a scroll-view CLIENT: TextKit lays out only the text intersecting the
// visible rect, so a long note costs the same to display as a short one. Nesting it inside
// a hosting view inside another scroll view severs that — the text view is handed an
// unbounded height and lays out the whole document on every change. So the editor keeps
// the standard NSScrollView → NSClipView → NSTextView arrangement.
//
// Hyperlinks
// ──────────
// A URL anywhere in a note is underlined, drawn in the accent color, and opens in the
// default browser on a click. No per-link contextual menu: a note is plain text with
// nowhere to record "this URL is not a link", so any un-linking would only last as long
// as the note stayed open. Recognition is a single global on/off preference,
// `Preferences.recognizeHyperlinksKey` (Settings ▸ General). The `.link` attribute is applied
// to the text view's storage only; the file on disk stays plain text.
//
// TextKit 1, deliberately
// ───────────────────────
// `NSTextView(usingTextLayoutManager: false)`. The editor was TextKit 2, and the find
// highlight is why it is not.
//
// Highlighting a match without altering the note means attributes that live beside the
// text rather than in it. TextKit 1 calls those TEMPORARY attributes, and setting or
// removing one invalidates the affected range's display as a side effect — so a highlight
// appears when it is added and is gone when it is removed, with nothing to co-ordinate.
// This is what TextEdit does, and what nvALT does (`LinkingEditor.m`), and neither has
// ever shown a stale highlight.
//
// TextKit 2's equivalent, `NSTextLayoutManager` rendering attributes, does not invalidate
// anything. An attribute is resolved into a layout fragment when the fragment is laid
// out, and changing the map afterwards does not change what is already on screen — which
// left matches lit after the find bar closed until something unrelated forced a relayout.
// Every documented way to force one is either ineffective, destructive, or unavailable
// under NSTextView; `NoteFindHighlighter`'s header records what each one actually did when
// measured. Correctness of the thing on screen beats the layout system it is drawn by.
//
// The document height is never left to lazy layout
// ─────────────────────────────────────────────────
// TextKit 1 lays out lazily, and the text view's height only reflects text that has
// actually been laid out. Left alone, that shows in the scroll bar:
//
//   - With `allowsNonContiguousLayout` on, the height of text not yet laid out is an
//     ESTIMATE, revised as scrolling brings each stretch into view. Every revision changes
//     the document height and the knob resizes and jumps to match.
//   - With it off, layout runs through the visible rect and the rest is filled in by
//     background layout on idle run-loop turns. The height trails the scrolling: the knob
//     reaches the bottom while the note keeps going, then grows in steps as the background
//     pass catches up.
//
// The text itself looks right either way, because the visible region is always genuinely
// laid out; only the total height is a moving target. So `NoteTextView.ensureFullLayout`
// lays the whole note out at every point the height can go stale — after a body is
// seeded, after each edit, and when the width changes and everything re-wraps — and the
// knob only ever moves because the note was scrolled.
//
// Non-contiguous layout stays ON for what it does AFTER that full pass: an edit that adds
// or removes a line shifts the line fragments below it instead of laying them out again.
// Measured on a 600 KB note, the post-edit call costs 0.0 ms; with contiguous layout the
// same edit relaid the rest of the note in 65 ms, a cost that grows with the note.
//
// The full pass itself is ~230 ms per MB of plain text, and even 150 ms is a pause a
// person feels on open. So none of it is synchronous beyond a time box: the pass runs in
// `Preferences.sliceTimeBudget` slices, yielding to the run loop between them. A
// small note finishes inside the first slice and is exact from its first frame; a large
// one appears at once with the visible region laid out by the text view itself, its knob
// at the estimated height for the fraction of a second the pass takes, and exact for good
// after that.
//
// Nothing else walks the whole note on open either: the URL scan (`NoteLinkDetector`,
// ~110 ms per MB) is sliced the same way — see `Coordinator.scanLinksProgressively`.
//
// Scroll position, remembered as a CHARACTER INDEX
// ────────────────────────────────────────────────
// With `Preferences.rememberScrollPositions` on, a note reopens at the line it was left
// on. What is remembered (`NoteScrollPositions`, in memory for the session) is the index
// of the character at the top of the visible rect, not a pixel offset — and the estimate
// business above is why. A pixel offset taken against the note's final height and applied
// against the estimated height a large note opens with lands on the wrong line, then
// drifts as the sliced pass corrects the height; a width change between visits re-wraps
// everything and moves it again. A character index survives both: on restore, the line
// fragment holding it is asked for, TextKit lays out through that point on the way to
// answering (the same lazy layout scrolling there by hand would do), and the clip view is
// put at that line. That happens in `setFrameSize` on the first nonzero width — after the
// scroll view has tiled, before anything has drawn — so there is no frame at the top for a
// second frame to jump away from.

import AppKit
import SwiftUI

// MARK: - NoteEditorView

struct NoteEditorView: View {
    @Environment(NoteStore.self) private var store

    /// Read here so toggling the setting in the Settings window invalidates this body and
    /// reaches `updateNSView`.
    @AppStorage(Preferences.preferLightBodyKey) private var preferLightBody = false

    /// Same reason. Defaults to true to match the registered default — the `@AppStorage`
    /// fallback applies before defaults are registered, so `false` here would blink the
    /// links off on the first frame.
    @AppStorage(Preferences.recognizeHyperlinksKey) private var recognizeHyperlinks = true

    /// View ▸ Make Text Bigger / Normal Size / Smaller. Read here, as the two above
    /// are, so a change reaches the open note at once. Clamped where it is used.
    @AppStorage(Preferences.noteTextSizeKey) private var textSize = Double(Preferences.bodyFontSize)

    var body: some View {
        if store.sourceFolderState == .ready, let note = store.selectedNote {
            NoteEditorRepresentable(note: note,
                                    store: store,
                                    externalEditToken: store.externalEditToken,
                                    preferLightBody: preferLightBody,
                                    recognizeHyperlinks: recognizeHyperlinks,
                                    textSize: Preferences.clampedNoteTextSize(textSize),
                                    checksSpelling: store.isSpellCheckingEnabled(for: note))
                // The note's identity keys the representable, so selecting a different
                // note builds a fresh editor — the undo stack, insertion point, and scroll
                // position never carry across notes. Its format is in the key too: a
                // conversion keeps the note but adds or removes the Markdown view bar,
                // which is installed only when the editor is built. `noteFormatRevision`
                // is read so a conversion re-evaluates this body at all — `Note` is not
                // observable, and the selection is still the same object.
                .id(EditorIdentity(noteID: note.id, isMarkdown: note.isMarkdown,
                                   formatRevision: store.noteFormatRevision))
        } else {
            EmptyEditorPlaceholder()
        }
    }
}

/// What keys the editor: see `NoteEditorView.body`.
private struct EditorIdentity: Hashable {
    let noteID: UUID
    let isMarkdown: Bool
    let formatRevision: Int
}

// MARK: - EmptyEditorPlaceholder

/// Every state in which the body area has no note to show — the ONLY place in the app that
/// explains an empty library (the sidebar shows a blank list; see the MainView header).
///
/// All cases use the same fixed-height `PlaceholderView`, so switching between them never
/// shifts the glyph and title.
private struct EmptyEditorPlaceholder: View {
    @Environment(NoteStore.self) private var store

    var body: some View {
        Group {
            switch store.sourceFolderState {

            case .none:
                PlaceholderView(
                    systemImage: "folder.fill.badge.plus",
                    title: "No Folder Selected",
                    description: "Select a folder in which to store your notes in Settings.")

            case .missing:
                PlaceholderView(
                    systemImage: "folder.fill.badge.questionmark",
                    title: "Folder Unavailable",
                    description: "Your selected notes folder could not be accessed. Re-add it or select another in Settings.")

            case .ready:
                let ready = readyState
                PlaceholderView(systemImage: ready.symbol,
                                title: ready.title,
                                description: ready.description)
            }
        }
        .padding(.horizontal, Preferences.bodyHorizontalInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - The Folder-Is-Fine Cases

    /// The three things a readable folder can have nothing to show for, decided once — as
    /// one value, so the glyph, title, and description cannot describe different states.
    private var readyState: (symbol: String, title: String, description: String?) {
        if !store.searchText.isEmpty && store.filteredNotes.isEmpty {
            return ("magnifyingglass", "No Matching Notes",
                    "Press Return to create a new note with this title.")
        }
        if store.allNotes.isEmpty {
            return ("note.text.badge.plus", "No Notes",
                    "Press ⌘N, or enter a title in the search field and press Return.")
        }
        return ("note.text", "No Note Selected", nil)
    }
}

// MARK: - NoteEditorRepresentable

// Internal rather than private only so the tests can build its coordinator.
struct NoteEditorRepresentable: NSViewRepresentable {

    let note: Note
    let store: NoteStore

    /// `NoteStore.externalEditToken`. `Note` is not observable, so a file rewritten by
    /// another app changes nothing SwiftUI notices; reading this in `NoteEditorView.body`
    /// registers the dependency, and `updateNSView` compares it against the last value it
    /// acted on to know whether the body can have changed underneath it at all.
    let externalEditToken: Int

    /// Whether the body is pinned to the light appearance. See `applyBodyAppearance`.
    let preferLightBody: Bool

    /// Whether URLs in the body are marked up as links. See `Preferences.recognizeHyperlinksKey`.
    let recognizeHyperlinks: Bool

    /// The body's text size. See `Preferences.noteTextSize`.
    let textSize: CGFloat

    /// Whether spelling is checked as you type in THIS note. See
    /// `NoteStore.isSpellCheckingEnabled(for:)`.
    let checksSpelling: Bool

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {

        var store: NoteStore?
        var note: Note?

        /// The `externalEditToken` the last body adoption was checked against. The token
        /// is bumped by every rescan that applied a file's new contents to a note — the
        /// only way a note's body changes other than through this editor — so while it is
        /// unchanged, the text view and the note agree and there is nothing to compare.
        ///
        /// The comparison it guards is not cheap: `textView.string` is backed by the text
        /// storage's foreign string, and Swift compares a foreign string against a native
        /// one by normalizing both — 30 ms per MB, measured, on every update pass.
        var lastExternalEditToken = 0

        /// Mirrors `Preferences.recognizeHyperlinksKey`. Held on the coordinator because
        /// `textDidChange` runs from AppKit, outside any SwiftUI update, and has to know
        /// whether the edit it is reacting to should be marked up at all.
        var recognizeHyperlinks = true

        /// True while the body is being pushed INTO the text view — on first load, or when
        /// an external edit arrives — so the resulting `textDidChange` is not fed back to
        /// the store as if the person had typed it.
        var isProgrammaticallyUpdating = false

        /// The change the next `textDidChange` is about to be reporting, recorded while it
        /// is still being proposed: the range the new text occupies, and how much longer
        /// or shorter the note became. The range lets the link rescan cover the paragraphs
        /// that actually changed instead of the whole note; the delta keeps an in-flight
        /// whole-note scan's cursor pointing at the same text. Nil means "rescan
        /// everything", which is what a programmatic replacement of the entire body needs.
        private var pendingEdit: (range: NSRange, delta: Int)?

        /// The editor's undo history: the note's edits, and nothing else's.
        ///
        /// Its own, not the window's. Edit ▸ Undo acts on the undo manager of whatever
        /// holds the keyboard, and every other view in the window — the notes list, the
        /// search field, a Markdown note's static view — answers with the window's. Kept
        /// there, the note's edits could be undone from any of them, including while the
        /// editor is hidden behind the static view: the note changed on disk with nothing
        /// on screen to show it (measured). Here, only the editor can reach them.
        let editorUndoManager = UndoManager()

        func undoManager(for view: NSTextView) -> UndoManager? {
            editorUndoManager
        }

        func textView(_ textView: NSTextView,
                      shouldChangeTextIn affectedCharRange: NSRange,
                      replacementString: String?) -> Bool {
            // The range the text will occupy AFTER the change: same start, new length.
            let newLength = (replacementString as NSString?)?.length ?? 0
            pendingEdit = (NSRange(location: affectedCharRange.location, length: newLength),
                           newLength - affectedCharRange.length)
            return true
        }

        /// The multi-range form — Replace All in the find bar, and the undo of one.
        ///
        /// Implemented because AppKit otherwise answers a multi-range change by asking
        /// the single-range method above ONCE PER RANGE, leaving `pendingEdit` describing
        /// only the last range asked: the link rescan would then cover one of the edited
        /// paragraphs and the whole-note scan's cursor would be shifted by one range's
        /// delta rather than all of them. A change in several places is a change to the
        /// whole note as far as the links are concerned, which is what nil means.
        func textView(_ textView: NSTextView,
                      shouldChangeTextInRanges affectedRanges: [NSValue],
                      replacementStrings: [String]?) -> Bool {
            if affectedRanges.count == 1, let replacement = replacementStrings?.first {
                return self.textView(textView,
                                     shouldChangeTextIn: affectedRanges[0].rangeValue,
                                     replacementString: replacement)
            }
            pendingEdit = nil
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }

            // Consumed unconditionally, whether or not this change is acted on below: a
            // range left behind by a change that was skipped would scope the NEXT edit's
            // link rescan to the wrong paragraph.
            let edit = pendingEdit
            pendingEdit = nil

            // Behind the programmatic guard: both places that push a body in
            // (`makeNSView`, `updateNSView`) call `refreshLinks` explicitly afterwards, so
            // running here too would scan the whole note for URLs twice on every open and
            // every external edit.
            guard !isProgrammaticallyUpdating, let store, let note else { return }

            // A nil edit is a change in several places at once (see the multi-range
            // delegate method): the whole note is rescanned, which restarts any scan in
            // flight from the top, so there is no cursor to keep in step.
            if let edit { linkScanTextChanged(at: edit.range.location, delta: edit.delta) }
            refreshLinks(in: textView, around: edit?.range)
            (textView as? NoteTextView)?.ensureFullLayout()
            store.updateBody(textView.string, for: note)
        }

        // MARK: Links

        /// Re-marks the links in the paragraphs touching `range`, or in the whole note when
        /// it is nil.
        ///
        /// Paragraph-scoped because a detected link never spans a line break, so the
        /// paragraphs containing an edit are the only region its markup can have changed —
        /// keeping typing into a long note O(line) rather than O(note) per keystroke.
        ///
        /// The whole-note case is not done in one go: the detector runs at ~110 ms per
        /// million characters, which is the difference between a large note opening at
        /// once and opening after a pause. See `scanLinksProgressively`.
        func refreshLinks(in textView: NSTextView, around range: NSRange?) {
            // Recognition off: strip the whole note, not just the edited region, so
            // turning the setting off clears every link the note was carrying.
            guard recognizeHyperlinks else {
                cancelLinkScan()
                NoteLinkDetector.removeLinks(in: textView)
                return
            }

            guard let range else {
                scanLinksProgressively(in: textView)
                return
            }
            let text = textView.string as NSString
            NoteLinkDetector.markUpLinks(in: textView,
                                         range: NoteLinkDetector.paragraphScope(range, in: text))
        }

        // MARK: Whole-Note Link Scan

        /// Where the in-flight whole-note scan has reached, as a character index, and the
        /// pass it belongs to. A new pass bumps the generation; a slice of an older pass
        /// sees the mismatch and stops.
        private var linkScanCursor = 0
        private var linkScanGeneration = 0

        /// Marks up the whole note's links in paragraph-aligned slices, a time budget's
        /// worth per run-loop turn, so a large note is on screen and editable while its
        /// URLs are still being found.
        ///
        /// An edit during the pass is covered either way: the paragraphs it touched are
        /// rescanned synchronously by `textDidChange`, and `linkScanTextChanged` keeps the
        /// cursor on the same text when the edit was before it.
        private func scanLinksProgressively(in textView: NSTextView) {
            linkScanGeneration += 1
            linkScanCursor = 0
            continueLinkScan(in: textView, generation: linkScanGeneration)
        }

        /// One turn of the scan: slices until the time budget is spent, then yields. The
        /// first turn runs inline from `scanLinksProgressively`, so a note that fits in one
        /// budget has its links from its first frame.
        private func continueLinkScan(in textView: NSTextView, generation: Int) {
            guard generation == linkScanGeneration, recognizeHyperlinks else { return }

            let text = textView.string as NSString
            let deadline = CFAbsoluteTimeGetCurrent() + Preferences.sliceTimeBudget

            repeat {
                guard linkScanCursor < text.length else { break }
                // Widened to whole paragraphs so a URL is never split across two slices.
                let slice = NSRange(location: linkScanCursor,
                                    length: min(Preferences.linkScanSliceCharacterCount,
                                                text.length - linkScanCursor))
                let scope = NoteLinkDetector.paragraphScope(slice, in: text)
                NoteLinkDetector.markUpLinks(in: textView, range: scope)
                linkScanCursor = NSMaxRange(scope)
            } while CFAbsoluteTimeGetCurrent() < deadline

            // Adding an attribute invalidates the layout of its range; settle the height
            // again so the knob does not move for it. Free when nothing changed.
            (textView as? NoteTextView)?.ensureFullLayout()

            guard linkScanCursor < text.length else { return }
            // Delayed rather than plain `async`, for the reason given in
            // `NoteTextView.continueFullLayout`.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) {
                [weak self, weak textView] in
                guard let self, let textView else { return }
                self.continueLinkScan(in: textView, generation: generation)
            }
        }

        /// Keeps an in-flight scan's cursor on the same text after an edit: text inserted
        /// or removed BEFORE the cursor shifts everything after it by `delta`.
        private func linkScanTextChanged(at location: Int, delta: Int) {
            guard location < linkScanCursor else { return }
            linkScanCursor = max(location, linkScanCursor + delta)
        }

        func cancelLinkScan() {
            linkScanGeneration += 1
        }

        /// Follows a link that was activated by something other than a click — AppKit
        /// routes keyboard and accessibility activation here. Mouse clicks are handled in
        /// `NoteTextView.mouseDown`, whose override of `clicked(onLink:at:)` keeps them from
        /// reaching this too.
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard recognizeHyperlinks else { return false }
            guard let url = NoteLinkDetector.url(from: link) else { return false }
            NoteLinkDetector.open(url)
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // MARK: NSViewRepresentable

    func makeNSView(context: Context) -> NoteEditorContainer {
        // TextKit 1, explicitly. See the file header — the find highlight depends on
        // temporary attributes, which are a TextKit 1 mechanism.
        let textView = NoteTextView(usingTextLayoutManager: false)
        // Kept on for cheap edits, not for lazy layout — see the file header.
        unsafe textView.layoutManager?.allowsNonContiguousLayout = true

        textView.delegate = context.coordinator
        // A note nvNotes cannot faithfully write back is shown but not editable (see
        // `NoteReadOnlyReason`). It stays selectable so its contents can be copied out.
        textView.isEditable = note.isEditable
        textView.isSelectable = true
        textView.isRichText = false                 // plain text, exclusively
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.isFieldEditor = false

        // Substitutions OFF: silently replacing a typed quote with a curly one, or "--"
        // with an em dash, corrupts code snippets and paths.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        // Inline predictive text OFF too: its gray suggestions belong in the same bucket.
        textView.inlinePredictionType = .no
        // Spell checking as you type stays available — it annotates without altering.
        //
        // It is also the sole source of the "[CandidateGeneration] resultToPush is nil"
        // console line on each note open: measured, the line goes away with this off and
        // with nothing else (inline prediction, completion, replacement, correction, data
        // detection, the checking-type mask, and the Touch Bar candidate item were each
        // ruled out). It is logged from the system spell-checking service's own thread and
        // is benign; the only way to silence it is to give up spell checking.
        textView.isContinuousSpellCheckingEnabled = checksSpelling
        textView.isGrammarCheckingEnabled = false

        // AppKit's `isAutomaticLinkDetectionEnabled` is OFF: it only marks up text as it
        // is TYPED, so a note loaded from disk would have no links until each URL was
        // retyped. `NoteLinkDetector` scans the actual content instead; see its header.
        textView.isAutomaticLinkDetectionEnabled = false
        textView.displaysLinkToolTips = true
        textView.linkTextAttributes = [
            .foregroundColor: Preferences.noteLinkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]

        textView.font = .systemFont(ofSize: textSize)
        textView.bodyTextSize = textSize
        // See `NoteTextView.textStorage(_:willProcessEditing:range:changeInLength:)`.
        unsafe textView.textStorage?.delegate = textView
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true

        // The system's caret color, which follows the user's accent color and honors the
        // accessibility settings that modify it. Hardcoding `.textColor` here — white on
        // dark, black on light — is what made the caret the one part of the editor that did
        // not look like the rest of macOS.
        textView.insertionPointColor = .textInsertionPointColor
        textView.allowsUndo = true

        // Tab stops. Set BEFORE any text is loaded, because `typingAttributes` derives from
        // this and a note's body is assigned as a plain `String` that takes those
        // attributes. Assigning the style here rather than writing `.paragraphStyle` into
        // the text storage keeps it O(1): the layout manager falls back to this for every
        // paragraph carrying no style of its own, which in plain text is all of them.
        // See `Preferences.bodyParagraphStyle`.
        textView.defaultParagraphStyle = Preferences.bodyParagraphStyle(forFontSize: textSize)

        // `textContainerInset` puts whitespace left and right of the body without
        // narrowing the clickable/scrollable area.
        textView.textContainerInset = NSSize(width: Preferences.bodyHorizontalInset,
                                             height: Preferences.bodyVerticalInset)

        // Wrap to the container width and never scroll horizontally: the container tracks
        // the text view's width, and the text view resizes only vertically.
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        unsafe textView.textContainer?.widthTracksTextView = true
        unsafe textView.textContainer?.containerSize = NSSize(width: 0,
                                                       height: CGFloat.greatestFiniteMagnitude)

        let scrollView = NSScrollView()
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
        scrollView.wantsLayer = true
        scrollView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        // Safe-area insets never apply here; only their recomputation per layout pass is
        // skipped.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()

        let coordinator = context.coordinator
        coordinator.store = store
        coordinator.note = note
        coordinator.lastExternalEditToken = externalEditToken
        coordinator.recognizeHyperlinks = recognizeHyperlinks
        textView.store = store
        textView.note = note
        textView.recognizesHyperlinks = recognizeHyperlinks

        // Seed the body. Marked programmatic so the resulting change notification is not
        // mistaken for typing and written to disk.
        coordinator.isProgrammaticallyUpdating = true
        textView.string = note.body
        coordinator.isProgrammaticallyUpdating = false

        // Explicit rather than relying on the notification `setString:` posts.
        coordinator.refreshLinks(in: textView, around: nil)
        // The programmatic guard above also kept `textDidChange` from doing this.
        textView.ensureFullLayout()

        // The seed above is not an undoable step — leaving it on the stack would let ⌘Z
        // blank the note.
        textView.undoManager?.removeAllActions()

        // Deferred to the first real width (see `NoteTextView.setFrameSize`): the view is
        // 0 wide here, and a scroll computed against 0-width wrapping means nothing.
        if Preferences.rememberScrollPositions,
           let index = NoteScrollPositions.index(for: note.id) {
            textView.pendingScrollCharacterIndex = index
        }

        // A just-created note asks for the keyboard. This is the only place the request
        // can be honored — the new note's editor is THIS view. Deferred a run-loop turn
        // (the view is not in a window yet here), and cleared on the same hop, since
        // mutating store state inside a SwiftUI update pass is a write during read.
        if store.editorFocusRequest == note.id {
            Self.claimKeyboard(for: textView, noteID: note.id, store: store)
        }

        // The body is returned inside a container that also holds the find bar (see
        // 23.10 NoteFindBar.swift) and slides it down from under the toolbar, so the
        // container has to be the view this representable vends.
        let container = NoteEditorContainer(scrollView: scrollView, textView: textView)
        // A Markdown note also gets the bar that switches between its text and its
        // rendering. Decided once: the representable is rebuilt per note, and again when
        // a note's format is converted (see `EditorIdentity`). See 23.20
        // MarkdownView.swift.
        if note.isMarkdown { container.installViewModeBar(store: store) }
        applyBodyAppearance(to: container)
        return container
    }

    /// Makes `textView` first responder once it has a window, retrying across a bounded
    /// number of run-loop turns.
    ///
    /// A `makeFirstResponder` request placed before the view is in a window is dropped,
    /// and view insertion takes an unpredictable turn or two, so this retries across a
    /// small budget; exhausting it leaves the keyboard where it was. The note identity is
    /// re-checked each attempt, so a selection change cancels the claim.
    @MainActor
    private static func claimKeyboard(for textView: NSTextView,
                                      noteID: UUID,
                                      store: NoteStore,
                                      attemptsRemaining: Int = 8) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard store.editorFocusRequest == noteID else { return }

                if let window = unsafe textView.window {
                    store.editorFocusRequest = nil
                    window.makeFirstResponder(textView)
                    return
                }

                guard attemptsRemaining > 1 else {
                    store.editorFocusRequest = nil
                    return
                }
                claimKeyboard(for: textView, noteID: noteID, store: store,
                              attemptsRemaining: attemptsRemaining - 1)
            }
        }
    }

    /// Pins the body to the light appearance, or hands it back to the system.
    ///
    /// Set on the SCROLL VIEW, not the window or container: an `NSAppearance` applies to a
    /// view and its descendants, so this covers exactly the note body. The find bar is the
    /// container's other child, not this one's descendant, so it keeps following the
    /// system.
    ///
    /// No colors change alongside it: every color the body uses is a dynamic system color,
    /// resolved against the drawing view's `effectiveAppearance` at draw time. `nil`
    /// restores inheritance from the window.
    ///
    /// The find bar is the container's to handle — the SwiftUI `colorScheme` override in
    /// `MainView` reaches it too and has to be lifted back out. See
    /// `NoteEditorContainer.setBodyPinnedLight`.
    private func applyBodyAppearance(to container: NoteEditorContainer) {
        let appearance = preferLightBody ? NSAppearance(named: .aqua) : nil
        container.scrollView.appearance = appearance
        container.markdownPane?.scrollView.appearance = appearance
        container.setBodyPinnedLight(preferLightBody)
    }

    func updateNSView(_ container: NoteEditorContainer, context: Context) {
        let textView = container.textView
        let coordinator = context.coordinator
        coordinator.store = store
        coordinator.note = note

        // The setting governs markup the note is ALREADY carrying, so a change rescans the
        // whole body rather than wait for a keystroke.
        let linkRecognitionChanged = coordinator.recognizeHyperlinks != recognizeHyperlinks
        coordinator.recognizeHyperlinks = recognizeHyperlinks
        textView.recognizesHyperlinks = recognizeHyperlinks
        if linkRecognitionChanged { coordinator.refreshLinks(in: textView, around: nil) }

        // Re-applied every update: the setting can change while a note is open.
        applyBodyAppearance(to: container)
        textView.note = note
        textView.applySpellChecking(checksSpelling)

        // Re-applied every update, and a no-op unless it changed. The static view, if it
        // is the one showing, renders again at the new size; a hidden one does so when it
        // is next shown (see `NoteMarkdownPane.show`).
        if textView.applyTextSize(textSize) { container.refreshMarkdownIfShowing() }

        // Re-asserted every update: an external edit can turn a file into something this
        // app will not rewrite, or back.
        textView.isEditable = note.isEditable

        // The only reason to push text in after creation is an EXTERNAL edit, and every
        // one of those bumps the token — so an unchanged token means there is nothing to
        // adopt, without the comparison. The token is store-wide, bumped for a change to
        // ANY note, so when it has moved the comparison still decides.
        guard externalEditToken != coordinator.lastExternalEditToken else { return }
        coordinator.lastExternalEditToken = externalEditToken
        guard textView.string != note.body else { return }

        // Preserve the insertion point across the swap. Clamped, because the incoming text
        // may be shorter than the position the cursor currently occupies.
        let previousSelection = textView.selectedRange()

        coordinator.isProgrammaticallyUpdating = true
        textView.string = note.body
        coordinator.isProgrammaticallyUpdating = false

        // And moved back to the start of whatever character it lands inside: the new text
        // can put an old offset between the two halves of an emoji or a base letter and
        // its accent, where a caret cannot sit and typing would split the character.
        let newText = note.body as NSString
        var clampedLocation = min(previousSelection.location, newText.length)
        if clampedLocation < newText.length {
            clampedLocation = newText.rangeOfComposedCharacterSequence(at: clampedLocation).location
        }
        textView.setSelectedRange(NSRange(location: clampedLocation, length: 0))

        // Wholly new content, so the whole note is rescanned.
        coordinator.refreshLinks(in: textView, around: nil)
        textView.ensureFullLayout()

        // The body under the find bar is no longer the body it searched. See
        // `NoteFindController.noteBodyReplaced()`.
        container.findController.noteBodyReplaced()

        // Nor is a Markdown note's rendering a rendering of this text any more.
        container.refreshMarkdownIfShowing()

        // The external content is a new baseline: undoing through it would restore text
        // that no longer matches the file.
        textView.undoManager?.removeAllActions()
    }

    static func dismantleNSView(_ container: NoteEditorContainer, coordinator: Coordinator) {
        // First, while the note is still known: the position is recorded as the note is
        // left, which is the only moment the editor knows both the note and where it was.
        if Preferences.rememberScrollPositions, let noteID = coordinator.note?.id {
            NoteScrollPositions.record(container.textView.topVisibleCharacterIndex,
                                       for: noteID)
        }

        // Before the text view is unhooked: the controller observes it, and holds the
        // highlights that have to come off with it.
        container.findController.detach()
        container.markdownPane?.cancel()
        container.viewModeBar?.onModeChosen = nil
        coordinator.cancelLinkScan()
        container.textView.delegate = nil
        container.textView.store = nil
        container.textView.note = nil
        container.textView.findController = nil
        coordinator.store = nil
        coordinator.note = nil
    }
}

// MARK: - NoteScrollPositions

/// Where each note was last left, for the running session. See the file header.
///
/// Keyed by `Note.id`, which is minted per launch — so this table cannot outlive the
/// session even by accident, and a note the store rebuilds under a new identity simply
/// opens at the top. Never written to disk: `Preferences.rememberScrollPositions` says as
/// much in its caption.
@MainActor
enum NoteScrollPositions {

    /// The character index at the top of the visible rect when the note was last left.
    /// Absent for a note left scrolled to its top, so the table only holds what matters.
    private static var indexByNoteID: [UUID: Int] = [:]

    static func index(for noteID: UUID) -> Int? { indexByNoteID[noteID] }

    /// Records `index`, or forgets the note when `index` is nil or 0 — reopening at the
    /// top is what happens with no record, so a record saying so is noise.
    static func record(_ index: Int?, for noteID: UUID) {
        if let index, index > 0 {
            indexByNoteID[noteID] = index
        } else {
            indexByNoteID.removeValue(forKey: noteID)
        }
    }
}

// MARK: - NoteTextView

/// NSTextView subclass for the note body.
///
/// A named type for two reasons: the search field locates the editor by walking the view
/// tree for this class (see `SearchField.Coordinator.focusEditor`), and Escape is
/// intercepted here to return the keyboard to the search field.
final class NoteTextView: NSTextView {

    /// The store, so Escape can close the note rather than merely stepping out of it.
    weak var store: NoteStore?

    /// The find bar's controller, when this view is inside a `NoteEditorContainer`. Held so
    /// Escape can close an open find bar before it closes the note — see `cancelOperation`.
    weak var findController: NoteFindController?

    /// The note on display, so the spell-checking toggle in the contextual menu can be
    /// remembered for it. See `toggleContinuousSpellChecking(_:)`.
    weak var note: Note?

    // MARK: - Spell Checking

    /// Turns spell checking as you type on or off, and takes the red underlines off with
    /// it. No-op when already in that state.
    func applySpellChecking(_ enabled: Bool) {
        guard isContinuousSpellCheckingEnabled != enabled else { return }
        isContinuousSpellCheckingEnabled = enabled
        guard !enabled, let layoutManager = unsafe layoutManager, let textStorage = unsafe textStorage, textStorage.length > 0 else { return }
        // Explicit, rather than trusting the setter to clear what it drew: the markers are
        // temporary attributes, and a stale one would outlive the choice to hide them.
        layoutManager.removeTemporaryAttribute(
            .spellingState, forCharacterRange: NSRange(location: 0, length: textStorage.length))
    }

    /// The contextual menu's Spelling and Grammar ▸ Check Spelling While Typing. Routed
    /// through the store so the choice is remembered for this note, exactly as the Edit
    /// menu's copy is; the store change comes back through `updateNSView`. Without a note
    /// (never, in practice) it falls back to AppKit's own toggle.
    override func toggleContinuousSpellChecking(_ sender: Any?) {
        guard let store, let note else {
            super.toggleContinuousSpellChecking(sender)
            return
        }
        store.setSpellChecking(!isContinuousSpellCheckingEnabled, for: note)
    }

    /// Mirrors `Preferences.recognizeHyperlinksKey`. With it off, `mouseDown` stops
    /// intercepting clicks and a URL behaves as the ordinary text it is drawn as.
    var recognizesHyperlinks = true

    // MARK: - Text Size

    /// Sets the body's text size, keeping the line at the top of the view at the top.
    /// Returns whether the size changed.
    ///
    /// `font` on a plain-text view restyles the whole text as an attribute change: it is
    /// not an edit, so it is not undoable, not reported to the store, and not written to
    /// disk, and the static Markdown view's revision (characters only) does not move.
    @discardableResult
    func applyTextSize(_ size: CGFloat) -> Bool {
        guard font?.pointSize != size || bodyTextSize != size else { return false }
        bodyTextSize = size
        let top = topVisibleCharacterIndex
        // One editing group, so the font and the tab grid invalidate the layout once
        // between them rather than once each.
        let storage = unsafe textStorage
        storage?.beginEditing()
        font = .systemFont(ofSize: size)
        applyTabGrid(forFontSize: size)
        storage?.endEditing()
        // New layout, new height: the scroll bar has to cover the whole note again.
        ensureFullLayout()
        if let top {
            pendingScrollCharacterIndex = top
            restorePendingScrollPosition()
        }
        return true
    }

    /// The body's point size: the one size every character of the note is set in.
    /// Kept apart from `font`, which reports the first character's font and so cannot be
    /// trusted to say what the body SHOULD be while a stray run is being corrected.
    var bodyTextSize: CGFloat = Preferences.bodyFontSize

    /// Scales the tab stops with the text. See `Preferences.bodyParagraphStyle(forFontSize:)`.
    ///
    /// The style is written into the storage as well as `defaultParagraphStyle`, because a
    /// body assigned as a `String` took its paragraph style from `typingAttributes` and
    /// carries it as an attribute, which a new default does not reach. An attribute change,
    /// like setting `font`: not undoable, not saved, and not a Markdown revision.
    func applyTabGrid(forFontSize size: CGFloat) {
        let style = Preferences.bodyParagraphStyle(forFontSize: size)
        defaultParagraphStyle = style
        typingAttributes[.paragraphStyle] = style
        guard let storage = unsafe textStorage, storage.length > 0 else { return }
        storage.beginEditing()
        storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: storage.length))
        storage.endEditing()
    }

    // MARK: - Scroll Position

    /// A remembered position waiting for the view's first real width. Set by
    /// `makeNSView`, consumed by `setFrameSize`. See the file header.
    var pendingScrollCharacterIndex: Int?

    /// The index of the character at the top-left of the visible rect, or nil when the
    /// note is scrolled to its top or has no layout to ask.
    ///
    /// Cheap: the visible region is laid out by definition, so the glyph lookup walks
    /// nothing that is not already there.
    var topVisibleCharacterIndex: Int? {
        guard let layoutManager = unsafe layoutManager, let textContainer = unsafe textContainer else { return nil }
        let visible = visibleRect
        // Top of the container, not of the view: the inset above the first line is not
        // text, and a point inside it would answer "character 0" either way.
        let point = NSPoint(x: 0, y: visible.minY - textContainerInset.height)
        guard point.y > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    /// Puts the line holding `pendingScrollCharacterIndex` at the top of the clip view,
    /// then clears the request. Called from `setFrameSize` once the width is real.
    ///
    /// Asking for the line fragment lays out through that character — the visible region
    /// on arrival is genuinely laid out, the way it would be after scrolling there by hand.
    /// The index is clamped to the text: the note may have been rewritten by another app
    /// since it was left, in which case the line is only approximately right, but never
    /// past the end.
    private func restorePendingScrollPosition() {
        guard let index = pendingScrollCharacterIndex else { return }
        pendingScrollCharacterIndex = nil
        guard let layoutManager = unsafe layoutManager, let textStorage = unsafe textStorage, textStorage.length > 0 else { return }

        let clamped = min(index, textStorage.length - 1)
        let glyph = layoutManager.glyphIndexForCharacter(at: clamped)
        let line = unsafe layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        // Clamped by the clip view's own bounds constraint, so a line near the end of a
        // short note cannot over-scroll past the document.
        scroll(NSPoint(x: 0, y: line.minY + textContainerInset.height))
    }

    // MARK: - Document Height

    /// True while a layout pass has a slice scheduled. A call to `ensureFullLayout` in the
    /// meantime is absorbed: the pass fills in from the first unlaid character each turn,
    /// so whatever the caller invalidated is covered when the pass reaches it, and running
    /// a synchronous slice as well only stalled every keystroke typed into a huge note
    /// during its first second (15 ms each, measured).
    private var layoutPassInFlight = false

    /// Lays out the whole note so the view's height — and with it the scroll bar — is the
    /// note's real height rather than that of whatever has been laid out so far. See the
    /// file header.
    ///
    /// Time-boxed: lays out `Preferences.layoutSliceCharacterCount` characters at a time
    /// until `Preferences.sliceTimeBudget` is spent, then continues on the next run-loop
    /// turn, so no note freezes the app on open. Cheap when nothing is invalid, so it is
    /// called after every edit.
    func ensureFullLayout() {
        guard !layoutPassInFlight else { return }
        continueFullLayout()
    }

    private func continueFullLayout() {
        guard let layoutManager = unsafe layoutManager, let textContainer = unsafe textContainer,
              let textStorage = unsafe textStorage,
              // Before the view is in its scroll view the width is 0; laying out against
              // it is wasted work that the width's arrival redoes (see `setFrameSize`).
              frame.width > 0 else { layoutPassInFlight = false; return }

        let length = textStorage.length
        let slice = Preferences.layoutSliceCharacterCount
        let deadline = CFAbsoluteTimeGetCurrent() + Preferences.sliceTimeBudget

        repeat {
            let start = layoutManager.firstUnlaidCharacterIndex()
            guard start < length else {
                // Everything is laid out: the whole-container call is free here and is
                // what settles the view's height.
                layoutManager.ensureLayout(for: textContainer)
                layoutPassInFlight = false
                return
            }
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: start, length: slice))

            // Layout is filled in from the first hole, so the index has to move. If it
            // did not, something is off; finish synchronously rather than loop forever.
            guard layoutManager.firstUnlaidCharacterIndex() > start else {
                layoutManager.ensureLayout(for: textContainer)
                layoutPassInFlight = false
                return
            }
        } while CFAbsoluteTimeGetCurrent() < deadline

        layoutPassInFlight = true
        // A delay, not a plain `async`: a block enqueued from a main-queue block is drained
        // in the same pass, which would run every slice back to back as one freeze. A
        // timer-scheduled block waits for the next run-loop iteration, so events are
        // handled and the window drawn between slices.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
            self?.continueFullLayout()
        }
    }

    /// A width change re-wraps every line, which TextKit 1 would otherwise do lazily
    /// (see the header). No recursion: the height change `ensureLayout` causes comes
    /// back through here with the width unchanged.
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged {
            ensureFullLayout()
            // The first nonzero width is the scroll view's tiling pass, which precedes
            // the first draw — so the restored position is in the first frame shown.
            if newSize.width > 0 { restorePendingScrollPosition() }
        }
    }

    // MARK: - Link Clicking

    /// Opens a link on a plain single click — on RELEASE, and only if the click did not
    /// turn into a drag.
    ///
    /// Handled here rather than in `textView(_:clickedOnLink:at:)` so the click follows the
    /// rules below (release, no drag, no slide-off) in editable and read-only notes alike.
    /// AppKit's own tracking loop in `super` ALSO reports the click through
    /// `clicked(onLink:at:)` — which, left alone, opened every link twice (two browser
    /// tabs). That route is suppressed for the duration of the press; see
    /// `clicked(onLink:at:)` below.
    ///
    /// Why `super` always runs
    /// ───────────────────────
    /// `NSTextView.mouseDown` is the drag-selection tracking loop, and it is MODAL: it
    /// consumes the drag and the release, and returns only once the button is up. There is
    /// no separate `mouseUp` to answer instead, so acting on release means acting after
    /// `super` returns.
    ///
    /// This used to open the URL on the press and return without calling `super` at all,
    /// which swallowed the whole gesture. Two things fell out of that: a link fired on the
    /// way DOWN, where every other control on macOS commits on the way up and lets you
    /// slide off to cancel; and a drag STARTING inside a URL could never select anything,
    /// because the press that would have begun the selection never reached the text system.
    ///
    /// Letting `super` run also means a click now places the insertion point in the link
    /// before the browser opens, which is how the cursor gets into a URL at all.
    override func mouseDown(with event: NSEvent) {
        // Resolved BEFORE `super`: the PRESS point is what names the link, and by the time
        // the tracking loop returns the pointer may be somewhere else entirely.
        // Only the modifiers a person holds to change what a click MEANS. Caps Lock (and
        // the function / numeric-pad flags) are in `deviceIndependentFlagsMask` too, and
        // testing against that made every link dead while Caps Lock was on.
        let isPlainClick = recognizesHyperlinks
            && event.clickCount == 1
            && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        let pressedLink = isPlainClick
            ? link(at: convert(event.locationInWindow, from: nil))
            : nil
        let pressPoint = event.locationInWindow

        isTrackingMousePress = true
        super.mouseDown(with: event)
        isTrackingMousePress = false

        guard let url = pressedLink, unsafe window != nil else { return }

        // A selection means the press became a sweep, not a click.
        guard selectedRange().length == 0 else { return }

        // And a release far from the press means the person slid off the link to think
        // better of it — the standard macOS way to cancel a click in flight.
        if let release = NSApp.currentEvent, release.type == .leftMouseUp {
            let travel = hypot(release.locationInWindow.x - pressPoint.x,
                               release.locationInWindow.y - pressPoint.y)
            guard travel <= Self.linkClickSlop else { return }
        }

        NoteLinkDetector.open(url)
    }

    /// How far the pointer may travel between press and release and still count as a click.
    /// A URL is a small target, so a few points of hand tremor must not cancel it.
    private static let linkClickSlop: CGFloat = 4

    /// True while `super.mouseDown` runs its tracking loop. See `clicked(onLink:at:)`.
    private var isTrackingMousePress = false

    /// A link click AppKit detected inside the mouse-tracking loop is dropped: `mouseDown`
    /// decides for itself, on release, whether the press was a click, and opens the URL
    /// then. Anything else — keyboard or accessibility activation — goes on to the
    /// delegate as usual.
    override func clicked(onLink link: Any, at charIndex: Int) {
        guard !isTrackingMousePress else { return }
        super.clicked(onLink: link, at: charIndex)
    }

    // A secondary click on a link gets the standard text contextual menu, the same as a
    // secondary click anywhere else in the body. See the file header for why there is no
    // link-specific menu.

    /// The URL of the link under `point`, in view coordinates, or nil if there is not one
    /// there.
    ///
    /// `characterIndexForInsertion` returns the nearest INSERTION POINT — for a click
    /// below the last line, the end of the document — so it is only a guess, confirmed
    /// against the character's actual on-screen rect. This stops a click in the margin
    /// below a note ending in a URL from launching a browser.
    private func link(at point: NSPoint) -> URL? {
        guard let storage = unsafe textStorage, storage.length > 0 else { return nil }

        let insertion = characterIndexForInsertion(at: point)
        // Both sides of the insertion point: the character it precedes, and the one it
        // follows. A click anywhere inside a character names one or the other of them.
        for index in [insertion, insertion - 1] where index >= 0 && index < storage.length {
            guard let url = unsafe NoteLinkDetector.url(
                    from: storage.attribute(.link, at: index, effectiveRange: nil)),
                  containsPoint(point, characterAt: index) else { continue }
            return url
        }
        return nil
    }

    /// Whether `point` (view coordinates) falls inside the drawn rect of the character at
    /// `index`. `firstRect(forCharacterRange:actualRange:)` answers in SCREEN coordinates,
    /// hence the conversions back. The 1pt slack keeps a click on a glyph's edge from
    /// matching neither adjacent character.
    private func containsPoint(_ point: NSPoint, characterAt index: Int) -> Bool {
        guard let window = unsafe window else { return false }
        let screenRect = unsafe firstRect(forCharacterRange: NSRange(location: index, length: 1),
                                   actualRange: nil)
        guard !screenRect.isEmpty else { return false }
        let viewRect = convert(window.convertFromScreen(screenRect), from: nil)
        return viewRect.insetBy(dx: -1, dy: -1).contains(point)
    }

    /// Escape from the note body closes the note: the selection is cleared, the search
    /// field is emptied, and the keyboard goes back to it.
    ///
    /// Where Escape is SCOPED. File ▸ Close Selected Note (⌘D) does the same but does not
    /// carry Escape — a menu key equivalent is matched before the responder chain, so it
    /// would take the key from the search field and from an inline rename. Answering
    /// Escape from the body's own responder makes it mean "close this note" only when the
    /// cursor is in a note.
    override func cancelOperation(_ sender: Any?) {
        // Escape is scoped to the innermost thing it can dismiss. An open find bar is
        // that thing; only once it is closed does Escape mean "close the note".
        if findController?.hideIfVisible() == true { return }

        // The focus request is a notification rather than resolved here because closing
        // the note destroys this view (the body area is keyed on the selected note's
        // identity). See `MainWindowToolbar`.
        store?.closeSelectedNoteAndFocusSearchField()
    }

    // MARK: - Contextual Menu

    /// Items AppKit adds to the text view's contextual menu that serve no purpose here.
    ///
    /// "Layout Orientation" offers vertical (CJK) layout and flips the whole note on its
    /// side. "Show in Finder" is Finder's `Finder/Reveal` system service — it accepts plain
    /// text, so it is offered on every selection, and does nothing useful with one. Neither
    /// has a public selector to match on (the orientation item is a submenu parent with no
    /// action; the service item is built by the services layer), so they are matched by
    /// title. The app is American English only, so the titles are stable.
    private static let suppressedMenuTitles: Set<String> = ["Layout Orientation", "Show in Finder"]

    /// Actions whose items are removed wherever they appear, including inside submenus.
    private static let suppressedMenuActions: Set<Selector> = [
        #selector(NSTextView.changeLayoutOrientation(_:)),
    ]

    /// The menu is filtered in two places.
    ///
    /// Here, for items present at construction — that covers "Layout Orientation". Service
    /// items are not among them: `NSMenu.popUpContextMenu` appends them as "context menu
    /// plug-ins" after this method has returned and outside the menu's delegate, so nothing
    /// a subclass overrides runs after they exist. `allowsContextMenuPlugIns = false` stops
    /// that appending at the source; the tracking observer below is the backstop for
    /// anything else AppKit inserts on the way to the screen.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        menu.allowsContextMenuPlugIns = false
        Self.removeSuppressedItems(from: menu)
        Self.filterWhenTrackingBegins(menu)
        return menu
    }

    /// Filters `menu` once more the moment it starts tracking — the last point before it is
    /// interacted with, and after every AppKit insertion path. The observer is scoped to
    /// this one menu object and removes itself when tracking ends.
    private static func filterWhenTrackingBegins(_ menu: NSMenu) {
        // Retained by the notification center through its observer closures until
        // `didEndTracking` tears both down; nothing else needs to hold it.
        _ = TrackingFilter(menu: menu)
    }

    /// Owns the pair of tracking observers for one menu. A class so the closures can reach
    /// the tokens after registration; `MainActor` because menus track on the main thread and
    /// the filter touches the menu directly.
    @MainActor
    private final class TrackingFilter {
        private var tokens: [any NSObjectProtocol] = []
        private let menu: NSMenu

        init(menu: NSMenu) {
            self.menu = menu
            let center = NotificationCenter.default
            // The observer is scoped to `menu`, so the notification's object is always it.
            // The menu is reached through the MainActor-isolated filter rather than captured
            // directly: `NSMenu` is not `Sendable`, but the filter is, and the observer runs
            // on the main queue, where every use of the menu happens.
            tokens.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main) { [self] _ in
                MainActor.assumeIsolated { NoteTextView.removeSuppressedItems(from: self.menu) }
            })
            tokens.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main) { [self] _ in
                MainActor.assumeIsolated { self.tearDown() }
            })
        }

        private func tearDown() {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens.removeAll()
        }
    }

    /// Strips suppressed items from `menu` and its submenus, then collapses the separators
    /// left behind so the menu does not show a doubled or leading/trailing rule.
    private static func removeSuppressedItems(from menu: NSMenu) {
        for item in menu.items.reversed() {
            let byTitle = suppressedMenuTitles.contains(item.title)
            let byAction = item.action.map(suppressedMenuActions.contains) ?? false
            if byTitle || byAction {
                menu.removeItem(item)
            } else if let submenu = item.submenu {
                removeSuppressedItems(from: submenu)
                // A submenu emptied by the pass above is a dead item; drop it too.
                if submenu.items.allSatisfy(\.isSeparatorItem) { menu.removeItem(item) }
            }
        }

        var previousWasSeparator = true // Treat the top as a separator so a leading one goes.
        for item in menu.items {
            if item.isSeparatorItem {
                if previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = true }
            } else {
                previousWasSeparator = false
            }
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    // MARK: - Layout Orientation

    /// Vertical layout is disabled outright, not merely hidden from the contextual menu:
    /// the action is also reachable from Format menus, key equivalents, and AppleScript.
    /// The horizontal orientation is the only one this editor ever shows.
    override func changeLayoutOrientation(_ sender: Any?) {}

    override func setLayoutOrientation(_ orientation: NSLayoutManager.TextLayoutOrientation) {
        super.setLayoutOrientation(.horizontal)
    }
}

// MARK: - NoteLinkDetector

/// Finds the URLs in a note's text, marks them up as links, and opens them.
///
/// `NSTextView.isAutomaticLinkDetectionEnabled` only marks up a URL as it is finished
/// being TYPED; text assigned to `textView.string` is never examined. This runs
/// `NSDataDetector` over the actual content, on load and after every edit.
///
/// The `.link` attribute goes on the text view's storage only — the store is handed
/// `textView.string`, which carries no attributes — so the file on disk stays plain text.
///
/// Only http and https. `NSDataDetector` also matches bare email addresses as `mailto:`
/// URLs; those are excluded, since the affordance is "open in your browser".
@MainActor
enum NoteLinkDetector {

    /// Built once — `NSDataDetector` compiles its patterns at construction, the expensive
    /// part, and this is asked for a scan on every keystroke.
    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    // MARK: Marking Up

    /// Replaces the link markup within `range` with what the text there now says.
    ///
    /// The removal is unconditional and comes first, so a URL edited into something that
    /// is no longer one stops being a link on the same pass. Both halves are confined to
    /// `range` — normally a paragraph — so links elsewhere are untouched.
    static func markUpLinks(in textView: NSTextView, range: NSRange) {
        guard let detector, let storage = unsafe textView.textStorage else { return }

        let full = NSRange(location: 0, length: storage.length)
        let scope = NSIntersectionRange(range, full)
        guard scope.length > 0 else { return }

        // Grouped: one layout invalidation for the pass. Attribute-only edits post no
        // text-change notification, so this cannot re-enter through the delegate.
        storage.beginEditing()
        storage.removeAttribute(.link, range: scope)
        for match in detector.matches(in: storage.string, options: [], range: scope) {
            guard let url = match.url, isBrowsable(url) else { continue }
            storage.addAttribute(.link, value: url, range: match.range)
        }
        storage.endEditing()
    }

    /// Strips every link attribute from the note, leaving the text itself untouched.
    ///
    /// The recognition-off counterpart to `markUpLinks`. Covers the whole document,
    /// because the reason for calling it — the setting was turned off — is never local.
    static func removeLinks(in textView: NSTextView) {
        guard let storage = unsafe textView.textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.link, range: full)
        storage.endEditing()
    }

    /// Widens `range` to whole paragraphs — the region an edit inside it can have changed
    /// the link markup of. A detected link never spans a line break, so nothing outside the
    /// paragraphs an edit touched can be affected by it.
    static func paragraphScope(_ range: NSRange, in text: NSString) -> NSRange {
        let location = min(max(range.location, 0), text.length)
        let length = min(max(range.length, 0), text.length - location)
        return text.paragraphRange(for: NSRange(location: location, length: length))
    }

    static func isBrowsable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https": return true
        default: return false
        }
    }

    /// Normalizes the value of an `.link` attribute, which AppKit documents as being
    /// either a `URL` or a `String`, to a browsable URL.
    static func url(from attribute: Any?) -> URL? {
        let url: URL?
        switch attribute {
        case let value as URL: url = value
        case let value as String: url = URL(string: value)
        default: url = nil
        }
        guard let url, isBrowsable(url) else { return nil }
        return url
    }

    // MARK: Opening

    /// Hands the URL to the system, which routes it to the default browser. The app does
    /// not name a browser.
    static func open(_ url: URL) {
        guard isBrowsable(url) else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Uniform Body Attributes

/// Holds every inserted run to the body's current font and tab grid.
///
/// Undo and Redo put deleted text back with the attributes it was DELETED with, so text
/// removed at one size and restored after View ▸ Make Text Bigger or Smaller came back at
/// the old size and on the old tab grid — a plain-text note with two sizes in it. Every
/// character insertion, typed, pasted, loaded or restored, passes through here, and the
/// edited range is set to the body's font and paragraph style before layout sees it.
/// Attribute changes alone (link markup, the size change itself) carry no
/// `.editedCharacters` and are left alone. Only font and paragraph style are written, so
/// link and marked-text attributes survive.
extension NoteTextView: NSTextStorageDelegate {
    /// Whether all of `range` is a single run already set in `font` and `style`.
    private static func carries(_ font: NSFont, _ style: NSParagraphStyle,
                                across range: NSRange, in storage: NSTextStorage) -> Bool {
        var fontRun = NSRange(), styleRun = NSRange()
        let actualFont = unsafe storage.attribute(.font, at: range.location,
                                                  longestEffectiveRange: &fontRun, in: range) as? NSFont
        guard actualFont == font, fontRun == range else { return false }
        let actualStyle = unsafe storage.attribute(.paragraphStyle, at: range.location,
                                                   longestEffectiveRange: &styleRun, in: range) as? NSParagraphStyle
        return actualStyle == style && styleRun == range
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage,
                                 willProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange,
                                 changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), editedRange.length > 0 else { return }
        // Through the view's own storage rather than the parameter, which could not cross
        // into the main-actor closure: this view is the delegate of that storage alone.
        MainActor.assumeIsolated {
            guard let storage = unsafe self.textStorage else { return }
            let font = NSFont.systemFont(ofSize: bodyTextSize)
            let style = defaultParagraphStyle ?? Preferences.bodyParagraphStyle(forFontSize: bodyTextSize)
            // Nearly every insertion already carries both — typing and a loaded body take
            // `typingAttributes` — so look before writing: on opening a 5 MB note the
            // write was a second pass over the whole text for nothing.
            if Self.carries(font, style, across: editedRange, in: storage) { return }
            storage.addAttributes([.font: font, .paragraphStyle: style], range: editedRange)
        }
    }
}
