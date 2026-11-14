// MARK: - ExternalEditors.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// "Edit With": opening a note's plain text file in another application.
//
// Both menus that offer it — File ▸ Edit With and the list's contextual menu — read from
// the one registry here, so the two cannot drift.
//
// Which applications
// ──────────────────
// Launch Services keeps a database of which installed applications declare they can open
// which content types (from each app's `CFBundleDocumentTypes`). nvALT read that database
// through `LSCopyApplicationURLsForURL`; this asks the same database through its modern
// front, `NSWorkspace.urlsForApplications(toOpen:)`, for everything that accepts
// `public.plain-text` — TextEdit out of the box, and BBEdit, Sublime Text, and the like
// once installed. nvNotes itself is left out, since it is already where the note is open.
//
// The sandbox
// ───────────
// Handing a file to another application is done by Launch Services, not by this process,
// and Launch Services extends the receiving application's sandbox to cover the file it
// was asked to open — the same mechanism that lets Mail hand an attachment to Preview.
// The only requirement is that nvNotes itself can read the file, which it can: the notes
// folder is held through a security-scoped bookmark (see `NoteFileStore`).

import AppKit
import UniformTypeIdentifiers

// MARK: - ExternalEditor

/// One application able to open a plain text file: what a menu needs to show it and what
/// `NSWorkspace` needs to open with it.
struct ExternalEditor: Identifiable, Hashable {
    /// The `.app` bundle.
    let url: URL
    /// The name as Finder shows it, without the `.app`.
    let name: String
    /// The application's icon, sized for a menu item.
    let icon: NSImage

    var id: URL { url }

    /// - Returns: nil if `url` is not an application bundle.
    init?(url: URL) {
        guard let bundle = Bundle(url: url), bundle.bundleIdentifier != nil else { return nil }
        self.init(url: url, name: Self.displayName(of: bundle, at: url))
    }

    /// For a bundle already read (see `ExternalEditors.refresh()`, which reads them off
    /// the main thread): only the icon is loaded here.
    init(url: URL, name: String) {
        self.url = url
        self.name = name
        // `icon(forFile:)` returns the workspace's shared image; resized on a copy so the
        // shared one is left as it was.
        let icon = NSWorkspace.shared.icon(forFile: url.path).copy() as! NSImage
        icon.size = NSSize(width: 16, height: 16)
        self.icon = icon
    }

