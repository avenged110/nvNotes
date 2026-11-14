// MARK: - Note.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The in-memory representation of a single plain-text note, plus the Sendable record
// type the disk layer hands across the actor boundary to build one.
//
// Why Note is a main-actor CLASS and not a Sendable struct
// ───────────────────────────────────────────────────────
// `titleSearchCursor` and `bodySearchCursor` are mutated in place by NoteFilter on every
// keystroke, as the incremental search advances each note's match position through its
// own text (see 11.30 NoteFilter.swift). That is identity-based mutable state: a value
// type would copy it on every array pass and lose the memoization the cursors provide.
//
// Confining the type to the main actor makes that mutability safe under strict
// concurrency without a lock. Nothing off the main actor touches a Note: the disk layer
// (11.20 NoteFileStore.swift) is an actor dealing exclusively in `NoteFileRecord`, a
// Sendable struct, and Notes are built from those records on the main actor after the hop.

import AppKit
import Foundation

// MARK: - NoteTextEncoding

/// How a note's file was decoded, and therefore exactly how it has to be written back.
///
/// This exists because nvNotes edits files it did not create. A note read as UTF-16, or
/// as a legacy single-byte encoding, is still a note — but re-encoding it as UTF-8 on the
/// first keystroke silently rewrites every byte of a file the person never asked to
/// convert, and breaks whatever else was reading it. So the decoding decision is recorded
/// at read time and replayed at write time: a file is written back in the encoding it
/// arrived in, with its byte-order mark and its line endings intact.
struct NoteTextEncoding: Sendable, Equatable {

    /// Line terminator the file used, preserved across an edit.
    ///
    /// Only a file whose terminators are ALREADY uniform is normalized on write. A file
    /// with mixed endings is left exactly as it is, because "tidying" it would rewrite
    /// lines the person never touched.
    enum LineEnding: Sendable, Equatable {
        case lf, crlf, cr, mixedOrUnknown

        /// The literal this ending writes, or nil when the file is not to be normalized.
        var literal: String? {
            switch self {
            case .lf: return "\n"
            case .crlf: return "\r\n"
            case .cr: return "\r"
            case .mixedOrUnknown: return nil
            }
        }
    }

    /// The encoding the bytes were decoded with, and the one a write must re-encode to.
    let encoding: String.Encoding
    /// Whether the file began with a byte-order mark that a write has to re-emit.
    let hasByteOrderMark: Bool
    let lineEnding: LineEnding

    /// What a brand-new note this app creates is written as.
    static let utf8 = NoteTextEncoding(encoding: .utf8, hasByteOrderMark: false, lineEnding: .lf)
}

// MARK: - NoteReadOnlyReason

/// Why a particular file must not be written back. Nil means it may be.
///
/// The app opens whatever `.txt` files it finds, and some of them are not editable text:
/// a multi-gigabyte log, a binary blob someone named `.txt`, a file the sandbox will read
/// the directory entry for but not the contents of. Rather than guess, nvNotes shows what
/// it can and refuses to write — a note it cannot faithfully round-trip is one it has no
/// business rewriting.
enum NoteReadOnlyReason: Sendable, Equatable {
    /// Larger than `Preferences.maximumNoteByteSize`. Not read at all.
    case tooLarge(Int)
    /// Decoded, but the content is not plain text — NUL scalars or dense control bytes.
    case notText
    /// The bytes could not be read at all.
    case unreadable

    /// The file has not been OPENED yet, so the empty `body` this note carries is a
    /// placeholder, not the file's contents.
    ///
    /// The only transient case. `NoteStore.bootstrap()` builds a `Note` for every file
    /// before the first frame, but reads the BODIES of only the first
    /// `Preferences.bootstrapBodyBudget` rows plus the restored note, so launch costs a
    /// bounded number of reads. Every other note briefly has an empty body standing in for
    /// a file nobody has read. Without this case they reported `isEditable == true`, and
    /// selecting one showed an empty editor whose first keystroke debounced into an atomic
    /// write that replaced the real file with that one character.
    ///
    /// Cleared by `Note.apply(record:)` when the scan delivers the real record, which also
    /// re-enables the editor — see `NoteEditorRepresentable.updateNSView`.
    case contentsNotLoaded

    var message: String {
        switch self {
        case .tooLarge(let bytes):
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            return "This file is \(formatted), larger than nvNotes will open. It is shown here but cannot be edited."
        case .notText:
            return "This file does not contain plain text, so nvNotes will not edit it."
        case .unreadable:
            return "nvNotes could not read this file's contents, so it will not edit it."
        case .contentsNotLoaded:
            return "nvNotes is still loading this note, so it cannot be edited yet."
        }
    }

