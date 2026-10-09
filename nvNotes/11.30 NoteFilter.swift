// MARK: - NoteFilter.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The incremental, byte-level note search: the performance core of the app. Staying
// responsive at twenty thousand notes under per-keystroke filtering is a product of the
// specific techniques below.
//
// The four things that make it fast
// ─────────────────────────────────
// 1. PREFIX NARROWING. When the new query begins with the previous one — what typing
//    forward always produces — the set on screen is a superset of the new result, so the
//    search runs over the CURRENT RESULT SET rather than over all notes. State:
//    `currentQuery`, `lastTokenOffset`.
//
// 2. TOKEN RESUMPTION. Within the narrowed pass, only the newly typed portion of the
//    query is searched for; tokens already matched last keystroke are not re-sought.
//
// 3. PER-NOTE MATCH CURSORS. Each Note carries `titleSearchCursor` / `bodySearchCursor`,
//    holding where the token currently being typed last matched. Extending it re-searches
//    from there rather than from the start of the note.
//
// 4. BYTE-LEVEL MATCHING VIA memmem. Notes cache lowercased UTF-8 bytes (see
//    Note.searchBytes), and matching uses Darwin's `memmem` over raw buffers. Swift's
//    grapheme-aware `String.range(of:)` is far too slow to run across every note on every
//    keystroke. `memmem` is length-delimited, so the caches need no NUL terminator and a
//    note containing a NUL byte cannot truncate its own searchable text.
//
// Query syntax
// ────────────
// The query is split into tokens on spaces, colons, and whitespace; a note matches when
// EVERY token is found somewhere in its title or its body. Tokens are matched
// independently and unordered, so `foo bar` matches a note whose title holds "foo" and
// body holds "bar". A double-quote anywhere in the query switches the delimiter to the
// quote itself, expressing phrase search: `"foo bar"` seeks the literal phrase.

import Foundation

// MARK: - NoteFilter

/// Owns the incremental-search state across successive queries and produces the filtered
/// note list. Main-actor isolated because it mutates `Note` search cursors in place and
/// is driven directly from the search field's keystrokes; there is no benefit to moving
/// it off the main actor, and doing so would add a hop to the one path where latency is
/// most visible.
@MainActor
final class NoteFilter {

    /// Lowercased UTF-8 bytes of the query the current result set reflects. Compared
    /// against each new query to decide whether narrowing is legal.
    private var currentQuery: ContiguousArray<UInt8> = []

    /// Byte offset into `currentQuery` at which the LAST token began.
    ///
    /// What makes token resumption work. When narrowing, tokenization restarts from this
    /// offset rather than zero, so tokens already applied to the surviving notes are not
    /// applied again. The token beginning here is the one still being typed, and it alone
    /// is re-sought — from each note's existing cursor.
    private var lastTokenOffset: Int = 0

    /// The delimiter set `currentQuery` was tokenized with.
    ///
    /// The set is not a constant: a double quote switches tokenization to quote-delimited
    /// (see `separators(for:)`), so typing a quote onto an existing query RETOKENIZES
    /// everything before it — `foo bar` was two tokens, `foo bar"` is one. Narrowing from
    /// a result built under the other rule is too broad, so narrowing requires the
    /// delimiter sets to match.
    private var currentSeparators: Set<UInt8> = []

    // MARK: - Public API

