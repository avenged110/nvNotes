// MARK: - GlobalUtilities.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Small, reusable pieces shared across the app: the window-attached alert and panel helpers,
// the folder-chooser panel, and the window configurator that pins the main window to its
// fixed size. The path bar and tooltip helper are in UtilityKit.

import AppKit
import SwiftUI

// MARK: - CurrentDay

/// The current calendar day, as observable state that changes at midnight and at no other
/// time — so the notes list's "today shows a time, any other day shows a date" stamps stay
/// right in a session left running overnight, without anything polling the clock.
///
/// Four signals, all running the same idempotent `refresh()`, which publishes only an
/// actual change: `NSCalendarDayChanged` (the system's own notice, also posted when the
/// clock or time zone moves the day), the clock and time-zone notices themselves, a wake
/// from sleep (a Mac asleep at midnight wakes with the notice possibly not yet posted), and
/// one task of this app's own armed for just past the next midnight, in case a notice is
/// missed. The same arrangement as Film Tracker's `CurrentDay`.
@MainActor
@Observable
final class CurrentDay {
    static let shared = CurrentDay()

    /// The start of today. Changes only when the calendar day does.
    private(set) var today: Date

    @ObservationIgnored private var midnightTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// Follows the person's calendar and time zone as they change.
    private static var calendar: Calendar { .autoupdatingCurrent }

    private init() {
        today = Self.startOfToday()
        let center = NotificationCenter.default
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange,
                     .NSSystemTimeZoneDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { CurrentDay.shared.refresh() }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { CurrentDay.shared.refresh() }
        })
        scheduleMidnightRefresh()
    }

    private static func startOfToday() -> Date {
        calendar.startOfDay(for: Date())
    }

    /// Re-reads the day and publishes it if it changed. Safe to call at any time.
    func refresh() {
        let day = Self.startOfToday()
        if day != today { today = day }
        scheduleMidnightRefresh()
    }

    /// Arms one task for the next midnight (a second past it, so the day has turned when it
    /// runs), replacing any earlier one.
    private func scheduleMidnightRefresh() {
        midnightTask?.cancel()
        guard let tomorrow = Self.calendar.date(byAdding: .day, value: 1, to: Self.startOfToday())
        else { return }
        let interval = max(1, tomorrow.timeIntervalSinceNow + 1)
        midnightTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            CurrentDay.shared.refresh()
        }
    }
}

// MARK: - Window-Attached Presentation

extension NSApplication {
    /// The window a sheet should hang from: the key window, else the main one. Nil during
    /// the launch window in which no window exists yet.
    @MainActor
    var windowForSheets: NSWindow? { keyWindow ?? mainWindow }
}

extension NSAlert {
    /// Shows the alert as a sheet on the front window, or app-modally when there is none.
    ///
    /// Window-modal wherever there is a window to attach to: every caller describes ONE
    /// note or one action, and none may block a quit — which `runModal` would. The
    /// app-modal fallback is for the launch window in which no window exists yet; an alert
    /// with nowhere to hang is still better shown than dropped.
    @MainActor
    func presentAttached() {
        if let window = NSApp.windowForSheets {
            beginSheetModal(for: window)
        } else {
            runModal()
        }
    }
}

extension NSOpenPanel {
    /// Runs the panel as a sheet on the front window, or app-modally when there is none.
    ///
    /// - Returns: The chosen URL, or nil if the person canceled.
    @MainActor
    func presentAttached() async -> URL? {
        await withCheckedContinuation { continuation in
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? self.urls.first : nil)
            }
            if let window = NSApp.windowForSheets {
                beginSheetModal(for: window, completionHandler: finish)
            } else {
                begin(completionHandler: finish)
            }
        }
    }
}

// MARK: - NotesFolderPanel

/// Presents the "choose your notes folder" open panel.
///
/// One function, not a general-purpose helper: the app opens exactly one panel, from the
/// Settings General tab, and the panel's every setting lives here.
@MainActor
enum NotesFolderPanel {

    /// - Parameter current: Folder to open the panel in, if there is one.
    /// - Returns: The chosen folder, or nil if the person canceled.
    static func present(startingAt current: URL?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Select Notes Folder"
        panel.message = "Select the folder that nvNotes should use for reading and storing notes."
        panel.prompt = "Select"
        panel.directoryURL = current ?? FileManager.default.homeDirectoryForCurrentUser

        // Not resizable, matching the app's own fixed-size window.
        panel.styleMask.remove(.resizable)
        panel.setContentSize(NSSize(width: 600, height: 400))
        panel.isMovable = false

        return await panel.presentAttached()
    }
}

// MARK: - MainWindowConfigurator

/// Applies the fixed-size window policy to the window hosting the main scene, and installs
/// the unified titlebar toolbar that carries the search field, once, as soon as that
/// window exists.
///
/// SwiftUI's `.windowResizability(.contentSize)` fixes the size but leaves the zoom button
/// live, so this reaches the NSWindow directly and clears the `.resizable` mask — with the
/// mask cleared, AppKit disables the zoom button itself.
///
/// Attached via `.background(...)`, not `.overlay(...)`, so the zero-size probe never
/// intercepts a click.
struct MainWindowConfigurator: NSViewRepresentable {

    let store: NoteStore

