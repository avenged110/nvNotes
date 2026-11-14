// MARK: - NoteFileStore.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Every filesystem operation nvNotes performs, isolated to one actor.
//
// A note IS a .txt (or .md) file in a folder the person chose, its title IS the filename, and
// there is no database, index, or sidecar. Anything that edits those files — nvNotes, a
// text editor, Finder, a shell script — edits the library directly, and the app follows
// along (see 12.00 FolderMonitor.swift).
//
// Concurrency
// ───────────
// An `actor` so all disk I/O is off the main thread and serialized against itself: a
// rescan cannot interleave with a write, so the app can never read a file it is halfway
// through replacing. It deals exclusively in `Sendable` values and never sees a `Note`.
//
// Security scope
// ──────────────
// The app is sandboxed, so the chosen folder is reachable only inside a
// startAccessingSecurityScopedResource()/stop… bracket. This actor opens the scope once
// when a folder is adopted and holds it until a different folder replaces it, rather than
// bracketing every operation.

import Foundation
import Synchronization

// MARK: - NoteFileStoreError

enum NoteFileStoreError: Error, LocalizedError {
    case noSourceFolder
    case accessDenied(URL)
    case titleEmpty
    case nameAlreadyExists(String)
    /// A format conversion would land on a file that already exists: the title, in the
    /// format converted to.
    case convertedNameExists(String, NoteFileFormat)
    /// The note is one nvNotes will not write back — see `NoteReadOnlyReason`.
    case notEditable(NoteReadOnlyReason)
    /// The edited text contains characters the file's own encoding cannot represent, so
    /// writing it would have to substitute or drop them. Refused instead.
    case unrepresentableInFileEncoding(String)
    /// A write was aimed somewhere other than the adopted notes folder.
    case outsideSourceFolder(URL)

    var errorDescription: String? {
        switch self {
        case .noSourceFolder:
            return "No notes folder has been chosen."
        case .accessDenied(let url):
            return "nvNotes was not permitted to open \(url.lastPathComponent)."
        case .titleEmpty:
            return "A note's title cannot be empty."
        case .nameAlreadyExists(let name):
            return "A note named \"\(name)\" already exists in this folder."
        case .convertedNameExists(let name, let format):
            let kind = format == .markdown ? "A Markdown" : "A plain text"
            return "\(kind) note named \"\(name)\" already exists in this folder."
        case .notEditable(let reason):
            return reason.message
        case .unrepresentableInFileEncoding(let name):
            return """
                This note is stored in a legacy text encoding that cannot represent every \
                character now in it, so nvNotes did not save it. Copy the text elsewhere, \
                or re-save \(name) as UTF-8 in another editor.
                """
        case .outsideSourceFolder(let url):
            return "\(url.lastPathComponent) is not inside the chosen notes folder."
        }
    }
}

// MARK: - NoteFileStore