    /// What the person can actually do about it, or nil when there is nothing to suggest.
    ///
    /// Kept separate from `message` because the two are used in different places and only
    /// one of them belongs everywhere: `message` states the fact and is what the write
    /// refusal carries, while this is advice and is shown only by the alert that
    /// `NoteStore.announceReadOnly(_:)` raises when a note is opened. A sentence of
    /// guidance in a message field that also appears mid-sentence inside a write error
    /// would read as a non sequitur there.
    var remedy: String? {
        switch self {
        case .tooLarge:
            return "Open it in an application built for large files, or split it into "
                + "smaller notes."
        case .notText:
            return "If this file is not meant to be a note, move it out of the notes "
                + "folder. If it is, re-save it as plain text in another editor."
        case .unreadable:
            return "Check the file's permissions with File ▸ Get Info in the Finder, and "
                + "that the disk it is stored on is still connected and healthy."
        case .contentsNotLoaded:
            return nil
        }
    }

    /// Whether this describes a passing state rather than a property of the file.
    ///
    /// Only `.contentsNotLoaded` is transient — it means the launch budget has not read
    /// this file yet, and it clears itself a few hundred milliseconds later when the scan
    /// lands. Nothing may announce it to the person: an alert for a condition that
    /// resolves on its own, and that the person did nothing to cause, is noise.
    var isTransient: Bool {
        if case .contentsNotLoaded = self { return true }
        return false
    }
}

// MARK: - NoteFileRecord

/// One note as it exists on disk, in a form that can cross an actor boundary.
///
/// Produced by `NoteFileStore` and consumed on the main actor to create or refresh a
/// `Note`. It carries two derived values, both because computing them on the main actor
/// was measured to stall it at library scale (twenty thousand notes, optimized build):
///
///   - `libraryKey`, the canonical form of `url` the store files notes under — 325 ms to
///     derive for every record, which a rescan did on every app activation.
///   - `preview`, the list row's summary — 400 ms for every note the launch scan delivers
///     at once.
///
/// Both are pure functions of the record's own fields, computed where the record is
/// built, off the main actor. The lowercased search bytes are NOT carried: they are
/// built on demand, and only when a search actually runs.
struct NoteFileRecord: Sendable, Equatable {
    /// Location of the backing `.txt` file. Also the note's identity: two notes in one
    /// folder cannot share a filename, so this is unique by construction and survives
    /// the app being relaunched.
    let url: URL
    /// Filename with the extension removed. This is the note's title — nvNotes stores the
    /// title in the filename, not in file metadata or the body's first line.
    let title: String
    /// Full file contents, decoded as text.
    let body: String
    let modificationDate: Date
    /// Byte size as reported by the filesystem. Paired with `modificationDate` to detect
    /// external edits without re-reading and re-comparing whole files.
    let fileSize: Int

    /// How `body` was decoded, and how it must be re-encoded on write. Defaulted for the
    /// metadata-only records the scan produces for unchanged files, whose `body` is empty
    /// and is never applied to a `Note`.
    let encoding: NoteTextEncoding
    /// Why this file must not be written back, or nil when it may be.
    let readOnlyReason: NoteReadOnlyReason?

    /// True for a record that reports only a file's METADATA, because the scan found it
    /// unchanged and deliberately did not read it (see `NoteFileStore.scan(unchanged:)`).
    ///
    /// Such a record's `body`, `encoding`, and `readOnlyReason` are placeholders, not
    /// findings — the file was never opened. Building a `Note` from one would produce a
    /// blank note claiming to be editable UTF-8, whatever the file actually is. The rescan
    /// relies on always having an existing `Note` to keep instead; this flag is what lets
    /// it verify that rather than assume it.
    let isMetadataOnly: Bool

    /// `NoteFileStore.libraryKey(for: url)`: the key this record's note is filed under in
    /// the store's by-URL maps. Always that function's value — never anything else — so a
    /// key taken from a record and one computed from a URL agree by construction.
    let libraryKey: URL

    /// The list-row preview of `body`, or nil when the record's body is not the note's
    /// (a metadata-only record) or was never meant to be applied (a write's echo). A nil
    /// preview is computed from the body by whoever needs it. See `Note.makePreview`.
    let preview: String?