    /// Retains the toolbar controller while the window is on screen. `NSToolbar.delegate`
    /// is unowned, so without an owner here the toolbar would lose its delegate the moment
    /// `makeNSView` returned.
    @MainActor
    final class Coordinator {
        var toolbar: MainWindowToolbar?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowProbeView {
        let probe = WindowProbeView(frame: .zero)
        let coordinator = context.coordinator
        // Configuration runs from `viewDidMoveToWindow`, not a deferred main-queue block.
        // The window is unavailable during `makeNSView`, and a run-loop hop is one frame
        // too late — AppKit draws the window once with its stock titlebar, then the
        // toolbar arrives and the content jumps down. `viewDidMoveToWindow` runs
        // synchronously before the first display, so the first frame already has the
        // unified band.
        probe.onAttach = { window in
            configure(window, coordinator: coordinator)
        }
        return probe
    }

    func updateNSView(_ nsView: WindowProbeView, context: Context) {
        // Re-applied on update: AppKit's frame-restoration pass can resize the window
        // after the initial configuration. Every operation here is idempotent.
        unsafe configure(nsView.window, coordinator: context.coordinator)
    }

    @MainActor
    private func configure(_ window: NSWindow?, coordinator: Coordinator) {
        guard let window else { return }

        let size = NSSize(width: Preferences.windowWidth, height: Preferences.windowHeight)

        // ORDER MATTERS: the toolbar goes on FIRST, before any sizing. A unified toolbar
        // makes the titlebar band taller, changing the frame AppKit derives from a content
        // size, so sizing first means the window settles through two frames instead of
        // one. Built once and retained by the coordinator; `install` is a no-op on a
        // window that already has this toolbar.
        if coordinator.toolbar == nil {
            coordinator.toolbar = MainWindowToolbar(store: store)
        }
        coordinator.toolbar?.install(in: window)

        // Clearing .resizable disables the zoom button and drag-to-resize; done before
        // sizing so the frame change is not read as a user resize.
        window.styleMask.remove(.resizable)

        // Sizing is done in FRAME terms, from `contentLayoutRect`. `setContentSize(size)`
        // is wrong: SwiftUI's scene window has `.fullSizeContentView`, so the content rect
        // equals the FRAME rect and `setContentSize` produces a window of that height
        // whose area below the band is short — which SwiftUI then corrects on first
        // display, and that correction is the launch jump. `contentLayoutRect` is the
        // area below the band under either style mask, so the chrome height is measured
        // from it and added back.
        //
        // No `window.layoutIfNeeded()` first: the toolbar install updates the titlebar band
        // (and so `contentLayoutRect`) synchronously — measured identical with and without
        // the call. It would also be a nested layout: this runs from `viewDidMoveToWindow`
        // INSIDE the hosting view's layout pass. The style-mask and frame changes above and
        // below force one of their own regardless, which is why AppKit logs "not legal to
        // call -layoutSubtreeIfNeeded on a view which is already being laid out" once at
        // launch. Accepted: the alternative is a run-loop hop, and by then the window is
        // already visible (verified), which brings back the launch jump described above.
        // Re-measured: the warning's stack is SwiftUI's `sizeAndPlaceWindow` layout pass →
        // `viewDidMoveToWindow` → the style-mask change here; without that change the frame
        // change below trips the same warning (and the zoom button stays live). Deferred
        // one hop, the window is already on screen and then grows 24pt (648 → 672) in view.
        let chrome = NSSize(width: window.frame.width - window.contentLayoutRect.width,
                            height: window.frame.height - window.contentLayoutRect.height)
        let targetFrame = NSRect(
            origin: window.frame.origin,
            size: NSSize(width: size.width + chrome.width,
                         height: size.height + chrome.height))

        if window.frame.size != targetFrame.size {
            window.setFrame(targetFrame, display: false)
        }

        // min/max are set too, so a programmatic resize (including AppKit's frame
        // restoration) is clamped. `contentRect(forFrameRect:)` derives them correctly
        // under either style mask.
        let contentSize = window.contentRect(forFrameRect: targetFrame).size
        window.contentMinSize = contentSize
        window.contentMaxSize = contentSize

        // Frame autosaving disabled: the window cannot resize, and a restored position
        // would fight the centering.
        window.setFrameAutosaveName("")

        // Tabbing off, so "Show Tab Bar" and "Merge All Windows" stay out of the menus.
        window.tabbingMode = .disallowed

        // Closing the main window quits, even with Settings open. Without this, Settings
        // is an AppKit window outside SwiftUI's scene graph, so `applicationShouldTerminate
        // AfterLastWindowClosed` does not fire while it is up — and the app is left running
        // on Settings alone, with no way to bring the main window back. Repeat calls for
        // the same window are ignored, so re-applying on every update is safe.
        MainWindowLifetime.terminateWhenClosed(window)
    }
}

// MARK: - WindowProbeView

/// Zero-size view whose only job is to report the moment it is attached to a window.
///
/// Lets window configuration happen before the first frame — see
/// `MainWindowConfigurator.makeNSView`. Zero-size, inside a `.background(...)`, so it
/// never takes a click.
final class WindowProbeView: NSView {

    /// Called synchronously each time the view is attached to a window; not on detachment.
    var onAttach: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window = unsafe window else { return }
        onAttach?(window)
    }
}