    /// The application's name as Finder shows it, without the `.app`.
    static func displayName(of bundle: Bundle, at url: URL) -> String {
        let info = bundle.localizedInfoDictionary ?? bundle.infoDictionary ?? [:]
        return (info["CFBundleDisplayName"] as? String)
            ?? (bundle.infoDictionary?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    static func == (lhs: ExternalEditor, rhs: ExternalEditor) -> Bool { lhs.url == rhs.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

// MARK: - ExternalEditors

/// The installed plain-text editors, and opening a note in one.
@MainActor
@Observable
final class ExternalEditors: Loggable {
    nonisolated static let logTag = "[ExternalEditors]"

    static let shared = ExternalEditors()

    /// Every installed application registered to open plain text, nvNotes excluded,
    /// sorted by name. Refreshed whenever the app becomes active, since an application
    /// cannot be installed without leaving nvNotes to do it.
    private(set) var installed: [ExternalEditor] = []

    private var activationObserver: (any NSObjectProtocol)?

    private init() {
        refresh()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil,
            queue: .main) { _ in
                MainActor.assumeIsolated { ExternalEditors.shared.refresh() }
            }
    }

    /// The application list the current `installed` was built from. See `refresh()`.
    private var lastApplicationURLs: [URL]?

    /// Bumped per rebuild, so a slower, older one cannot overwrite a newer one's result.
    private var refreshGeneration = 0

    /// Re-reads the Launch Services database.
    ///
    /// Runs at launch and on every app activation. Launch Services' list is compared
    /// first, so an unchanged set of applications costs that one query (0.4 ms, measured).
    /// When it HAS changed — which includes the first call — reading every application's
    /// bundle for its identifier and name happens off the main thread: done inline it was
    /// 49 ms for fourteen applications (measured), on the main thread, before the first
    /// frame. Only the icons are loaded back here, for the handful that survive
    /// de-duplication. `installed` is therefore empty for a moment after launch; it is
    /// observable, and the menus built from it fill in when it lands.
    func refresh() {
        let applications = NSWorkspace.shared.urlsForApplications(toOpen: UTType.plainText)
        guard applications != lastApplicationURLs else { return }
        lastApplicationURLs = applications

        refreshGeneration += 1
        let generation = refreshGeneration
        let selfID = Bundle.main.bundleIdentifier
        Task { @MainActor [weak self] in
            let described = await Task.detached(priority: .utility) {
                Self.describe(applications, excluding: selfID)
            }.value
            guard let self, self.refreshGeneration == generation else { return }
            self.installed = described.map { ExternalEditor(url: $0.url, name: $0.name) }
        }
    }

    /// One entry per distinct application among `applications`, sorted by name. Reads
    /// bundles from disk; safe on any thread.
    nonisolated private static func describe(_ applications: [URL],
                                             excluding selfID: String?) -> [(url: URL, name: String)] {
        var seen = Set<String>()
        var editors: [(url: URL, name: String)] = []
        for url in applications {
            // One entry per application: Launch Services lists every copy it knows of,
            // and a second copy of BBEdit in ~/Downloads is not a second editor.
            guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier,
                  bundleID != selfID,
                  seen.insert(bundleID).inserted else { continue }
            editors.append((url, ExternalEditor.displayName(of: bundle, at: url)))
        }
        editors.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return editors
    }

    // MARK: Opening

    /// Opens `file` in the application at `application`, bringing it to the front.
    ///
    /// The completion handler is called by Launch Services on a queue of its own, not on
    /// the main thread. Declared `@Sendable` so it is NOT inferred to be main-actor
    /// isolated from this context — Swift 6 enforces that inference at runtime, and a
    /// main-actor closure called off-main traps. Nothing actor-bound is touched until the
    /// hop back to the main actor inside.
    static func open(_ file: URL, with application: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([file], withApplicationAt: application,
                                configuration: configuration) { @Sendable _, error in
            guard let error else { return }
            let reason = error.localizedDescription
            Task { @MainActor in
                log("Could not open \(file.lastPathComponent) with "
                    + "\(application.lastPathComponent): \(reason)", level: .error)
                presentOpenFailure(file: file, application: application, reason: reason)
            }
        }
    }

    /// Tells the person an open did not happen — the application refused the file, is
    /// damaged, or was removed between the menu being built and being chosen.
    private static func presentOpenFailure(file: URL, application: URL, reason: String) {
        let name = ExternalEditor(url: application)?.name
            ?? application.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\u{201C}\(file.lastPathComponent)\u{201D} could not be opened in \(name)."
        alert.informativeText = reason
        alert.addButton(withTitle: "OK")
        alert.presentAttached()
    }
}

// MARK: - MenuIconDecorator

extension ExternalEditors {

    /// Puts the application icons on the File ▸ Edit With items that SwiftUI builds.
    ///
    /// SwiftUI owns the File menu, and it does two things that rule out building the
    /// submenu in AppKit: it fills each submenu lazily, after menu tracking has begun, and
    /// it rebuilds the items whenever the `Commands` body re-evaluates — so an item put
    /// there from outside arrives late and does not survive. It also drops a `Label`'s
    /// icon when it makes the `NSMenuItem`. So the SwiftUI menu is left to do everything
    /// it does natively (timing, enabling, rebuilding), and this only decorates: AppKit
    /// posts `NSMenu.didAddItemNotification` for every item added to any menu, and the
    /// items SwiftUI adds to a menu titled "Edit With" get the icon of the editor with the
    /// same name. Setting an image is itself a change to the item, so the handler bails on
    /// an item that already has one rather than re-entering. The contextual menu builds its
    /// own AppKit items with icons and never needs this.
    @MainActor
    final class MenuIconDecorator: NSObject {
        private static var installed: MenuIconDecorator?

        static func install() {
            guard installed == nil else { return }
            let decorator = MenuIconDecorator()
            // Selector-based, not block-based: the block form must be `@Sendable`, and a
            // Notification carrying an NSMenu is not. Menus are only ever mutated on the
            // main thread, so this is called there, where the actor check passes.
            // Both notifications, in case the title is set on the item after it is added:
            // the second fires on any change to an item, title included.
            for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
                NotificationCenter.default.addObserver(decorator,
                                                       selector: #selector(menuDidAddItem(_:)),
                                                       name: name, object: nil)
            }
            installed = decorator
        }

        @objc private func menuDidAddItem(_ note: Notification) {
            guard let menu = note.object as? NSMenu, Self.isEditWithMenu(menu),
                  let index = note.userInfo?["NSMenuItemIndex"] as? Int,
                  index >= 0, index < menu.numberOfItems,
                  let item = menu.item(at: index) else { return }
            Self.decorate(item)
        }

        private static func isEditWithMenu(_ menu: NSMenu) -> Bool {
            if menu.title == "Edit With" { return true }
            // SwiftUI does not always title the submenu; the parent item is always titled.
            // Found by walking down from the main menu rather than reading back up through
            // `menu.supermenu`, which AppKit declares `unowned(unsafe)`.
            guard let mainMenu = NSApp.mainMenu else { return false }
            return hasEditWithItem(in: mainMenu, opening: menu)
        }

        /// Whether `parent`, or any menu beneath it, holds the "Edit With" item whose
        /// submenu is `menu`.
        private static func hasEditWithItem(in parent: NSMenu, opening menu: NSMenu) -> Bool {
            parent.items.contains { item in
                guard let submenu = item.submenu else { return false }
                if submenu === menu { return item.title == "Edit With" }
                return hasEditWithItem(in: submenu, opening: menu)
            }
        }

        private static func decorate(_ item: NSMenuItem) {
            guard item.image == nil, !item.isSeparatorItem,
                  let editor = shared.installed.first(where: { $0.name == item.title })
            else { return }
            item.image = editor.icon
        }
    }
}

// MARK: - EditWithMenuItem

/// "Edit With ▸" for the list's contextual menu: every installed plain-text editor, icon
/// and name. The File menu's copy is
/// SwiftUI's, in `NoteCommands`; the two are kept to the same items and order by hand.
///
/// The submenu is filled in `menuNeedsUpdate`, on every showing, from a registry that is
/// re-read each time the app is activated — so a newly installed editor is in the list the
/// first time the menu opens after it.
final class EditWithMenuItem: NSMenuItem, NSMenuDelegate, NSMenuItemValidation {

    private let note: @MainActor () -> Note?
    /// Opens through the store, which saves the note's pending edit first.
    private let store: NoteStore

    /// - Parameters:
    ///   - store: The store that opens the note. See `NoteStore.open(_:withApplicationAt:)`.
    ///   - note: The note to act on, asked when the menu is shown; nil disables the item.
    init(store: NoteStore, note: @escaping @MainActor () -> Note?) {
        self.store = store
        self.note = note
        // An action of its own, targeted at itself, so the enclosing menu's auto-enabling
        // consults `validateMenuItem` — an item with a submenu and no action is enabled
        // unconditionally.
        super.init(title: "Edit With", action: #selector(noop), keyEquivalent: "")
        target = self
        let submenu = NSMenu(title: "Edit With")
        submenu.autoenablesItems = false
        submenu.delegate = self
        self.submenu = submenu
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func noop() {}

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated { note() != nil }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            menu.removeAllItems()
            guard let note = note() else { return }
            for editor in ExternalEditors.shared.installed {
                let item = NoteActionMenuItem(title: editor.name, keyEquivalent: "") { [store] in
                    Task { await store.open(note, withApplicationAt: editor.url) }
                }
                item.image = editor.icon
                menu.addItem(item)
            }
        }
    }
}