    /// Filters `allNotes` by `query`, returning the notes that match.
    ///
    /// - Parameters:
    ///   - query: The raw search text, exactly as typed.
    ///   - allNotes: Every note in the library, in display order.
    ///   - previousResults: The result of the immediately preceding call. Used as the
    ///     starting set when narrowing applies; ignored otherwise.
    ///   - forceUncached: Bypasses narrowing and rescans every note. Required whenever
    ///     the note set itself has changed underneath the filter — a note added, removed,
    ///     renamed, or externally edited — because `previousResults` and the per-note
    ///     cursors both describe a library state that no longer holds.
    func filter(query: String,
                allNotes: [Note],
                previousResults: [Note],
                forceUncached: Bool) -> [Note] {

        let queryBytes = Note.searchBytes(from: query)

        // ── PHASE 1: decide where to search from ──────────────────────────────────
        //
        // Narrowing is legal only when the new query strictly extends the current one.
        // Anything else — a shorter query (backspace), a different query (an edit in the
        // middle), or an explicit invalidation — has to start from the full library,
        // because notes excluded by the old query may match the new one.
        // Computed before the narrowing test, which consults it: the delimiter set is
        // part of what makes the previous result comparable to this one.
        let separators = Self.separators(for: queryBytes)
        let canNarrow = !forceUncached
            && separators == currentSeparators
            && queryExtendsCurrent(queryBytes)

        var candidates: [Note]
        if canNarrow {
            candidates = previousResults
        } else {
            candidates = allNotes
            // Cursors describe progress through a query that is being abandoned. Every
            // note starts fresh.
            for note in allNotes { note.resetSearchCursors() }
            lastTokenOffset = 0
        }

        // ── PHASE 2: apply the tokens ─────────────────────────────────────────────
        //
        // On a narrowing pass this begins at `lastTokenOffset`, so only the token
        // currently being typed is applied. On a full pass it begins at zero and every
        // token is applied in turn.
        //
        // An empty query matches everything, and — importantly — must leave every note's
        // cursors reset, so that the next non-empty query searches from the start of each
        // field rather than from wherever a previous query had advanced to.
        //
        // Skipped on the `!canNarrow` path, which reset every note a few lines above:
        // `candidates` IS `allNotes` there, so the loop was resetting the same objects a
        // second time — 2n passes over the whole library on every uncached refilter, which
        // is every folder change, rescan and note creation. (An empty query can never
        // narrow: `queryExtendsCurrent` requires a non-empty `currentQuery` and at least
        // as many bytes, so today this branch is unreachable. It is kept correct rather
        // than removed, because the reset is what the empty query PROMISES.)
        if queryBytes.isEmpty {
            if canNarrow { for note in candidates { note.resetSearchCursors() } }
            currentQuery = queryBytes
            currentSeparators = separators
            lastTokenOffset = 0
            return candidates
        }

        let tokens = Self.tokenize(queryBytes, from: lastTokenOffset, separators: separators)

        var newLastTokenOffset = lastTokenOffset
        for token in tokens {
            // Distinguishes "the same token I was matching last keystroke, now one
            // character longer" from "a token I have not applied yet". The first resumes
            // from each note's existing cursor; the second resets the cursors and
            // searches each field in full.
            //
            let isResumedToken = canNarrow && token.start == lastTokenOffset

            candidates = candidates.filter { note in
                Self.note(note, contains: queryBytes, tokenRange: token, resuming: isResumedToken)
            }
            newLastTokenOffset = token.start
        }

        lastTokenOffset = newLastTokenOffset
        currentQuery = queryBytes
        currentSeparators = separators
        return candidates
    }

    /// Discards all incremental state, forcing the next `filter(...)` call to rescan from
    /// the full library. Call whenever the note set changes out from under the filter.
    func invalidate() {
        currentQuery = []
        currentSeparators = []
        lastTokenOffset = 0
    }

    // MARK: - Autocomplete Support

    /// Index within `results` of the note whose title the query is a prefix of — the note
    /// the search field should autocomplete to and the list should select.
    ///
    /// The shortest matching title wins: when both "Meeting" and "Meeting Notes" match the
    /// query "meet", the shorter is the one the person is most likely reaching for.
    ///
    /// Returns nil when nothing matches, in which case the caller should leave the
    /// selection alone rather than selecting the first result.
    static func autocompleteIndex(in results: [Note], query: String) -> Int? {
        let queryBytes = Note.searchBytes(from: query)
        guard !queryBytes.isEmpty else { return nil }

        var bestIndex: Int?
        var bestTitleLength = Int.max

        for (index, note) in results.enumerated() {
            guard titleHasPrefix(note.titleBytes, queryBytes) else { continue }
            if note.titleBytes.count < bestTitleLength {
                bestTitleLength = note.titleBytes.count
                bestIndex = index
                // A title exactly as long as the query is an exact match; nothing shorter
                // can also be a match, so the search is finished.
                if bestTitleLength == queryBytes.count { break }
            }
        }
        return bestIndex
    }

