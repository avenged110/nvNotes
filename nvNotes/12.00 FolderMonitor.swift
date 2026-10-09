// MARK: - FolderMonitor.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Watches the notes folder's immediate contents using a kqueue-backed DispatchSource
// (DispatchSourceFileSystemObject): kernel-driven, negligible idle power, and it keeps
// firing while the app is in the background — so an edit made in another editor is
// reflected *before* focus returns to nvNotes.
//
// kqueue rather than FSEvents because the notes folder is flat and non-recursive; a
// single vnode source on it does the whole job without FSEvents' latency and path-based
// coalescing.
//
// Two kinds of event
// ──────────────────
// `.contentsChanged` when the folder's entries change (a rescan); `.folderVanished` when
// the watched folder ITSELF is deleted, moved, or its volume disappears (a state change
// the person is told about — see NoteStore.handleFolderEvent). Reporting both as
// "something changed" would make a deleted notes folder look like an emptied one.
//
// What this does and does not catch
// ─────────────────────────────────
// A vnode watch on a directory fires when its entries change — a note created, deleted,
// or renamed. It does NOT fire when an existing note's contents are rewritten in place.
// In practice not a gap: every editor that matters saves atomically (temp file, then
// rename over the original), and the store also rescans on app activation (see
// NoteStore.refreshAfterActivation) to cover a true in-place writer.
//
// Concurrency: all mutable state is changed ONLY on `queue`, a private serial queue, and
// lives inside a `Mutex` so that `deinit` (which can run on any thread) may read it too and
// the compiler can check the `Sendable` conformance. The lock is never contended in normal
// use. The file descriptor's lifetime is owned entirely by the DispatchSource (closed once
// in the cancel handler), so it is not mirrored into a property. The callback is delivered
// on `queue`, outside the lock; the caller hops to its own actor inside the closure.

import Foundation
import Synchronization
import System

// MARK: - FolderMonitorEvent

/// What the watch observed. See the header for why the vanish case is reported separately
/// rather than folded into an ordinary change.
enum FolderMonitorEvent: Sendable {
    /// An entry inside the watched folder was created, deleted, or renamed.
    case contentsChanged
    /// The watched folder itself was deleted, moved, or became unreachable. No further
    /// events will arrive: the descriptor is dead and the watch has torn itself down.
    case folderVanished
}

final class FolderMonitor: Sendable {

    // Serial queue that changes all mutable state below and runs the DispatchSource handlers.
    private let queue = DispatchQueue(label: "app.nvNotes.foldermonitor", qos: .utility)

    private struct State {
        var source: (any DispatchSourceFileSystemObject)?
        var debounce: DispatchWorkItem?
    }
    // Changed only on `queue`; also read by deinit to cancel a still-live watcher if this
    // object is deallocated without `stop()` being called.
    private let state = Mutex(State())

    deinit { state.withLock { $0.source?.cancel() } }

    // A single action — a save from another editor, a Finder move of several files — can
    // deliver a burst of `.write` events milliseconds apart; coalescing them into one
    // rescan minimizes work and power. From `Preferences` because `NoteStore` must agree
    // with this exact value when deciding how many events its own writes produce.
    private let debounceInterval: TimeInterval = Preferences.folderEventCoalescingWindow

    init() {}

    // MARK: - Control

    /// Begins watching `url`, replacing any folder already being watched. `onEvent` is
    /// invoked on a background queue — after the debounce window settles for a
    /// `.contentsChanged`, and immediately for a `.folderVanished`. The caller is
    /// responsible for hopping to its own actor inside it.
    func start(url: URL, onEvent: @escaping @Sendable (FolderMonitorEvent) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownOnQueue()

            // `.eventOnly` (O_EVTONLY) opens the directory purely for event monitoring: no
            // read access, no block on the volume unmounting.
            guard let descriptor = try? FileDescriptor.open(
                FilePath(url.path(percentEncoded: false)), .readOnly, options: .eventOnly) else {
                // The folder is already gone at the moment the watch was requested — a
                // bookmark that resolved to a path deleted since the last launch. Report
                // it rather than silently watching nothing.
                onEvent(.folderVanished)
                return
            }

            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor.rawValue,
                eventMask: [.write, .delete, .rename, .revoke],
                queue: self.queue)

            // The handler reads the live source via `state` (rather than capturing `src`
            // strongly) to avoid a source→handler→source retain cycle.
            src.setEventHandler { [weak self] in
                guard let self, let flags = self.state.withLock({ $0.source?.data }) else { return }

                if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                    // The watched folder itself was deleted, moved, or its volume vanished.
                    // Reported immediately and undebounced, then torn down — the descriptor
                    // is no longer valid for further events.
                    self.state.withLock { state in
                        state.debounce?.cancel()
                        state.debounce = nil
                    }
                    onEvent(.folderVanished)
                    self.teardownOnQueue()
                    return
                }

                // `.write`: an entry was added, removed, or renamed inside the folder.
                // Debounce, then fire a single rescan.
                // Scheduling only enqueues, so doing it under the lock runs nothing there.
                self.state.withLock { state in
                    state.debounce?.cancel()
                    let work = DispatchWorkItem { onEvent(.contentsChanged) }
                    state.debounce = work
                    self.queue.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
                }
            }

            // The descriptor is closed exactly once, here, when the source is canceled —
            // the canonical DispatchSource lifetime pattern (no close at the call site).
            src.setCancelHandler { try? descriptor.close() }

            self.state.withLock { $0.source = src }
            src.resume()
        }
    }

    /// Stops watching the current folder and releases its descriptor. Safe to call when
    /// nothing is being watched.
    func stop() {
        queue.async { [weak self] in self?.teardownOnQueue() }
    }

    // MARK: - Teardown

    // Must run on `queue`. Canceling the source triggers its cancel handler, which closes
    // the descriptor; we simply drop our references.
    private func teardownOnQueue() {
        state.withLock { state in
            state.debounce?.cancel()
            state.debounce = nil
            state.source?.cancel()
            state.source = nil
        }
    }
}