    /// Written out rather than left to the memberwise initializer purely so the two new
    /// members can carry defaults: a `let` with an inline default is EXCLUDED from the
    /// memberwise initializer, so it could not then be supplied by the reading path.
    init(url: URL,
         title: String,
         body: String,
         modificationDate: Date,
         fileSize: Int,
         encoding: NoteTextEncoding = .utf8,
         readOnlyReason: NoteReadOnlyReason? = nil,
         isMetadataOnly: Bool = false,
         libraryKey: URL? = nil,
         preview: String? = nil) {
        self.url = url
        self.title = title
        self.body = body
        self.modificationDate = modificationDate
        self.fileSize = fileSize
        self.encoding = encoding
        self.readOnlyReason = readOnlyReason
        self.isMetadataOnly = isMetadataOnly
        self.libraryKey = libraryKey ?? NoteFileStore.libraryKey(for: url)
        self.preview = preview
    }

    /// Cheap change probe used by the rescan diff. Two records for the same URL with an
    /// identical stamp are treated as unchanged and the existing `Note` is kept — body
    /// text is never compared, and for unchanged notes never even read.
    var changeStamp: ChangeStamp { ChangeStamp(modificationDate: modificationDate, fileSize: fileSize) }

    struct ChangeStamp: Sendable, Equatable {
        let modificationDate: Date
        let fileSize: Int
    }
}

// MARK: - Note

/// A single note, as the app holds it in memory.
@MainActor
final class Note: Identifiable {

    /// Stable identity for the process lifetime. NOT the URL: a rename changes the URL, and
    /// the list must follow a renamed note (keeping selection and scroll position) rather
    /// than treat it as a delete plus an insert.
    let id = UUID()

    /// Current location on disk. Changes when the note is renamed.
    private(set) var url: URL

    private(set) var title: String
    private(set) var body: String
    private(set) var modificationDate: Date

    /// How this note's file was decoded, and how a write has to re-encode it. Replayed by
    /// `NoteFileStore.write` so an edit never converts a file's encoding, byte-order mark,
    /// or line endings behind the person's back.
    private(set) var encoding: NoteTextEncoding
    /// Why this note must not be written to, or nil when it may be.
    private(set) var readOnlyReason: NoteReadOnlyReason?

    /// Whether nvNotes will write this note back. False for a file it cannot faithfully
    /// round-trip; the editor is put into a read-only state to match, and the store
    /// refuses the write besides.
    var isEditable: Bool { readOnlyReason == nil }

    /// Whether the backing file is Markdown (`.md`) rather than plain text. Decided by the
    /// extension alone. A rename keeps the extension; only File ▸ Convert to… changes it
    /// (see `NoteStore.convert(_:to:)`).
    var isMarkdown: Bool {
        url.pathExtension.lowercased() == Preferences.markdownFileExtension
    }

    /// The note's file format, as decided by `isMarkdown`.
    var format: NoteFileFormat { isMarkdown ? .markdown : .plainText }

    // MARK: Announcements
    //
    // Whether the person has already been told about this note's trouble, so the same
    // alert is not raised twice. Both live ON the note rather than in a by-URL set in the
    // store: a rename, a folder relocation, or a deletion then needs no bookkeeping — the
    // flag travels with the object, and a file that comes back under the same name is a
    // new `Note`, owed its own explanation. Owned and mutated by `NoteStore`.

    /// The last write failed and the failure has been reported. Cleared by the next write
    /// that succeeds, so a later failure is news again. See `NoteStore.write`.
    var hasReportedWriteFailure = false

    /// The read-only status has been announced. Cleared the moment the note reads back as
    /// editable, so a problem that is fixed and then recurs is news again. See
    /// `NoteStore.announceReadOnly(_:)`.
    var hasAnnouncedReadOnly = false

    /// Leading body text used for the two-line preview in the list row, with newlines
    /// folded to spaces and runs of whitespace collapsed so a note that opens with blank
    /// lines does not render as an empty preview. Computed once per body change.
    private(set) var preview: String

    // MARK: Search Caches
    //
    // Lowercased UTF-8 bytes of the title and body, held so the filter never touches
    // Swift's String machinery on the hot path. Unicode-correct case folding and grapheme
    // handling are too slow to run over every note on every keystroke; staying responsive
    // at twenty thousand notes requires working at the byte level. See NoteFilter.

    /// Lowercased UTF-8 bytes of the title, built ON DEMAND and cached until the title
    /// changes — the same arrangement as `bodyBytes`, and for the same reason.
    ///
    /// Nothing reads this until there is a QUERY: both readers (`NoteFilter.note(_:contains:)`
    /// and `NoteFilter.autocompleteIndex`) run only against a non-empty search string, and
    /// the launch query is always empty. Building it eagerly therefore spent a full Unicode
    /// case fold plus a UTF-8 re-encode and an allocation on every note in the library
    /// during `NoteStore.bootstrap()` — on the main thread, before the first frame — for
    /// bytes the first frame cannot use.
    var titleBytes: ContiguousArray<UInt8> {
        if let cachedTitleBytes { return cachedTitleBytes }
        let bytes = Note.searchBytes(from: title)
        cachedTitleBytes = bytes
        return bytes
    }