    /// Whether `titleBytes` begins with `queryBytes`.
    private static func titleHasPrefix(_ titleBytes: ContiguousArray<UInt8>,
                                       _ queryBytes: ContiguousArray<UInt8>) -> Bool {
        guard queryBytes.count <= titleBytes.count else { return false }
        for i in 0..<queryBytes.count where titleBytes[i] != queryBytes[i] { return false }
        return true
    }

    // MARK: - Single-Note Re-Evaluation

    /// Whether `note` matches `query` on its own, evaluated from scratch.
    ///
    /// For one caller: `NoteStore.updateBody`, deciding whether an edit to a single note
    /// changed whether it belongs in the current result set. The full uncached refilter
    /// (11.6ms at twenty thousand notes) runs only on the rare keystroke that flips the
    /// answer.
    ///
    /// Touches NEITHER the note's search cursors NOR this filter's incremental state:
    /// perturbing either would make the next keystroke in the SEARCH FIELD resume from a
    /// position this evaluation left behind. Hence a separate, cursor-free routine.
    ///
    /// Match semantics are otherwise identical to a full pass.
    static func matches(_ note: Note, query: String) -> Bool {
        let queryBytes = Note.searchBytes(from: query)
        guard !queryBytes.isEmpty else { return true }

        let separators = Self.separators(for: queryBytes)
        let tokens = Self.tokenize(queryBytes, from: 0, separators: separators)
        guard !tokens.isEmpty else { return true }

        let titleBytes = note.titleBytes

        // `note.bodyBytes` is NOT read up front. It rebuilds the lowercased UTF-8 body
        // cache whenever the body changed, and the caller `NoteStore.updateBody`
        // invalidates that cache on every keystroke — so materializing it unconditionally
        // re-encoded the whole note (490µs for 1MB) per character, even when the token is
        // right there in the title. Held as an optional so it is built at most once across
        // all tokens.
        var bodyBytes: ContiguousArray<UInt8>?

        for token in tokens where token.end > token.start {
            // Each token is sought independently across the whole of both fields,
            // from offset zero — the same thing a fresh token does on a full pass.
            if firstOccurrence(of: queryBytes, token, in: titleBytes, from: 0) != nil {
                continue
            }
            let body = bodyBytes ?? {
                let built = note.bodyBytes
                bodyBytes = built
                return built
            }()
            guard firstOccurrence(of: queryBytes, token, in: body, from: 0) != nil
            else { return false }
        }
        return true
    }

    // MARK: - Narrowing Test

    /// Whether `newQuery` strictly extends `currentQuery`, byte for byte.
    ///
    /// Equality counts as extension: a re-filter with an unchanged query — which the
    /// store issues after events that do not alter the note set — should not throw away
    /// the narrowed set and rescan the library.
    private func queryExtendsCurrent(_ newQuery: ContiguousArray<UInt8>) -> Bool {
        guard !currentQuery.isEmpty else {
            // An empty current query could mean "just ran with an empty query" or "was
            // invalidated". The two are told apart by `forceUncached` at the call site,
            // not here, so this conservatively returns false.
            return false
        }
        guard newQuery.count >= currentQuery.count else { return false }
        for i in 0..<currentQuery.count where newQuery[i] != currentQuery[i] { return false }
        return true
    }

    // MARK: - Tokenization

    /// A token's byte range within the query.
    private struct TokenRange {
        let start: Int
        let end: Int
    }

    /// Delimiters to split the query on.
    ///
    /// A double quote anywhere in the query switches to quote-delimited splitting, which
    /// is how a phrase search is expressed — `"foo bar"` becomes the single token
    /// `foo bar` rather than two.
    private static func separators(for query: ContiguousArray<UInt8>) -> Set<UInt8> {
        let quote = UInt8(ascii: "\"")
        if query.contains(quote) { return [quote] }
        return [UInt8(ascii: " "), UInt8(ascii: ":"), UInt8(ascii: "\t"),
                UInt8(ascii: "\r"), UInt8(ascii: "\n")]
    }

