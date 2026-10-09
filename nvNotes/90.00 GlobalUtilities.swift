// MARK: - GlobalUtilities.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Small, reusable pieces shared across the app: the tooltip helper, the folder-chooser
// panel, the path bar that displays the chosen folder, and the window configurator that
// pins the main window to its fixed size.

import AppKit
import SwiftUI

// MARK: - Tool Tips

/// A tooltip that actually appears.
///
/// SwiftUI's `.help(_:)` registers a tooltip RECT against the geometry the view had when
/// it was installed, and never re-registers it. Inside a scroll view — where every
/// tooltip in this app lives — the content is re-laid out often enough that the rect and
/// the thing it describes part company, and the tooltip stops appearing on hover.
///
/// This installs a real AppKit tooltip on an `NSView` and re-arms it on every geometry or
/// window change. Attached as a BACKGROUND with `hitTest` returning nil, so it never takes
/// a click from the content it sits behind.
private struct ToolTipView: NSViewRepresentable {
    let text: String?

    func makeNSView(context: Context) -> TipView { TipView() }

    func updateNSView(_ view: TipView, context: Context) {
        view.apply(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TipView,
                      context: Context) -> CGSize? {
        // Takes whatever the thing it is describing takes; it proposes nothing of its own.
        nil
    }

    final class TipView: NSView, NSViewToolTipOwner {
        private var text: String?

        func apply(_ newText: String?) {
            guard newText != text else { return }
            text = newText
            rearm()
        }

        /// Re-registers the tooltip rect over the view's current bounds.
        ///
        /// `removeAllToolTips` first: registering a second rect does not replace the first,
        /// so a resized view would accumulate stale rects.
        private func rearm() {
            removeAllToolTips()
            guard let text, !text.isEmpty, !bounds.isEmpty else { return }
            _ = unsafe addToolTip(bounds, owner: self, userData: nil)
        }

        // Every geometry change re-arms — the whole difference between this and `.help`.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            rearm()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rearm()
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            rearm()
        }

        /// Transparent to the mouse: the content this sits behind owns every click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                  userData: UnsafeMutableRawPointer?) -> String {
            text ?? ""
        }
    }
}

extension View {
    /// Attaches an AppKit tooltip. A nil or empty string attaches none.
    ///
    /// Use in place of `.help(_:)` wherever the view can be re-laid out after it appears —
    /// see `ToolTipView` for why that distinction matters.
    func toolTip(_ text: String?) -> some View {
        // `.help` is kept alongside it to carry the string into the accessibility tree,
        // which a bare tooltip rect does not. Two registrations cannot produce two
        // tooltips — AppKit asks only the innermost rect under the pointer.
        background(ToolTipView(text: text).accessibilityHidden(true))
            .help(text ?? "")
    }
}

// MARK: - PathBarView

/// Displays a filesystem path as a breadcrumb, middle-truncated when it does not fit.
/// Used in the Settings General tab to show the chosen notes folder.
///
/// The bar has an EMPTY state (a nil URL), drawn rather than omitted so the section does
/// not change shape the first time a folder is chosen.
///
/// The LAST component is the folder itself, drawn primary and the part that survives
/// truncation; the ancestors are context, drawn secondary and squeezed first.
/// Double-clicking the folder name reveals it in the Finder.
struct PathBarView: View {

    private static let placeholder = "No folder selected"

    /// The chosen folder's path components, leading "/" dropped. Empty when no folder is
    /// chosen, which draws the empty state.
    private let pathComponents: [String]

    /// The folder itself, kept so the double-click can reveal it. Nil in the empty state.
    private let url: URL?

    /// Whether the folder the URL names is currently unreachable. Draws the folder name
    /// in red, matching the missing-folder messaging elsewhere in Settings.
    private let isUnavailable: Bool

    /// Takes a URL directly, since every call site in nvNotes has one. A nil `url` draws
    /// the empty state.
    init(url: URL?, isUnavailable: Bool = false) {
        self.url = url
        self.isUnavailable = isUnavailable
        self.pathComponents = url?.pathComponents.filter { $0 != "/" } ?? []
    }

    private var isEmpty: Bool { pathComponents.isEmpty }

    /// Everything above the chosen folder, carrying its own trailing separator so the two
    /// `Text`s butt together.
    private var ancestorText: String? {
        guard pathComponents.count > 1 else { return nil }
        return pathComponents.dropLast().joined(separator: " › ") + " › "
    }

    private var folderName: String { pathComponents.last ?? "" }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 14, height: 14)
                // Dimmed when empty, so the bar does not draw the eye to a value it lacks.
                .foregroundStyle(isEmpty ? AnyShapeStyle(.tertiary)
                                         : AnyShapeStyle(Color.accentColor))

            if isEmpty {
                Text(Self.placeholder)
                    .lineLimit(1)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            } else {
                // spacing 0: `ancestorText` supplies its own trailing separator.
                HStack(spacing: 0) {
                    if let ancestorText {
                        Text(ancestorText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            // Lower priority than the folder name, so the ancestors are
                            // squeezed first.
                            .layoutPriority(0)
                    }
                    Text(folderName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.system(size: 12))
                        .foregroundStyle(isUnavailable ? AnyShapeStyle(.red)
                                                       : AnyShapeStyle(.primary))
                        .layoutPriority(1)
                        // Double-click, not single: a one-click target would put a
                        // Finder-opening hotspot under a pointer just passing over it.
                        .onTapGesture(count: 2) { revealInFinder() }
                }
            }

            Spacer()
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
        // The full path and the double-click hint on hover, since the breadcrumb is
        // truncated. `.toolTip` rather than `.help` — see `ToolTipView`.
        .toolTip(isEmpty ? nil : pathComponents.joined(separator: "/")
                 + "\nDouble-click the folder name to reveal it in the Finder.")
    }

    /// Selects the folder in the Finder. A deleted or unmounted folder simply opens no
    /// window, which is the Finder's own behavior.
    private func revealInFinder() {
        guard let url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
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