    /// Backing store for `titleBytes`. Nil means "not built since the title last changed".
    private var cachedTitleBytes: ContiguousArray<UInt8>?

    /// Lowercased UTF-8 bytes of the body, built ON DEMAND and cached until the body
    /// changes.
    ///
    /// Eagerly rebuilding this was the most expensive thing an ordinary keystroke did:
    /// `searchBytes` lowercases and re-encodes the whole body (~29µs for 100KB, ~490µs for
    /// 1MB), and `updateBodyFromEditor` ran it on every character even with no query in the
    /// field. Invalidating instead defers the cost to the first search after the edit, and
    /// a note that is never searched never builds or allocates the cache at all.
    var bodyBytes: ContiguousArray<UInt8> {
        if let cachedBodyBytes { return cachedBodyBytes }
        let bytes = Note.searchBytes(from: body)
        cachedBodyBytes = bytes
        return bytes
    }

    /// Backing store for `bodyBytes`. Nil means "not built since the body last changed".
    private var cachedBodyBytes: ContiguousArray<UInt8>?

    // MARK: Search Cursors
    //
    // How far into `titleBytes` / `bodyBytes` the current search has already matched.
    //
    // The mechanism behind INCREMENTAL search, within a single token. A token being typed
    // resumes from where its own previous prefix matched, so extending "fo" to "foo"
    // re-searches from that position rather than from the start of the field. A nil cursor
    // means the field does not contain the token.
    //
    // Tokens are NOT chained to one another: `NoteFilter` resets both cursors before each
    // fresh token, so every token is sought independently across the whole title and the
    // whole body. Matching is AND-across-tokens and unordered — "foo bar" matches a note
    // holding both, in either order, in either field. See the cursor semantics documented
    // on `NoteFilter.note(_:contains:tokenRange:resuming:)`.
    //
    // Also reset by `resetSearchCursors()` whenever the searchable text changes, since a
    // cursor is an offset into a specific byte array.
    var titleSearchCursor: Int?
    var bodySearchCursor: Int?

    // MARK: - Init

    init(record: NoteFileRecord) {
        self.url = record.url
        self.title = record.title
        self.body = record.body
        self.modificationDate = record.modificationDate
        self.encoding = record.encoding
        self.readOnlyReason = record.readOnlyReason
        self.preview = record.preview ?? Note.makePreview(from: record.body)
        // Neither byte cache is built here — both are on demand. See their declarations.
        self.cachedTitleBytes = nil
        self.cachedBodyBytes = nil
        self.titleSearchCursor = 0
        self.bodySearchCursor = 0
    }

    // MARK: - Mutation
    //
    // Every mutator that changes searchable text INVALIDATES the affected byte cache —
    // both are rebuilt on demand, see `titleBytes` and `bodyBytes` — and resets the
    // cursors. The reset is not optional: a cursor is an offset into a specific byte
    // array, so leaving a stale one behind after the array is replaced would let the next
    // incremental search resume from a meaningless position.

    /// Applies a record read back from disk. Used by the rescan path when an external
    /// edit is detected, and after the app's own writes to pick up the new mtime.
    func apply(record: NoteFileRecord) {
        let titleChanged = record.title != title
        let bodyChanged = record.body != body

        url = record.url
        modificationDate = record.modificationDate
        encoding = record.encoding
        readOnlyReason = record.readOnlyReason

        if titleChanged {
            title = record.title
            cachedTitleBytes = nil
        }
        if bodyChanged {
            body = record.body
            cachedBodyBytes = nil
            preview = record.preview ?? Note.makePreview(from: record.body)
        }
        if titleChanged || bodyChanged { resetSearchCursors() }
    }

    /// Updates the body from an in-app edit, before it has been written to disk. The
    /// on-disk mtime and size are deliberately left alone: they are refreshed from the
    /// filesystem once the debounced write actually lands, so the values here always
    /// describe the file rather than an intention to change it.
    func updateBodyFromEditor(_ newBody: String) {
        // The innermost of the three guards on a read-only note — the editor is made
        // non-editable and the store declines the update before ever reaching here. It is
        // repeated at the point of mutation so that no future caller can route around the
        // other two and leave the in-memory body describing a file that will never be
        // written to match it.
        guard isEditable else { return }
        // Compared code unit for code unit, not with `==`: Swift's string equality is
        // canonical equivalence, so an edit that only changed a character's normalization
        // ("é" retyped as "e" + combining accent) compared equal, was dropped here, and
        // never reached the file.
        guard !newBody.utf8.elementsEqual(body.utf8) else { return }
        body = newBody
        cachedBodyBytes = nil
        preview = Note.makePreview(from: newBody)
        resetSearchCursors()
    }