    /// Splits `query` into non-empty token ranges, beginning at `start`. Empty tokens
    /// (from consecutive delimiters) are skipped.
    private static func tokenize(_ query: ContiguousArray<UInt8>,
                                 from start: Int,
                                 separators: Set<UInt8>) -> [TokenRange] {
        var tokens: [TokenRange] = []
        var index = max(0, min(start, query.count))

        while index < query.count {
            while index < query.count, separators.contains(query[index]) { index += 1 }
            guard index < query.count else { break }
            let tokenStart = index
            while index < query.count, !separators.contains(query[index]) { index += 1 }
            tokens.append(TokenRange(start: tokenStart, end: index))
        }
        return tokens
    }

    // MARK: - Matching

    /// Whether `note` contains the token at `tokenRange` within `query`, advancing the
    /// note's cursors to the match positions.
    ///
    /// The cursor semantics are the substance:
    ///
    ///   • The note matches the token when EITHER field still holds a live cursor after
    ///     the search. A nil cursor means that field does not contain the token.
    ///   • A fresh token resets both cursors to the start of their fields first, so each
    ///     token is sought independently across the whole title and whole body. Matching
    ///     is AND-across-tokens but unordered within a note.
    ///   • A RESUMED token is not reset. It is sought from the cursor the previous
    ///     keystroke left behind, so extending a token by one character re-searches from
    ///     where it already matched. This is the memoization that makes the tenth
    ///     keystroke cost no more than the first.
    ///
    /// - Parameter resuming: True only when this is the previous keystroke's final token,
    ///   extended by the characters just typed.
    private static func note(_ note: Note,
                             contains query: ContiguousArray<UInt8>,
                             tokenRange: TokenRange,
                             resuming: Bool) -> Bool {
        // A fresh token searches both fields in full, reviving even a nil cursor an
        // earlier token left, because each token is matched independently against the
        // whole note.
        if !resuming { note.resetSearchCursors() }

        guard tokenRange.end > tokenRange.start else { return true }

        if let cursor = note.titleSearchCursor {
            note.titleSearchCursor = firstOccurrence(
                of: query, tokenRange, in: note.titleBytes, from: cursor)
        }
        if let cursor = note.bodySearchCursor {
            note.bodySearchCursor = firstOccurrence(
                of: query, tokenRange, in: note.bodyBytes, from: cursor)
        }
        return note.titleSearchCursor != nil || note.bodySearchCursor != nil
    }

    /// Byte offset of the first occurrence of the token at `token` within `query`, found
    /// in `haystack` at or after `start`, or nil if absent.
    ///
    /// Uses Darwin's `memmem`: the optimized platform substring search, length-delimited,
    /// so the byte caches need no NUL terminator and a note whose text contains a NUL byte
    /// still searches in full.
    ///
    /// The only place in the filter that touches a raw pointer. Both byte ranges handed to
    /// `memmem` are proven to lie inside their buffers first, and each pointer stays inside
    /// the closure that keeps its buffer alive.
    private static func firstOccurrence(of query: ContiguousArray<UInt8>,
                                        _ token: TokenRange,
                                        in haystack: ContiguousArray<UInt8>,
                                        from start: Int) -> Int? {
        let needleLength = token.end - token.start
        guard token.start >= 0, needleLength > 0, token.end <= query.count else { return nil }
        guard start >= 0, start <= haystack.count else { return nil }
        let remaining = haystack.count - start
        guard remaining >= needleLength else { return nil }

        return unsafe query.withUnsafeBufferPointer { queryBuffer -> Int? in
            guard let queryBase = queryBuffer.baseAddress else { return nil }
            return unsafe haystack.withUnsafeBufferPointer { haystackBuffer -> Int? in
                guard let haystackBase = haystackBuffer.baseAddress else { return nil }
                guard let hit = unsafe memmem(haystackBase + start, remaining,
                                              queryBase + token.start, needleLength) else {
                    return nil
                }
                // memmem returns a mutable raw pointer; the offset is computed in the raw
                // address space to sidestep the mutability mismatch against `haystackBase`.
                return unsafe UnsafeRawPointer(hit) - UnsafeRawPointer(haystackBase)
            }
        }
    }
}