actor NoteFileStore: Loggable {
    nonisolated static let logTag = "[NoteFileStore]"

    /// The folder currently being read and written, with its security scope open.
    private var sourceFolder: URL?
    /// Whether `startAccessingSecurityScopedResource()` returned true for `sourceFolder`,
    /// and therefore whether a matching `stop…` is owed. A URL that did not need scoping
    /// (an unsandboxed debug run) returns false.
    private var holdsSecurityScope = false

    private let fileManager = FileManager.default

    /// Resource keys fetched in a single batch during enumeration, so the enumerator fills
    /// its cache from the directory read it is already doing rather than a stat() per file.
    static let scanResourceKeys: [URLResourceKey] = [
        .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .nameKey
    ]

    /// The same keys as a `Set`, built once — `resourceValues(forKeys:)` takes a Set and
    /// is called per directory entry.
    static let scanResourceKeySet = Set(scanResourceKeys)

    /// What a directory entry says about a note before its contents are read: everything
    /// the enumerator's batched stat supplies, and nothing that needs the file opened.
    ///
    /// The one shape every reader of the folder starts from — this actor's `scan`, its
    /// post-write `reread`, and `NoteStore.bootstrap()` — and the one place a
    /// `NoteFileRecord` is assembled from decoded text, so the three cannot disagree about
    /// which files are notes, what a note's title is, or how a record is filled in.
    struct NoteStub: Sendable {
        let url: URL
        let title: String
        let modified: Date
        let size: Int
        /// `libraryKey(for: url)`, derived once here and handed on in every record.
        let key: URL

        /// The record for this file once its contents have been decoded. The preview is
        /// built here too, so on the scan path it is built off the main actor.
        func record(decoded: DecodedNoteText) -> NoteFileRecord {
            NoteFileRecord(url: url, title: title, body: decoded.text,
                           modificationDate: modified, fileSize: size,
                           encoding: decoded.encoding,
                           readOnlyReason: decoded.readOnlyReason,
                           libraryKey: key,
                           preview: Note.makePreview(from: decoded.text))
        }

        /// The record for a file the scan found unchanged and did not open. See
        /// `NoteFileRecord.isMetadataOnly`.
        var metadataOnlyRecord: NoteFileRecord {
            NoteFileRecord(url: url, title: title, body: "",
                           modificationDate: modified, fileSize: size,
                           isMetadataOnly: true,
                           libraryKey: key)
        }
    }

    /// What a directory entry says about itself, or nil when it is not a note.
    ///
    /// Case-insensitive on the extension: a file saved as ".TXT" is still a note.
    nonisolated static func noteStub(at url: URL) -> NoteStub? {
        guard Preferences.supportedNoteFileExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        guard let values = try? url.resourceValues(forKeys: scanResourceKeySet),
              values.isRegularFile == true else { return nil }
        return NoteStub(url: url,
                        title: Self.title(ofFileAt: url),
                        modified: values.contentModificationDate ?? .distantPast,
                        size: values.fileSize ?? 0,
                        key: Self.libraryKey(for: url))
    }

    deinit {
        // A `deinit` cannot hop onto the actor's executor, so the scope is released
        // directly — sound because deinit runs only when no enqueued operation can still
        // be touching the URL.
        if holdsSecurityScope, let folder = sourceFolder {
            folder.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Folder Adoption

    /// Adopts `url` as the source folder, opening its security scope and releasing any
    /// previously held one. Passing nil relinquishes the current folder.
    ///
    /// - Returns: True when the folder is usable. False means the sandbox refused access,
    ///   which in practice means a stale bookmark the person needs to re-grant.
    @discardableResult
    func setSourceFolder(_ url: URL?) -> Bool {
        if let existing = sourceFolder, holdsSecurityScope {
            existing.stopAccessingSecurityScopedResource()
        }
        holdsSecurityScope = false
        sourceFolder = url

        guard let url else { return false }

        // A folder in the Trash is treated as gone, not adopted: the sandbox grants access
        // and every read and write succeeds, which is the problem. See `isInTrash(_:)`.
        if Self.isInTrash(url) {
            Self.log("Source folder is in the Trash: \(url.path(percentEncoded: false))")
            return false
        }

        holdsSecurityScope = url.startAccessingSecurityScopedResource()
        if !holdsSecurityScope {
            // Not necessarily fatal: a folder in the app's own container, or an
            // unsandboxed run, is reachable without a scope. So reachability is tested.
            let reachable = (try? url.checkResourceIsReachable()) ?? false
            if !reachable {
                Self.log("Security-scoped access refused for \(url.path(percentEncoded: false))")
                return false
            }
        }
        Self.log("Source folder adopted: \(url.path(percentEncoded: false))")
        return true
    }

    /// Whether the adopted folder still exists and is still a directory.
    ///
    /// Used to tell a folder that has DISAPPEARED apart from a scan that merely failed.
    /// The URL's cached resource values are cleared first, or the answer would be the one
    /// from before the folder was deleted.
    func sourceFolderIsReachable() -> Bool {
        guard var folder = sourceFolder else { return false }
        folder.removeAllCachedResourceValues()
        guard (try? folder.checkResourceIsReachable()) == true else { return false }
        let values = try? folder.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true else { return false }
        // A trashed folder is still perfectly reachable, which is why this is checked
        // alongside existence rather than being left to the reachability call.
        return !Self.isInTrash(folder)
    }

    /// Whether `url` currently sits inside a Trash folder.
    ///
    /// A folder moved to the Trash keeps its inode, so the bookmark follows it there and
    /// every read and write succeeds against its new location — meaning notes would go on
    /// being listed, edited, and created inside a folder the person has thrown away and
    /// the Finder may empty at any time. Treated as missing instead.
    ///
    /// Two tests, since neither alone covers every case:
    ///
    ///   • The volume's own trash directory, resolved for this URL. Authoritative for the
    ///     boot volume (`~/.Trash`) and external volumes
    ///     (`/Volumes/X/.Trashes/<uid>`), so it is correct for a notes folder on a
    ///     removable disk.
    ///   • A literal `.Trash` / `.Trashes` path component, for a network or synthesized
    ///     volume whose trash cannot be resolved.
    ///
    /// `static`/nonisolated so `NoteStore.bootstrap()` can reach the identical rule
    /// synchronously at launch.
    static func isInTrash(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        let components = standardized.pathComponents
        if components.contains(".Trash") || components.contains(".Trashes") { return true }

        guard let trashPath = trashDirectoryPath(appropriateFor: standardized) else {
            return false
        }
        let path = standardized.path(percentEncoded: false)
        return path == trashPath || path.hasPrefix(trashPath + "/")
    }

    /// The trash directory serving `url`'s volume, memoized by volume.
    ///
    /// `FileManager.url(for: .trashDirectory, appropriateFor:)` is a filesystem query, not
    /// a string computation — it resolves the volume and can be slow on a network or
    /// removable mount. Launch alone asks three times for the same folder
    /// (`NoteStore.bootstrap`, `setSourceFolder`, `sourceFolderIsReachable`), and every
    /// rescan asks again.
    ///
    /// Keyed by the volume's mount path rather than cached as a single value, because the
    /// answer differs per volume — `~/.Trash` on the boot disk, `/Volumes/X/.Trashes/<uid>`
    /// on an external one — and this app can be pointed at either. Volumes come and go, so
    /// a miss simply resolves again; nothing is invalidated, since a mount point's trash
    /// location does not move while it is mounted.
    private static let trashPathCache = TrashPathCache()

    private static func trashDirectoryPath(appropriateFor url: URL) -> String? {
        let volume = (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume
        let key = volume?.standardizedFileURL.path(percentEncoded: false) ?? "/"

        if let cached = trashPathCache.value(forKey: key) { return cached.path }

        let resolved = try? FileManager.default.url(for: .trashDirectory,
                                                    in: .userDomainMask,
                                                    appropriateFor: url,
                                                    create: false)
        let path = resolved?.standardizedFileURL.path(percentEncoded: false)
        trashPathCache.store(path, forKey: key)
        return path
    }

    /// Tiny lock-guarded box for `trashPathCache`. `isInTrash` is `nonisolated static` and
    /// is called from the main actor (`NoteStore.bootstrap`) as well as from this actor, so
    /// the cache cannot live on either one.
    ///
    /// A `Mutex` rather than an `NSLock` beside a bare dictionary: the mutex owns the
    /// dictionary, so the compiler proves every access is under the lock and the class is
    /// `Sendable` without an `@unchecked` promise.
    ///
    /// An entry whose `path` is nil records that the lookup FAILED, so a folder on a volume
    /// with no reachable trash is not re-queried on every rescan.
    private final class TrashPathCache: Sendable {
        /// One resolved answer. A struct rather than a bare `String?` so that "resolved to
        /// nothing" is storable and distinguishable from "never asked".
        struct Entry: Sendable { let path: String? }

        private let storage = Mutex<[String: Entry]>([:])

        func value(forKey key: String) -> Entry? {
            storage.withLock { $0[key] }
        }

        func store(_ path: String?, forKey key: String) {
            storage.withLock { $0[key] = Entry(path: path) }
        }
    }

    // MARK: - Scanning

    /// Reads every note file (`.txt`, `.md`) in the source folder and returns one record per note.
    ///
    /// - Parameter unchanged: Change stamps from the previous scan, keyed by
    ///   `libraryKey(for:)`. Any file whose modification date and size both match its
    ///   previous stamp is reported with an empty body and NOT read from disk — the caller
    ///   keeps the `Note` it has, body and search caches intact. On a steady-state rescan
    ///   this reduces the work to one directory read plus one file read.
    ///
    /// Non-recursive: the notes folder is flat, and subdirectories are skipped.
    ///
    /// The files that must actually be READ are decoded CONCURRENTLY, in bounded chunks.
    /// At launch that is every note the bootstrap's body budget did not cover, and
    /// `decodeText` is not merely I/O — it decodes candidates, proves each by re-encoding
    /// it back to the file's own bytes, and sweeps the result for non-text scalars. Done
    /// one file at a time that work is the whole cost of getting from the first frame to a
    /// fully-loaded library.
    ///
    /// Safe to parallelize because `decodeText` is `nonisolated static` over `Sendable`
    /// inputs and every record is `Sendable`. Record ORDER is irrelevant: `NoteStore.rescan`
    /// files each record by URL and sorts the result into display order regardless.
    ///
    /// NOT `async`, and that is load-bearing. An actor is only serialized between its
    /// suspension points, and this method used to have one — it awaited a task group for
    /// the concurrent decode. Any other call could run on the actor during that wait, so a
    /// note created, renamed, or deleted while a large scan was decoding was missing from
    /// (or stale in) the records the scan then returned, and `NoteStore.rescan` reconciled
    /// the library against them: the note just created vanished from the list with its
    /// editor, and what had been typed into it was never written. The decode is therefore
    /// fanned out with `concurrentPerform`, which parallelizes without suspending, so the
    /// header's claim — a rescan cannot interleave with a write — holds for every scan.
    func scan(unchanged: [URL: NoteFileRecord.ChangeStamp]) throws -> [NoteFileRecord] {
        guard let folder = sourceFolder else { throw NoteFileStoreError.noSourceFolder }

        let contents = try fileManager.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Self.scanResourceKeys,
            // .skipsSubdirectoryDescendants is redundant for the non-recursive
            // contentsOfDirectory API but is stated for intent; skipping hidden files
            // keeps .DS_Store and editor swap files out of the library.
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])

        // Partitioned before any file is opened, so the concurrent pass below has nothing
        // to decide and the unchanged files cost nothing beyond the stat the enumerator
        // already did.
        var records: [NoteFileRecord] = []
        records.reserveCapacity(contents.count)
        var pending: [NoteStub] = []

        for url in contents {
            guard let stub = Self.noteStub(at: url) else { continue }

            // Unchanged since the last scan — report the stamp and skip the read. Looked
            // up by canonical key, since the enumerated URL can differ in Unicode
            // composition alone (see `libraryKey(for:)`).
            if let previous = unchanged[stub.key],
               previous.modificationDate == stub.modified,
               previous.fileSize == stub.size {
                records.append(stub.metadataOnlyRecord)
                continue
            }
            pending.append(stub)
        }

        guard !pending.isEmpty else { return records }

        // One chunk stays on this task for a small scan, so a handful of changed files —
        // the steady-state rescan — pays no task-group overhead at all.
        guard pending.count > Self.scanChunkSize else {
            records.append(contentsOf: pending.map(Self.read))
            return records
        }

        // Chunked rather than one iteration per file: the per-iteration overhead would
        // otherwise swamp the decode it is meant to parallelize at twenty thousand notes.
        let chunkSize = Self.scanChunkSize
        // An immutable copy for the concurrent closure to read.
        let stubs = pending
        let chunkCount = (stubs.count + chunkSize - 1) / chunkSize
        let decoded = Mutex<[NoteFileRecord]>([])
        decoded.withLock { $0.reserveCapacity(stubs.count) }
        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
            let start = chunk * chunkSize
            let batch = stubs[start..<min(start + chunkSize, stubs.count)].map(Self.read)
            // One short append per chunk; the decoding above is outside the lock.
            decoded.withLock { $0.append(contentsOf: batch) }
        }
        records.append(contentsOf: decoded.withLock { $0 })
        return records
    }

    /// How many files one concurrent scan task decodes. Also the threshold below which the
    /// scan stays entirely on the calling task.
    private static let scanChunkSize = 256

    /// Decodes one file the scan has decided it must read into its record. The stub
    /// carries the metadata the enumerator already supplied, so this needs no second stat.
    /// `nonisolated static` so it can run on whichever executor the task group puts it on.
    private nonisolated static func read(_ stub: NoteStub) -> NoteFileRecord {
        stub.record(decoded: decodeText(at: stub.url, knownSize: stub.size))
    }

    /// Reads one file's contents and current stamp. Used after a write, to pick up the
    /// modification date the filesystem actually recorded rather than assuming one.
    func reread(url: URL) -> NoteFileRecord? {
        // Cached resource values are cleared: URL returns what it read previously, and
        // every caller here is asking because the file has just changed. A post-write
        // re-read would otherwise return the pre-write stamp, and the next scan would read
        // the newer mtime, conclude the note was edited externally, and push the file's
        // contents back into an editor the person is still typing in.
        var url = url
        url.removeAllCachedResourceValues()
        guard let stub = Self.noteStub(at: url) else { return nil }
        return Self.read(stub)
    }

    // MARK: - Writing

    /// Runs `body` inside an `NSFileCoordinator` write claim on `url`.
    ///
    /// Every mutation this app makes goes through here. A notes folder often lives in
    /// iCloud Drive, Dropbox, or another synced location, and file coordination is how
    /// macOS lets those services (and any other coordinating editor) hold off during a
    /// write and be told when it finished. An uncoordinated write is what turns an atomic
    /// replace into a sync conflict or a half-uploaded file.
    ///
    /// No `NSFilePresenter` is registered anywhere in the app, so these claims only
    /// serialize against other processes. The accessor must write to the URL the
    /// coordinator hands back, never the original.
    private func coordinated(writingTo url: URL,
                             options: NSFileCoordinator.WritingOptions,
                             _ body: (URL) throws -> Void) throws {
        var accessorError: (any Error)?
        var coordinatorError: NSError?
        unsafe NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: options, error: &coordinatorError
        ) { effectiveURL in
            do { try body(effectiveURL) } catch { accessorError = error }
        }
        // The accessor's failure is reported ahead of the coordinator's generic wrapper.
        if let accessorError { throw accessorError }
        if let coordinatorError { throw coordinatorError }
    }

    /// Runs a move inside a coordinated claim on BOTH endpoints.
    ///
    /// The two-URL form is the one documented for a move: the single-URL form claims only
    /// the source, leaving another process free to be writing the destination as the item
    /// lands. `.forMoving` on the source, `.forReplacing` on the destination.
    private func coordinatedMove(from source: URL, to destination: URL) throws {
        var accessorError: (any Error)?
        var coordinatorError: NSError?
        unsafe NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: source, options: .forMoving,
            writingItemAt: destination, options: .forReplacing,
            error: &coordinatorError
        ) { effectiveSource, effectiveDestination in
            do { try fileManager.moveItem(at: effectiveSource, to: effectiveDestination) }
            catch { accessorError = error }
        }
        if let accessorError { throw accessorError }
        if let coordinatorError { throw coordinatorError }
    }

    /// Whether `url` is a direct child of the adopted source folder.
    ///
    /// Checked before every write. Note URLs all come from an enumeration of that folder,
    /// so this should always hold — it is the backstop against a bug upstream (a stale
    /// `Note` held across a folder change, a URL from a title that escaped sanitization)
    /// turning into a write elsewhere on disk.
    private func isInsideSourceFolder(_ url: URL) -> Bool {
        guard let folder = sourceFolder else { return false }
        let parent = url.standardizedFileURL.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        return parent.path(percentEncoded: false) == root.path(percentEncoded: false)
    }

    /// Writes `body` to `url` in the encoding the file already uses, returning the record
    /// the file has after the write.
    ///
    /// Three things have to be true before a byte is written, and all three are checked
    /// here rather than trusted from the caller:
    ///
    ///   • The note is one nvNotes will write at all (`profile.readOnlyReason == nil`).
    ///   • The target is inside the adopted notes folder.
    ///   • The text is fully representable in the file's own encoding — otherwise the
    ///     write is refused rather than made lossy.
    ///
    /// The write is atomic: besides crash safety, an atomic replace produces exactly one
    /// filesystem event rather than the truncate-then-append pair that would let the
    /// monitor observe — and the app briefly display — an empty note.
    @discardableResult
    func write(body: String,
               to url: URL,
               encoding profile: NoteTextEncoding,
               readOnlyReason: NoteReadOnlyReason?) throws -> NoteFileRecord? {
        if let readOnlyReason { throw NoteFileStoreError.notEditable(readOnlyReason) }
        guard isInsideSourceFolder(url) else {
            throw NoteFileStoreError.outsideSourceFolder(url)
        }
        guard let data = Self.encode(body: body, as: profile) else {
            throw NoteFileStoreError.unrepresentableInFileEncoding(url.lastPathComponent)
        }

        // The stamp is captured INSIDE the coordination claim, and reads only metadata.
        // Inside the claim: read afterwards, another process could have replaced the file,
        // and recording that stamp as ours would make the next scan skip the file and hide
        // that edit. Metadata only: decoding the whole file back just to keep two numbers
        // was needless work on every debounced write of a large note.
        //
        // No writing option: this is an ordinary save of the same document. `.forReplacing`
        // means "this file is being swapped for a DIFFERENT one", and tells every other
        // process presenting the file — another editor that has it open, a sync service —
        // to treat that as a deletion, which can make it close the document. A rename's
        // destination does take `.forReplacing`; see `coordinatedMove`.
        var stamp: NoteFileRecord.ChangeStamp?
        try coordinated(writingTo: url, options: []) { target in
            try Self.replaceContents(of: target, with: data)
            // Re-asserted because the replace above does not carry the attribute across.
            Self.writeDeclaredTextEncoding(profile.encoding, to: target)
            stamp = Self.stamp(of: target)
        }
        guard let stamp else { return nil }

        return NoteFileRecord(
            url: url,
            title: Self.title(ofFileAt: url),
            // The caller takes only the stamp; `body` is echoed back rather than re-read
            // so applying it could not undo anything typed while the write was in flight.
            body: body,
            modificationDate: stamp.modificationDate,
            fileSize: stamp.fileSize,
            encoding: profile,
            readOnlyReason: nil)
    }

    /// The modification date and size of `url` as they are right now, with no file read.
    ///
    /// Cached resource values are cleared first: `URL` returns what it read previously,
    /// and every caller here is asking precisely because the file has just changed.
    private static func stamp(of url: URL) -> NoteFileRecord.ChangeStamp? {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return nil }
        return NoteFileRecord.ChangeStamp(modificationDate: values.contentModificationDate ?? .distantPast,
                                          fileSize: values.fileSize ?? 0)
    }

    /// Atomically replaces the contents of an existing file, keeping everything about the
    /// file that is not its contents.
    ///
    /// `Data.write(to:options:.atomic)` writes a NEW file beside the old one and renames
    /// it over the top, so the note that survives is a temporary file wearing the old
    /// one's name — and everything the filesystem knew about the original outside its
    /// bytes (Finder tags, the text-encoding attribute, permissions, the creation date) is
    /// gone. `replaceItemAt` swaps the contents while leaving the catalog record in place,
    /// preserving all of that.
    ///
    /// A missing original falls back to a plain atomic write, which creates it: a note
    /// deleted in the Finder while its edit was still in the debounce window arrives here
    /// with nothing to replace, and re-creating it keeps the person's last keystrokes.
    private static func replaceContents(of url: URL, with data: Data) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path(percentEncoded: false)) else {
            try data.write(to: url, options: .atomic)
            return
        }

        // Written into the note's own directory: `replaceItemAt` requires the replacement
        // on the same volume, and the temp directory frequently is not. The leading dot
        // keeps it out of the scan while it exists.
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".nvNotes-write-\(UUID().uuidString)", isDirectory: false)
        try data.write(to: staging, options: .atomic)

        do {
            _ = try fileManager.replaceItemAt(url, withItemAt: staging, backupItemName: nil, options: [])
        } catch {
            // Best-effort cleanup: `replaceItemAt` usually consumes or removes the staging
            // file itself, but a repeatedly failing write must not litter the folder with
            // hidden files.
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }

    /// Creates a new note file titled `title`, returning its record.
    ///
    /// A title collision appends a numeric suffix — "Untitled", "Untitled 2", "Untitled 3"
    /// — rather than failing or overwriting, so repeated "New Note" works without
    /// prompting.
    ///
    /// `.withoutOverwriting` makes the create itself fail if the name was taken in the
    /// interval, and the loop tries the next suffix — no `fileExists`-then-`.atomic` race
    /// that could clobber a file appearing in the window.
    func createNote(title: String, format: NoteFileFormat = .plainText) throws -> NoteFileRecord {
        guard let folder = sourceFolder else { throw NoteFileStoreError.noSourceFolder }

        let base = Self.sanitize(title: title)
        guard !base.isEmpty else { throw NoteFileStoreError.titleEmpty }

        // A new note starts empty; the person is about to type into it.
        let data = Data()
        var lastError: (any Error)?

        for suffix in 1...Preferences.uniqueNameAttemptLimit {
            let candidate = Self.candidateURL(forTitle: base, suffix: suffix, in: folder,
                                              fileExtension: format.fileExtension)
            // A title is one name whatever the format behind it: with "Ideas.md" in the
            // folder, a new "Ideas.txt" would be a second note called "Ideas". Treated as
            // taken, exactly as an existing "Ideas.txt" is below.
            if siblingFormatExists(for: candidate) { continue }
            do {
                try coordinated(writingTo: candidate, options: []) { target in
                    try data.write(to: target, options: .withoutOverwriting)
                }
            } catch let error as NSError {
                // EEXIST is the expected outcome of a taken name and means "try the next
                // suffix"; anything else is a real failure and is reported as such.
                let isCollision = (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError)
                    || (error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST))
                guard isCollision else { throw error }
                lastError = error
                continue
            }

            // Both best-effort: the note is correct whether or not the volume records
            // them. The extension is hidden so a folder of notes reads as titles in the
            // Finder; the encoding is annotated so the next program need not guess.
            Self.hideFilenameExtension(at: candidate)
            Self.writeDeclaredTextEncoding(NoteTextEncoding.utf8.encoding, to: candidate)

            guard let record = reread(url: candidate) else {
                throw NoteFileStoreError.accessDenied(candidate)
            }
            Self.log("Created note \(record.title)")
            return record
        }

        Self.log("Exhausted unique-name attempts for \(base)")
        throw lastError ?? NoteFileStoreError.nameAlreadyExists(base)
    }

    /// Renames the note at `url` to `newTitle`, returning its record at the new location.
    ///
    /// Unlike creation, a collision here is an error rather than something to work around:
    /// the person typed this specific name, so silently storing the note under a different
    /// one would be worse than telling them the name is taken.
    ///
    /// Sameness is decided by the file's identity, not by comparing paths. On a
    /// case-insensitive volume "Notes" and "notes" are the SAME file, so a case-only
    /// rename must not report "a note with that name already exists". A case-only change
    /// is performed as a move through a temporary name, since a direct move onto oneself
    /// is rejected.
    func rename(url: URL, to newTitle: String) throws -> NoteFileRecord {
        guard let folder = sourceFolder else { throw NoteFileStoreError.noSourceFolder }
        guard isInsideSourceFolder(url) else {
            throw NoteFileStoreError.outsideSourceFolder(url)
        }

        let sanitized = Self.sanitize(title: newTitle)
        guard !sanitized.isEmpty else { throw NoteFileStoreError.titleEmpty }

        // The note keeps its own format: renaming "Ideas.md" must never turn it into
        // "Ideas.txt". Lowercased, so a ".TXT" is still normalized to ".txt" on rename as
        // it always was.
        let destination = Self.candidateURL(forTitle: sanitized, suffix: 1, in: folder,
                                            fileExtension: url.pathExtension.lowercased())

        // Byte-identical path: genuinely nothing to do.
        if destination.standardizedFileURL == url.standardizedFileURL {
            guard let record = reread(url: url) else { throw NoteFileStoreError.accessDenied(url) }
            return record
        }

        let destinationExists = fileManager.fileExists(atPath: destination.path(percentEncoded: false))

        // The same title in the OTHER format is a collision too — see `createNote`. Not
        // when the title is unchanged but for its case: a pair that already shares a title
        // (both files were put there by something else) may still have its case corrected.
        let isCaseOnlyChange = Self.title(ofFileAt: url)
            .compare(sanitized, options: .caseInsensitive) == .orderedSame
        if !isCaseOnlyChange, siblingFormatExists(for: destination) {
            throw NoteFileStoreError.nameAlreadyExists(sanitized)
        }

        if destinationExists {
            guard Self.isSameFile(url, destination) else {
                throw NoteFileStoreError.nameAlreadyExists(sanitized)
            }
            // Same file, different spelling of its name — a case-only rename on a
            // case-insensitive volume. Two moves through a name nothing else holds.
            let staging = Self.stagingURL(near: destination)
            try coordinatedMove(from: url, to: staging)
            do {
                try coordinatedMove(from: staging, to: destination)
            } catch {
                // Never leave the note parked under the staging name — best-effort, but the
                // difference between a failed rename and a lost note.
                try? fileManager.moveItem(at: staging, to: url)
                throw error
            }
        } else {
            try coordinatedMove(from: url, to: destination)
        }

        // Re-asserted at the new name: the flag is a property of the file, and a move
        // through a staging name can leave it behind.
        Self.hideFilenameExtension(at: destination)

        guard let record = reread(url: destination) else {
            throw NoteFileStoreError.accessDenied(destination)
        }
        Self.log("Renamed note to \(record.title)")
        return record
    }

    /// Whether a note with `url`'s title exists in one of the OTHER supported formats —
    /// "Ideas.md" for "Ideas.txt", and the reverse.
    ///
    /// A check, not a reservation: a file that appears between this and the write is not
    /// caught, and does not need to be. Two notes sharing a title in different formats is
    /// a state the app tolerates (a folder can arrive that way); this only keeps the app
    /// from being the one to create it.
    private func siblingFormatExists(for url: URL) -> Bool {
        let own = url.pathExtension.lowercased()
        let stem = url.deletingPathExtension()
        return Preferences.supportedNoteFileExtensions.contains { other in
            other != own && fileManager.fileExists(
                atPath: stem.appendingPathExtension(other).path(percentEncoded: false))
        }
    }

    /// Converts the note at `url` to `format` by giving its file that format's extension,
    /// returning its record at the new location.
    ///
    /// Only the name changes. Both formats are plain text on disk, so the bytes, their
    /// encoding, and the title are carried over exactly; it is a move, not a rewrite. A
    /// note already in `format` (whatever its extension's case) is left alone.
    ///
    /// A file already holding the destination name is an error, never overwritten — the
    /// app tolerates a folder that arrives with "Ideas.txt" and "Ideas.md" side by side,
    /// and converting one onto the other would destroy a note. The move itself refuses an
    /// existing destination too, so a file appearing after the check is not clobbered.
    func convert(url: URL, to format: NoteFileFormat) throws -> NoteFileRecord {
        guard sourceFolder != nil else { throw NoteFileStoreError.noSourceFolder }
        guard isInsideSourceFolder(url) else {
            throw NoteFileStoreError.outsideSourceFolder(url)
        }

        let own = url.pathExtension.lowercased()
        if own == format.fileExtension {
            guard let record = reread(url: url) else { throw NoteFileStoreError.accessDenied(url) }
            return record
        }

        let destination = url.deletingPathExtension().appendingPathExtension(format.fileExtension)
        if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
            throw NoteFileStoreError.convertedNameExists(Self.title(ofFileAt: url), format)
        }
        try coordinatedMove(from: url, to: destination)

        // Re-asserted at the new name, as a rename does: the flag is per name.
        Self.hideFilenameExtension(at: destination)

        guard let record = reread(url: destination) else {
            throw NoteFileStoreError.accessDenied(destination)
        }
        Self.log("Converted note \(record.title) to .\(format.fileExtension)")
        return record
    }

    /// Moves the note at `url` to the Trash.
    ///
    /// `trashItem` rather than `removeItem`: deleting a note is not the app's to make
    /// irreversible.
    ///
    /// Returns where the note now is in the Trash, so the deletion can be undone (see
    /// `restore(from:to:)`), or nil if the system did not say.
    @discardableResult
    func delete(url: URL) throws -> URL? {
        guard isInsideSourceFolder(url) else {
            throw NoteFileStoreError.outsideSourceFolder(url)
        }
        var trashedURL: URL?
        try coordinated(writingTo: url, options: .forDeleting) { target in
            var resulting: NSURL?
            try unsafe fileManager.trashItem(at: target, resultingItemURL: &resulting)
            trashedURL = resulting as URL?
        }
        Self.log("Trashed note \(url.lastPathComponent)")
        return trashedURL
    }

    /// Moves a note trashed by `delete(url:)` back to `url`, where it was, undoing the
    /// deletion.
    ///
    /// Refused if a note of that title — in either format — has since taken its place;
    /// the move never replaces anything.
    func restore(from trashedURL: URL, to url: URL) throws -> NoteFileRecord {
        guard isInsideSourceFolder(url) else {
            throw NoteFileStoreError.outsideSourceFolder(url)
        }
        let title = url.deletingPathExtension().lastPathComponent
        if fileManager.fileExists(atPath: url.path(percentEncoded: false))
            || siblingFormatExists(for: url) {
            throw NoteFileStoreError.nameAlreadyExists(title)
        }
        try coordinatedMove(from: trashedURL, to: url)
        guard let record = reread(url: url) else {
            throw NoteFileStoreError.accessDenied(url)
        }
        Self.log("Restored note \(url.lastPathComponent) from the Trash")
        return record
    }

    // MARK: - Helpers

    // MARK: Unicode Normalization

    // A filename is whatever the volume handed back, in whatever Unicode composition that
    // volume stores. HFS+ decomposes every name it is given, so a note created here as
    // "café" (NFC) enumerates back as "cafe\u{301}" (NFD) — the same name to the
    // filesystem, a different `String` and `URL` to Swift.
    //
    // Left alone, the consequences are not cosmetic. `notesByURL` is keyed by URL, so a
    // rescan enumerating the decomposed spelling of a note created under the composed one
    // finds no existing `Note`, builds a second, and drops the first — losing the
    // selection, the search caches, and any pending write's identity. And `Note.titleBytes`
    // is raw UTF-8, so a title stored decomposed does not match the composed text a person
    // types into the search field: the note is unfindable by its own name.

    /// A note's title as derived from its filename, in composed (NFC) form.
    ///
    /// Every path that turns a file into a title goes through here — the scan, the
    /// post-write re-read, and `NoteStore.bootstrap()` via `noteStub` — so a note is never
    /// represented in two normalizations at once.
    nonisolated static func title(ofFileAt url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
    }

    /// The key under which a note's URL is filed in the store's by-URL maps.
    ///
    /// NOT used as the URL anything is read from or written to: `Note.url` and
    /// `NoteFileRecord.url` stay exactly as the filesystem reported them, the spelling
    /// guaranteed to address the file on every volume. This is only for equality — where
    /// "the same file" must mean the same key regardless of composition.
    nonisolated static func libraryKey(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        let composed = name.precomposedStringWithCanonicalMapping
        guard composed != name else { return standardized }
        return standardized.deletingLastPathComponent()
            .appendingPathComponent(composed, isDirectory: false)
    }

    // MARK: Extended Attributes

    /// The extended attribute Apple's text editors use to record how a plain-text file is
    /// encoded. Its value is `<IANA charset name>;<CFStringEncoding as a decimal number>`.
    private static let textEncodingAttributeName = "com.apple.TextEncoding"

    /// The encoding `url` declares in its `com.apple.TextEncoding` attribute, or nil.
    ///
    /// The numeric field is authoritative when present — a `CFStringEncoding` names an
    /// encoding exactly, while the IANA name ahead of it is a coarser label several
    /// encodings share — and the name is the fallback.
    ///
    /// Never trusted on its own: the value is a claim by whichever program last saved the
    /// file, and it enters `decodeText` as one more candidate that must reproduce the
    /// file's bytes exactly before it is believed.
    nonisolated static func declaredTextEncoding(at url: URL) -> String.Encoding? {
        let path = url.path(percentEncoded: false)
        var value = [CChar](repeating: 0, count: 128)
        let length = unsafe path.withCString { cPath in
            unsafe getxattr(cPath, textEncodingAttributeName, &value, value.count - 1, 0, 0)
        }
        guard length > 0 else { return nil }
        // `getxattr` reports how many bytes it wrote; take exactly those so
        // `String(validating:as:)`, which validates the whole sequence including a
        // trailing NUL, sees only the real payload.
        guard let declaration = String(validating: value.prefix(length), as: UTF8.self) else {
            return nil
        }

        let fields = declaration.split(separator: ";", omittingEmptySubsequences: false)
        if fields.count >= 2, let raw = UInt32(fields[1].trimmingCharacters(in: .whitespaces)) {
            let converted = CFStringConvertEncodingToNSStringEncoding(raw)
            if converted != kCFStringEncodingInvalidId { return String.Encoding(rawValue: converted) }
        }
        guard let name = fields.first, !name.isEmpty else { return nil }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// Records how this app just wrote `url`, in the attribute every other text editor on
    /// the system reads.
    ///
    /// Matters most for the files nvNotes is most careful with: a MacRoman or Windows-1252
    /// note carries nothing in its bytes that says so, and without this attribute the next
    /// program to open it guesses — and guesses differently. Writing down the answer this
    /// app worked out stops the file being re-guessed into mojibake.
    ///
    /// Best-effort and silent on failure: not every volume supports extended attributes
    /// (FAT, many network mounts), and an un-annotated note is still a good note.
    @discardableResult
    nonisolated static func writeDeclaredTextEncoding(_ encoding: String.Encoding, to url: URL) -> Bool {
        let cfEncoding = CFStringConvertNSStringEncodingToEncoding(encoding.rawValue)
        guard cfEncoding != kCFStringEncodingInvalidId else { return false }
        guard let ianaName = CFStringConvertEncodingToIANACharSetName(cfEncoding) as String? else {
            return false
        }
        let declaration = "\(ianaName);\(cfEncoding)"
        let path = url.path(percentEncoded: false)
        let result = unsafe path.withCString { cPath in
            unsafe declaration.withCString { cValue in
                unsafe setxattr(cPath, textEncodingAttributeName, cValue, declaration.utf8.count, 0, 0)
            }
        }
        return result == 0
    }

    /// Hides the note's extension in the Finder, so a folder of notes reads as "Meeting
    /// Tuesday", not "Meeting Tuesday.txt". Applied only to files this app creates or
    /// renames. Best-effort: a volume that will not record the flag is not a reason to
    /// fail a write.
    nonisolated static func hideFilenameExtension(at url: URL) {
        var url = url
        var values = URLResourceValues()
        values.hasHiddenExtension = true
        try? url.setResourceValues(values)
    }

    // MARK: Decoding

    /// One file's contents together with everything a faithful write-back needs to know
    /// about how they were stored.
    struct DecodedNoteText: Sendable {
        let text: String
        let encoding: NoteTextEncoding
        /// Nil when the file may be written back.
        let readOnlyReason: NoteReadOnlyReason?

        static let empty = DecodedNoteText(text: "", encoding: .utf8, readOnlyReason: nil)

        /// The placeholder for a file `NoteStore.bootstrap()` has listed but not yet
        /// opened. See `NoteReadOnlyReason.contentsNotLoaded`.
        static let contentsNotLoaded = DecodedNoteText(text: "", encoding: .utf8,
                                                       readOnlyReason: .contentsNotLoaded)
    }

    /// Byte-order marks, longest first — UTF-32LE's mark begins with UTF-16LE's, so a
    /// shortest-first scan would misidentify every UTF-32LE file as UTF-16LE.
    private static let byteOrderMarks: [(bytes: [UInt8], encoding: String.Encoding)] = [
        ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian),
        ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
        ([0xEF, 0xBB, 0xBF],       .utf8),
        ([0xFE, 0xFF],             .utf16BigEndian),
        ([0xFF, 0xFE],             .utf16LittleEndian),
    ]

    /// Reads a text file and reports how it was stored, so the same bytes can be put back.
    ///
    /// The most important routine in the app for not damaging someone's files, since
    /// nvNotes edits files it did not create. Reading is permissive — an old library does
    /// contain UTF-16 and legacy single-byte files — but every permissive decision is
    /// RECORDED and replayed by `write`, so a file arrives and departs in the same
    /// encoding, byte-order mark, and line endings.
    ///
    /// The order of attempts:
    ///
    ///   1. A byte-order mark, if present. Authoritative, and the only way to tell
    ///      UTF-16LE from a Latin-1 file that happens to start with those two bytes.
    ///   2. UTF-8 without a mark — what this app writes and what essentially every modern
    ///      editor produces.
    ///   3. The encoding the file DECLARES in its `com.apple.TextEncoding` extended
    ///      attribute, which is what TextEdit and the rest of the system write there. Only
    ///      consulted for a file with bytes above 0x7F, since nothing below that decodes
    ///      differently between the encodings this ever selects.
    ///   4. The system's own encoding detection, via `NSString.stringEncoding(for:)`.
    ///      This is what recovers a MacRoman or Windows-1252 file from an old library.
    ///   5. ISO Latin-1, which cannot fail: every byte sequence is valid, and the mapping
    ///      is bijective, so such a file still round-trips byte for byte as long as
    ///      nothing outside Latin-1 is typed into it (and `write` refuses rather than
    ///      substituting if something is).
    ///
    /// Two categories are decoded for DISPLAY but marked read-only: anything over
    /// `Preferences.maximumNoteByteSize` (not read at all — this also bounds the app's
    /// memory against a giant file dropped into the folder), and anything whose decoded
    /// text is not plain text.
    ///
    /// `static`/nonisolated so `NoteStore.bootstrap()` uses the identical rules at launch.
    static func decodeText(at url: URL, knownSize: Int? = nil) -> DecodedNoteText {
        // Size is checked BEFORE any read, so an oversized file costs one stat and is
        // never brought into memory. `knownSize` is the value the enumerator already
        // fetched, passed in to avoid a second stat on the scan path.
        let size = knownSize ?? ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if size > Preferences.maximumNoteByteSize {
            log("\(url.lastPathComponent) is \(size) bytes; opening read-only without reading it")
            return DecodedNoteText(text: "", encoding: .utf8, readOnlyReason: .tooLarge(size))
        }

        // A plain read, not `.mappedIfSafe`: a mapped file replaced or truncated under the
        // mapping faults the process, and the premise here is that other programs are
        // editing these files concurrently. The size cap makes an eager read safe.
        guard let data = try? Data(contentsOf: url) else {
            log("Could not read \(url.lastPathComponent)")
            return DecodedNoteText(text: "", encoding: .utf8, readOnlyReason: .unreadable)
        }

        // Re-checked against what was actually read: `knownSize` came from an earlier
        // enumeration, and a file being appended to (a log, a download in progress) can
        // have grown past the cap since.
        if data.count > Preferences.maximumNoteByteSize {
            log("\(url.lastPathComponent) grew to \(data.count) bytes since it was listed; opening read-only")
            return DecodedNoteText(text: "", encoding: .utf8, readOnlyReason: .tooLarge(data.count))
        }

        // An empty file is a perfectly ordinary empty note, and would otherwise fall all
        // the way through to the Latin-1 branch and be logged as a decoding failure.
        guard !data.isEmpty else { return .empty }

        // Each candidate is a guess at how the file is stored. Tried in order, and every
        // one must PROVE itself by reproducing the file's bytes exactly (see
        // `acceptedProfile`) before it is believed — the system's encoding detection was
        // measured returning a confident, non-lossy answer for binary data that does not
        // round-trip.
        var candidates: [(text: String, encoding: String.Encoding, hasBOM: Bool, wasGuessed: Bool)] = []

        // 1. A byte-order mark. Authoritative, and the only way to tell UTF-16LE from a
        //    single-byte file that happens to begin with those two bytes.
        if let mark = byteOrderMarks.first(where: { data.starts(with: $0.bytes) }),
           let decoded = String(data: data.dropFirst(mark.bytes.count), encoding: mark.encoding) {
            candidates.append((decoded, mark.encoding, true, false))
        }

        // 2. UTF-8 without a mark — what this app writes and what essentially every modern
        //    editor produces.
        //
        //    A result containing NUL is deliberately NOT offered here. UTF-16 without a
        //    byte-order mark is valid UTF-8 whenever its text is ASCII ("h\0e\0l\0l\0o\0"),
        //    so accepting this would decode every such file into NUL-riddled nonsense and
        //    strand it as unreadable. Skipping the candidate lets detection below identify
        //    it as the UTF-16 it is. A file that really does contain NUL still ends up
        //    read-only, by way of `nonTextReason`.
        if let utf8 = String(data: data, encoding: .utf8),
           !utf8.unicodeScalars.contains(where: { $0.value == 0 }) {
            candidates.append((utf8, .utf8, false, false))
        }

        // 3. What the file says about itself in `com.apple.TextEncoding`.
        //
        //    Ordered AHEAD of the system's detection because it is testimony rather than
        //    inference — the program that wrote the file recorded its encoding. For the
        //    single-byte legacy encodings this stage serves, detection is least reliable
        //    (MacRoman and Windows-1252 are byte-for-byte indistinguishable over much of
        //    their range). It still has to reproduce the file exactly below, which makes a
        //    stale or wrong attribute harmless.
        //
        //    Consulted only for data with high bytes: pure 7-bit ASCII decodes identically
        //    under every encoding here, so reading the attribute would change nothing.
        if data.contains(where: { $0 > 0x7F }),
           let declared = Self.declaredTextEncoding(at: url),
           let decoded = String(data: data, encoding: declared) {
            // Marked GUESSED despite being declared, so it still has to pass the
            // looks-like-prose test in `nonTextReason`: a single-byte encoding accepts
            // every byte, so a stale attribute on a binary file yields a perfect
            // round-trip and would otherwise land an editable note full of noise.
            candidates.append((decoded, declared, false, true))
        }

        // 4. The system's own encoding detection, which recovers a MacRoman or
        //    Windows-1252 file from an old library.
        //
        //    `NSString.stringEncoding(for:)`, not `String(contentsOf:usedEncoding:)`: the
        //    latter was measured failing outright on both MacRoman and Windows-1252. This
        //    one also works on the bytes in hand, so it neither re-reads the file nor
        //    risks reading a different version than was decoded above.
        var converted: NSString?
        var usedLossyConversion: ObjCBool = false
        let detectedRaw = unsafe NSString.stringEncoding(for: data,
                                                  encodingOptions: nil,
                                                  convertedString: &converted,
                                                  usedLossyConversion: &usedLossyConversion)
        // The lossy flag is consulted but not relied upon — it was measured reporting
        // false for binary data whose decoding does not round-trip. The byte comparison
        // below is what actually decides.
        if detectedRaw != 0, !usedLossyConversion.boolValue, let detected = converted as String? {
            candidates.append((detected, String.Encoding(rawValue: detectedRaw), false, true))
        }

        // 5. ISO Latin-1, the last resort. It cannot fail — every byte is a valid Latin-1
        //    scalar — and the mapping is bijective, so such a file still round-trips byte
        //    for byte. It is what keeps a file nothing else could decode visible rather
        //    than dropped from the library.
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            candidates.append((latin1, .isoLatin1, false, true))
        }

        for candidate in candidates {
            guard let profile = Self.acceptedProfile(for: candidate.text,
                                                     encoding: candidate.encoding,
                                                     hasBOM: candidate.hasBOM,
                                                     reproducing: data) else { continue }

            if let reason = Self.nonTextReason(decoded: candidate.text,
                                               encodingWasGuessed: candidate.wasGuessed) {
                log("\(url.lastPathComponent) does not look like plain text; opening read-only")
                return DecodedNoteText(text: candidate.text, encoding: profile, readOnlyReason: reason)
            }
            return DecodedNoteText(text: candidate.text, encoding: profile, readOnlyReason: nil)
        }

        // Unreachable in practice — Latin-1 accepts and reproduces any byte string — but
        // the path must not depend on that. Anything arriving here is shown if possible,
        // never written.
        log("No encoding reproduced \(url.lastPathComponent) exactly; opening read-only")
        return DecodedNoteText(text: candidates.first?.text ?? "",
                               encoding: .utf8,
                               readOnlyReason: .notText)
    }

    /// Confirms that a candidate decoding can be written back as the very bytes it came
    /// from, and returns the profile that does it.
    ///
    /// Turns "these encodings ought to round-trip" into "this file demonstrably does",
    /// catching an encoding the system detected confidently and wrongly. It also proves
    /// the line-ending classification: if the sniffed ending is wrong, the first attempt
    /// fails and the second accepts the file with normalization off, preserving its lines
    /// exactly. A candidate that reproduces nothing is rejected outright.
    private static func acceptedProfile(for text: String,
                                        encoding: String.Encoding,
                                        hasBOM: Bool,
                                        reproducing data: Data) -> NoteTextEncoding? {
        let sniffed = NoteTextEncoding(encoding: encoding,
                                       hasByteOrderMark: hasBOM,
                                       lineEnding: Self.dominantLineEnding(in: text))
        if Self.encode(body: text, as: sniffed) == data { return sniffed }

        // Same encoding, no line-ending normalization at all.
        let verbatim = NoteTextEncoding(encoding: encoding,
                                        hasByteOrderMark: hasBOM,
                                        lineEnding: .mixedOrUnknown)
        if Self.encode(body: text, as: verbatim) == data { return verbatim }

        return nil
    }

    /// Whether decoded text is really text, or a binary file that happens to be named
    /// `.txt` and was therefore decoded into something that merely looks like characters.
    ///
    /// A bad decoding is EDITABLE-looking: without this test a person could type into a
    /// binary file and have nvNotes write the result back as text, destroying the
    /// original. Being wrong cautiously costs a read-only banner on a strange file; being
    /// wrong the other way costs the file.
    ///
    /// Two tiers:
    ///
    ///   • Every file is checked for a NUL scalar in the DECODED text — on the text, not
    ///     the raw bytes, since UTF-16 legitimately contains 0x00 for every ASCII
    ///     character.
    ///   • A file whose encoding was GUESSED (system detection, or the Latin-1 last
    ///     resort) must additionally look like prose. A self-describing file (byte-order
    ///     mark, or valid UTF-8) is exempt.
    ///
    /// The second tier exists because detection is confidently wrong on short input: a
    /// four-byte binary file was measured decoding, via an exotic encoding, to a single
    /// unassigned scalar with an exact byte round-trip. Suspicious scalars are counted as
    /// a class — controls, unassigned, private-use, surrogates — which real prose contains
    /// essentially none of and misdecoded binary is dense with, so the threshold is not
    /// delicate.
    private static func nonTextReason(decoded: String, encodingWasGuessed: Bool) -> NoteReadOnlyReason? {
        if decoded.unicodeScalars.contains(where: { $0.value == 0 }) { return .notText }
        guard encodingWasGuessed else { return nil }

        // Bounded prefix: a file is characterized by its opening, and this must not become
        // a full second pass over a large note.
        var suspicious = 0
        var texty = 0
        var examined = 0
        for scalar in decoded.unicodeScalars {
            if examined >= Preferences.binarySniffScalarBudget { break }
            examined += 1

            // Tab, newline, and carriage return are structure, not noise — and they are
            // exactly what a plain-text note is full of.
            if scalar == "\t" || scalar == "\n" || scalar == "\r" { texty += 1; continue }

            switch scalar.properties.generalCategory {
            case .control, .unassigned, .privateUse, .surrogate:
                suspicious += 1
            case .format:
                // The zero-width joiner and the byte-order mark live here. They are
                // ordinary parts of emoji sequences and real text, and evidence of
                // neither prose nor binary, so they count toward neither total.
                break
            default:
                // Letters, marks, digits, punctuation, symbols, and spaces.
                texty += 1
            }
        }
        guard examined > 0 else { return nil }

        // Not one character of prose in the entire prefix. Decisive at any length, unlike
        // a ratio: the four-byte file that prompted this tier decodes to a single
        // unassigned scalar, and one-out-of-one is the same ratio as a page of them.
        if texty == 0 { return .notText }

        // Otherwise a file has to be densely suspicious before it is refused: a
        // nine-character note with one mis-mapped byte is 11% suspicious purely from
        // sample size, and locking it read-only is worse than leaving a small odd file
        // editable. Genuinely binary content sits far above this threshold.
        return Double(suspicious) / Double(examined) > Preferences.binaryScalarRatio ? .notText : nil
    }

    /// The file's line terminator, when it uses exactly one throughout.
    ///
    /// A file with mixed endings reports `.mixedOrUnknown`, and `write` leaves the text
    /// exactly as the editor produced it — normalizing it would rewrite lines the person
    /// never touched.
    private static func dominantLineEnding(in text: String) -> NoteTextEncoding.LineEnding {
        var crlf = 0, lf = 0, cr = 0
        var previousWasCR = false
        var scanned = 0

        for scalar in text.unicodeScalars {
            if scanned >= Preferences.lineEndingSniffScalarBudget { break }
            scanned += 1
            if previousWasCR {
                if scalar == "\n" { crlf += 1 } else { cr += 1 }
                // A CR straight after a lone CR begins the next terminator.
                previousWasCR = (scalar == "\r")
                continue
            }
            if scalar == "\r" { previousWasCR = true; continue }
            if scalar == "\n" { lf += 1 }
        }
        if previousWasCR { cr += 1 }

        let kinds = [crlf, lf, cr].filter { $0 > 0 }
        // No terminators at all — a single-line note — is `.lf`, so that the first newline
        // typed into it is an ordinary Unix one rather than something inherited.
        if kinds.isEmpty { return .lf }
        guard kinds.count == 1 else { return .mixedOrUnknown }
        if crlf > 0 { return .crlf }
        if cr > 0 { return .cr }
        return .lf
    }

    /// Re-encodes `body` exactly as the file it came from was stored.
    ///
    /// Returns nil when the text cannot be represented in that encoding (a "€" typed into
    /// a MacRoman file), reported to the person as a refusal rather than written with
    /// substitutions.
    static func encode(body: String, as profile: NoteTextEncoding) -> Data? {
        var text = body

        // A single pass rather than three `replacingOccurrences` calls, each allocating
        // another full copy of the note on every debounced write. Any of LF, CRLF, or a
        // lone CR is treated as one terminator and replaced by the file's own, which also
        // stops a CRLF note from becoming CRCRLF.
        //
        // The pass is SKIPPED for an LF file whose text holds no carriage return, which is
        // the overwhelmingly common case and where it would copy the whole note to produce
        // the identical string. It is not skipped merely because the file is LF: text
        // pasted from a Windows or classic-Mac source carries CRLF or CR, and writing that
        // through unexamined would leave an LF file with mixed terminators — the exact
        // outcome this type exists to prevent.
        if let literal = profile.lineEnding.literal,
           literal != "\n" || text.utf8.contains(UInt8(ascii: "\r")) {
            var out = String()
            // Sized in UTF-8 bytes, which is what a String's capacity counts: `count` would
            // walk every grapheme of the note just to size a buffer.
            let byteCount = text.utf8.count
            out.reserveCapacity(byteCount + byteCount / 8)
            var previousWasCR = false
            for scalar in text.unicodeScalars {
                if scalar == "\r" {
                    // Emitted when the terminator is known to be complete: a CR is a
                    // terminator on its own unless the next scalar turns it into a CRLF.
                    if previousWasCR { out += literal }
                    previousWasCR = true
                    continue
                }
                if scalar == "\n" {
                    out += literal
                    previousWasCR = false
                    continue
                }
                if previousWasCR { out += literal; previousWasCR = false }
                out.unicodeScalars.append(scalar)
            }
            if previousWasCR { out += literal }
            text = out
        }

        // `allowLossyConversion` is NOT used: it substitutes "?" for anything
        // unrepresentable — silent data loss dressed up as a successful write.
        guard var data = text.data(using: profile.encoding, allowLossyConversion: false) else {
            return nil
        }

        if profile.hasByteOrderMark,
           let mark = byteOrderMarks.first(where: { $0.encoding == profile.encoding }) {
            data = Data(mark.bytes) + data
        }
        return data
    }

    // MARK: Filenames

    /// Turns whatever the person typed into a filename that is safe, visible, and legal.
    ///
    /// A note's title IS its filename, so this is the app's entire defense between a text
    /// field and the filesystem:
    ///
    ///   • Path separators. `/`, and `:` (which the Finder presents as `/`), both become
    ///     "-". Replacing rather than removing also makes path traversal inexpressible:
    ///     "../../x" becomes "-..-x" (the leading dots go too; see below).
    ///   • Control characters, NUL included — a NUL truncates a C string at a different
    ///     point than Swift, so app and kernel would disagree about which file is meant.
    ///     Newlines and tabs fold to spaces, standing in for word breaks the person typed.
    ///   • A leading dot would make the note hidden, so it would be created and vanish
    ///     from the list immediately. `.` and `..` are not names at all.
    ///   • Length. Filenames are limited to `Preferences.maximumFilenameByteLength` UTF-8
    ///     BYTES; the cut is on a character boundary, with room reserved for the extension
    ///     and the " 99" uniquing suffix.
    static func sanitize(title: String) -> String {
        var cleaned = String()
        cleaned.reserveCapacity(title.count)

        for scalar in title.unicodeScalars {
            switch scalar {
            case "/", ":":
                cleaned.unicodeScalars.append("-")
            case "\n", "\r", "\t":
                cleaned.unicodeScalars.append(" ")
            default:
                // C0, DEL, and C1 controls, plus anything the platform declares illegal in
                // a filename. Dropped rather than substituted: unlike a slash they carry
                // no meaning the person intended to convey.
                if scalar.value < 0x20 || scalar.value == 0x7F
                    || (0x80...0x9F).contains(scalar.value)
                    || CharacterSet.illegalCharacters.contains(scalar) {
                    continue
                }
                cleaned.unicodeScalars.append(scalar)
            }
        }

        var trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        // Leading dots removed one at a time, re-trimming between, so ". . hidden" cannot
        // survive as ". hidden".
        while trimmed.hasPrefix(".") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Composed (NFC) before the byte budget is spent: the two forms differ in length
        // ("é" is two bytes composed, three decomposed), so measuring one and storing the
        // other could slip a name past the budget. It also keeps the app from ever asking
        // for a decomposed name (a volume may still store one — that is what
        // `libraryKey(for:)` and `title(ofFileAt:)` absorb).
        return Self.truncatedToFilenameBudget(trimmed.precomposedStringWithCanonicalMapping)
    }

    /// Cuts `name` down to the byte budget a filename has, on a character boundary.
    private static func truncatedToFilenameBudget(_ name: String) -> String {
        // The longest extension, its dot, and the widest uniquing suffix `candidateURL` can
        // add — the longest so a title fits in either format, and survives a conversion.
        let longestExtension = Preferences.supportedNoteFileExtensions.map(\.utf8.count).max() ?? 0
        let reserved = longestExtension + 1
            + " \(Preferences.uniqueNameAttemptLimit)".utf8.count
        let budget = Preferences.maximumFilenameByteLength - reserved
        guard budget > 0, name.utf8.count > budget else { return name }

        var truncated = String()
        var used = 0
        for character in name {
            let width = String(character).utf8.count
            if used + width > budget { break }
            truncated.append(character)
            used += width
        }
        // Trimmed again: the cut may have landed just after a space.
        return truncated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The URL for `title` at a given uniquing suffix — suffix 1 is the bare title,
    /// 2 and up append " 2", " 3", and so on.
    ///
    /// `appendingPathComponent` rather than string interpolation, so a title is treated as
    /// one component whatever it contains.
    ///
    /// `fileExtension` defaults to the format the app creates; a rename passes the note's
    /// own so the note keeps its format.
    private static func candidateURL(forTitle title: String, suffix: Int, in folder: URL,
                                     fileExtension: String = Preferences.noteFileExtension) -> URL {
        let name = suffix <= 1 ? title : "\(title) \(suffix)"
        return folder
            .appendingPathComponent(name, isDirectory: false)
            .appendingPathExtension(fileExtension)
    }

    /// A name in the same folder that nothing else can be using, for the two-step move a
    /// case-only rename needs.
    private static func stagingURL(near destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".nvNotes-rename-\(UUID().uuidString)", isDirectory: false)
            .appendingPathExtension(Preferences.noteFileExtension)
    }

    /// Whether two URLs denote the same file on disk.
    ///
    /// `fileResourceIdentifierKey` is the filesystem's own answer, correct across
    /// case-insensitive volumes, hard links, and symlinks where comparing paths is a
    /// guess. Cached resource values are cleared first, since a cached identifier could
    /// describe a file since replaced.
    private static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        var lhs = lhs, rhs = rhs
        lhs.removeAllCachedResourceValues()
        rhs.removeAllCachedResourceValues()
        guard let a = (try? lhs.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier,
              let b = (try? rhs.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
        else { return false }
        return a.isEqual(b)
    }
}