    /// Records the modification date the filesystem reported after this app wrote the
    /// note. Deliberately narrower than `apply(record:)`: the body must NOT be taken from
    /// that round-trip, because anything typed while the write was in flight is newer
    /// than what came back off disk and would be silently undone. (The file's size is not
    /// mirrored here at all — the store keeps the on-disk stamp in `lastScanStamps`.)
    func applyDiskStamp(modificationDate: Date) {
        self.modificationDate = modificationDate
    }

    /// Points the note at the same file under a folder that has moved. Nothing searchable
    /// changes — the filename, and so the title, is the same — so no cache is invalidated
    /// and no cursor is reset. See `NoteStore.relocateSourceFolderIfMoved()`.
    func relocate(to newURL: URL) {
        url = newURL
    }

    /// Updates the title and URL after a successful rename on disk.
    func applyRename(newTitle: String, newURL: URL) {
        title = newTitle
        url = newURL
        cachedTitleBytes = nil
        resetSearchCursors()
    }

    /// Returns both cursors to the start of their fields, so the next search examines
    /// each in full. Called whenever the searchable text changes, and by NoteFilter
    /// whenever a query cannot extend the previous one.
    func resetSearchCursors() {
        titleSearchCursor = 0
        bodySearchCursor = 0
    }

    // MARK: - Derived Values

    /// Lowercased UTF-8 bytes for searching.
    ///
    /// `lowercased()` rather than a hand-rolled ASCII fold so non-ASCII text still
    /// case-folds correctly — paid once per load or edit, never on the search path.
    /// Storing UTF-8 bytes lets the filter use `memmem` (see NoteFilter.firstOccurrence)
    /// instead of the far slower grapheme-aware `String.range(of:)`.
    nonisolated static func searchBytes(from string: String) -> ContiguousArray<UInt8> {
        ContiguousArray(string.lowercased().utf8)
    }

    /// Builds the list-row preview: the leading run of body text with all whitespace
    /// runs — newlines included — collapsed to single spaces.
    ///
    /// Only the first `Preferences.previewCharacterBudget` characters are examined. Two
    /// lines of 11pt text in a 322pt-wide row cannot display more than a fraction of
    /// that, so scanning further would be pure waste on a path that runs once per note
    /// per load.
    nonisolated static func makePreview(from body: String) -> String {
        var out = String()
        out.reserveCapacity(Preferences.previewCharacterBudget)

        var pendingSpace = false
        var consumed = 0

        for character in body {
            if consumed >= Preferences.previewCharacterBudget { break }
            consumed += 1

            if character.isWhitespace || character.isNewline {
                // Collapse any run of whitespace to a single space, and never emit a
                // leading one — a note beginning with blank lines should preview as its
                // first real text, not as indentation.
                if !out.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(character)
        }
        return out
    }
}

// MARK: - NoteFileFormat

/// The two formats a note's file can have. Its raw value is the file extension, which is
/// also how the choice is stored in `Preferences.newNoteFormatKey` — so reordering the
/// cases cannot reinterpret what someone chose.
enum NoteFileFormat: String, CaseIterable, Identifiable, Sendable {
    // In the order Settings lists them.
    case plainText = "txt"
    case markdown = "md"

    var id: String { rawValue }

    /// The extension a file in this format is given, lowercased and without its dot.
    var fileExtension: String {
        switch self {
        case .plainText: return Preferences.noteFileExtension
        case .markdown: return Preferences.markdownFileExtension
        }
    }

    /// The other format — what File ▸ Convert to… turns a note of this one into.
    var other: NoteFileFormat { self == .plainText ? .markdown : .plainText }

    /// The choice as worded in Settings' "Create new notes as" menu.
    var settingsTitle: String {
        switch self {
        case .plainText: return "plain text (.txt) files"
        case .markdown: return "Markdown (.md) files"
        }
    }

    /// "Convert to …" for a note currently in the OTHER format — the wording shared by
    /// the File menu and the list's contextual menu.
    var convertMenuTitle: String {
        switch self {
        case .plainText: return "Convert to plain text file"
        case .markdown: return "Convert to Markdown file"
        }
    }
}
