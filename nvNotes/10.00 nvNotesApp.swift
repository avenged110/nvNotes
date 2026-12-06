// MARK: - nvNotesApp.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Application entry point: the two scenes, the menu commands, and the app delegate that
// owns launch and termination.

import AppKit
import SwiftUI

// MARK: - nvNotesApp

@main
struct nvNotesApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// The one NoteStore for the process. Held here rather than constructed inside a view
    /// so that the app delegate can reach it during termination to flush a pending write.
    @State private var store: NoteStore

    init() {
        // Bootstrapped first: the shared logger reads its file name, its location and
        // its enabled predicate from this configuration, and anything constructed below
        // may log. The log lives alongside the app's other Application Support data
        // rather than in a Logs directory, which is where nvNotes has always written it —
        // hence `.custom`, re-read on every resolution.
        Logger.bootstrap(.init(fileName: "nvNotes.log",
                               destination: .custom { Preferences.dataFolderURL },
                               isEnabled: { Preferences.loggingEnabled }))

        // Registered before anything can read a preference, so a first launch sees the
        // intended defaults rather than UserDefaults' zero values.
        Preferences.ensureDefaultsRegistered()

        // After the defaults are registered — it reads the enabled predicate — so the
        // first log line of the session lands in a file that already exists.
        Logger.prepareLogDirectory()

        let store = NoteStore()
        _store = State(initialValue: store)
        AppDelegate.store = store

        // A fixed-size single-window app has no use for window tabbing, and leaving it on
        // adds "Show Tab Bar" and "Merge All Windows" to the menus.
        MenuBarPolicy.disableAutomaticWindowTabbing()
    }

    var body: some Scene {
        // `Window` rather than `WindowGroup`: nvNotes has exactly one window, and
        // WindowGroup would supply a File ▸ New Window command and let ⌘N open a second
        // copy of the library instead of creating a note.
        Window("nvNotes", id: "main") {
            MainView()
                .environment(store)
        }
        // Alongside MainWindowConfigurator's style-mask change: this stops SwiftUI from
        // proposing a resizable window, while the configurator makes the zoom button inert.
        .windowResizability(.contentSize)
        .defaultSize(width: Preferences.windowWidth, height: Preferences.windowHeight)
        .commands { NoteCommands(store: store) }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    /// Puts the keyboard back into the unified search field with its contents selected.
    ///
    /// A notification rather than a direct call because the field is an `NSToolbarItem`'s
    /// view owned by `MainWindowToolbar`, which nothing outside the main window — least of
    /// all a `Commands` builder, evaluated outside the view hierarchy — holds a reference
    /// to. Posted by both File ▸ "Search or Create…" (⌘L) and File ▸ "Close Selected Note".
    static let nvNotesFocusSearchField = Notification.Name("nvNotesFocusSearchField")

    /// Posted by File ▸ Rename (⌘R). Toggles the selected note's row into or out of inline
    /// edit mode.
    ///
    /// A notification because it is delivered synchronously on the turn it is posted. A
    /// flag on the store read as a view input instead depends on SwiftUI running an update
    /// pass, which it does not reliably do for a change raised from a `Commands` builder:
    /// the command then fires late, and a run of unanswered ⌘Rs comes due at once.
    static let nvNotesToggleRename = Notification.Name("nvNotesToggleRename")
    /// Posted by View ▸ View as Markdown (Static) / View as Text. The open Markdown note's
    /// editor switches to its other view — see `NoteEditorContainer.installViewModeBar`.
    static let nvNotesToggleViewMode = Notification.Name("nvNotesToggleViewMode")
    /// Posted by View ▸ Scroll to Top. The open note's body scrolls to its top or, with no
    /// note open, the notes list does — see `NSScrollView.glideToTop()`.
    static let nvNotesScrollToTop = Notification.Name("nvNotesScrollToTop")
}

extension NoteStore {
    /// Closes the selected note AND returns the keyboard to the search field — what
    /// File ▸ Close Selected Note (⌘D), Escape on the list, and Escape in the note body
    /// all mean. Declared beside the notification it posts, so `NoteStore` itself stays
    /// free of window plumbing.
    func closeSelectedNoteAndFocusSearchField() {
        closeSelectedNote()
        NotificationCenter.default.post(name: .nvNotesFocusSearchField, object: nil)
    }
}

// MARK: - NoteCommands

/// The menu commands that operate on notes.
///
/// These are declared as `.commands` rather than as `.keyboardShortcut` modifiers on
/// hidden buttons so they appear in the menu bar, where they are discoverable and where
/// macOS handles their enablement and localization of the standard key-equivalent glyphs.
private struct NoteCommands: Commands {
    let store: NoteStore
    /// The note text size, read so View ▸ Make Text Bigger / Smaller are disabled at the
    /// ends of the range and Make Text Normal Size at the default. See `Preferences.noteTextSize`.
    @AppStorage(Preferences.noteTextSizeKey) private var textSize = Double(Preferences.bodyFontSize)
    /// The installed plain-text editors behind File ▸ Edit With.
    private let editors = ExternalEditors.shared

    var body: some Commands {
        // "About nvNotes" (⌘?) opens the system About panel. AppKit fills it from
        // Info.plist (icon, name, version/build, copyright) and from the bundled
        // `Credits.html` for the license text, so nothing here is restated in source.
        //
        // UtilityKit's `AboutPanel` hands the panel those credits already built: left to
        // read `Credits.html` itself, AppKit starts WebKit on the main thread, and the app
        // hangs for seconds whenever WebKit starts cold.
        AppInfoCommands(appName: "nvNotes") { AboutPanel.show() }

        // Dropping the SwiftUI `Settings` scene also dropped the "Settings…" item it used
        // to inject into the application menu. This restores it at the same anchor, opening
        // the hand-built window on its default tab.
        AppSettingsCommands {
            NSApp.sendAction(#selector(AppDelegate.openSettingsWindow(_:)), to: nil, from: nil)
        }

        // ── File menu ────────────────────────────────────────────────────────────
        //
        // Built entirely in the `.newItem` slot, which is the anchor that creates the File
        // menu's top region, with `.saveItem` and `.printItem` emptied below so AppKit
        // contributes nothing of its own. The app has no document model, so every item the
        // framework would otherwise put here — New, Open…, Save, Revert, Page Setup — would
        // be dead.
        CommandGroup(replacing: .newItem) {

            Button("New") {
                Task { await store.createNote() }
            }
            .keyboardShortcut("n", modifiers: .command)
            // Driven by the store's observable folder state rather than by
            // `Preferences.hasSourceFolder`: the preference is a plain UserDefaults read
            // that nothing invalidates the menu on, and it would still report true for a
            // folder that has since gone missing.
            .disabled(store.sourceFolderState != .ready)

            Divider()

            // Renaming happens inline in the list, so this posts to the list rather than
            // doing the work itself — see `Notification.Name.nvNotesToggleRename`. ⌘R on a
            // row already in edit mode commits and leaves, so the one key is a way both in
            // and out.
            Button("Rename") {
                NotificationCenter.default.post(name: .nvNotesToggleRename, object: nil)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(store.noteForCommands == nil)

            Button("Reveal in Finder") {
                guard let note = store.selectedNote else { return }
                NSWorkspace.shared.activateFileViewerSelecting([note.url])
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.noteForCommands == nil)

            // Every installed plain-text editor.
            // Read from `ExternalEditors.shared`, which is observable, so the submenu is
            // rebuilt when the list changes (it is re-read each time the app is activated).
            //
            // No icons here: SwiftUI drops a `Label`'s icon when it builds the NSMenuItem
            // for a `Commands` body. `ExternalEditors.MenuIconDecorator` puts the
            // application icons on these items the moment SwiftUI adds them.
            Menu("Edit With") {
                ForEach(editors.installed) { editor in
                    Button(editor.name) {
                        guard let note = store.selectedNote else { return }
                        Task { await store.open(note, withApplicationAt: editor.url) }
                    }
                }
            }
            .disabled(store.noteForCommands == nil)

            // "Convert to Markdown file" or "Convert to plain text file": always the format
            // the selected note is NOT in. `noteFormatRevision` is read so the title is
            // re-derived after a conversion — `Note` is not observable, and the selection
            // is still the same object. With nothing selected the item is disabled and
            // worded for the default case, so ⌥⌘C stays registered either way.
            let convertTarget: NoteFileFormat = {
                _ = store.noteFormatRevision
                return store.selectedNote?.format.other ?? .markdown
            }()
            Button(convertTarget.convertMenuTitle) {
                guard let note = store.selectedNote else { return }
                Task { await store.convert(note, to: note.format.other) }
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(store.noteForCommands == nil)

            // Deselects the note and returns the keyboard to the search field. See
            // `NoteStore.closeSelectedNote()` for what "closed" means here.
            //
            // ⌘D, not Escape: a menu key equivalent is matched before the responder chain
            // sees the key, so an Escape here would swallow every Escape in the app (clear
            // the search field, cancel an inline rename). Escape reaches this behavior from
            // `NoteTextView` instead, scoped to whoever holds the keyboard.
            Button("Close Selected Note") {
                store.closeSelectedNoteAndFocusSearchField()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(store.noteForCommands == nil)

            Button("Delete") {
                guard let note = store.selectedNote else { return }
                Task { await store.delete(note) }
            }
            // ⌘⌫ is the standard macOS "move to trash" equivalent, and this does move the
            // file to the Trash rather than unlinking it.
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(store.noteForCommands == nil)

            Divider()

            // The counterpart to Escape: the keyboard goes back to the field from wherever
            // it was, and nothing is cleared — not the query, not the selection. Available
            // at all times, because "put me back in the search field" is never a request
            // that has to be declined.
            Button("Search or Create…") {
                NotificationCenter.default.post(name: .nvNotesFocusSearchField, object: nil)
            }
            .keyboardShortcut("l", modifiers: .command)

        }

        // "Close Window" fills the `.saveItem` slot: replacing it removes AppKit's "Close"
        // and "Close All", and replacing it with something (not nothing) avoids the
        // trailing separator an emptied group leaves behind. SwiftUI adds the divider above
        // it on its own.
        CommandGroup(replacing: .saveItem) {
            // Printing, on AppKit's print system — see 23.30 NotePrinting.swift. Page
            // Setup governs the paper every print starts from; Print prints the open note.
            Button("Page Setup…") {
                NotePrinter.runPageSetup()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])

            Button("Print…") {
                guard let note = store.selectedNote else { return }
                NotePrinter.print(note, store: store)
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(store.noteForCommands == nil)

            Divider()

            // Closing the last window quits the app — see
            // `applicationShouldTerminateAfterLastWindowClosed` below.
            Button("Close Window") {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w", modifiers: .command)
        }

        // ── Edit menu ────────────────────────────────────────────────────────────
        //
        // Find-within-the-open-note. The find bar is the app's own, not an NSTextFinder,
        // so its menu items have to be the app's own too. They post to whichever find
        // controller is alive (see 23.10 NoteFindBar.swift) since a `Commands` builder has
        // nothing to call. Placed after `.textEditing` so they land where Find is expected.
        //
        // Escape is NOT bound to "Close Find Bar" here, for the reason at "Close Selected
        // Note" above; it is handled on the responders instead (`NoteFindController`,
        // `NoteTextView`).
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Find…") { NoteFindAction.toggle.post() }
                    .keyboardShortcut("f", modifiers: .command)

                Button("Find Next") { NoteFindAction.next.post() }
                    .keyboardShortcut("g", modifiers: .command)

                Button("Find Previous") { NoteFindAction.previous.post() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])

                Button("Use Selection for Find") { NoteFindAction.useSelection.post() }
                    .keyboardShortcut("e", modifiers: .command)
            }
            // Every one of them acts on the open note, and there is nothing to find in a
            // note that is not open.
            .disabled(store.noteForCommands == nil)

            // Spell checking as you type, remembered PER NOTE — on unless turned off for
            // the open note. A Toggle over the store rather than AppKit's own
            // `toggleContinuousSpellChecking:` item: that would flip whichever text view
            // holds the keyboard (often the search field's editor) and forget it with the
            // note. The note body's contextual-menu copy of the item is routed to the same
            // store call — see `NoteTextView.toggleContinuousSpellChecking(_:)`.
            //
            // Substitutions are not offered: they are off in every note on purpose (see
            // `NoteEditorRepresentable.makeNSView`).
            Menu("Spelling and Grammar") {
                Toggle("Check Spelling While Typing", isOn: Binding(
                    get: { store.selectedNote.map(store.isSpellCheckingEnabled(for:)) ?? false },
                    set: { enabled in
                        guard let note = store.selectedNote else { return }
                        store.setSpellChecking(enabled, for: note)
                    }))
            }
            .disabled(store.noteForCommands == nil)
        }

        // The app cannot open a second window, so the standard Window-menu items for
        // doing so would be dead.
        EmptyCommandGroup(.singleWindowList)

        // The search field IS the toolbar (see 21.00 SearchField.swift), so the View
        // menu's stock "Hide Toolbar" and "Customize Toolbar…" items would offer to take
        // the app's primary control away and to rearrange a toolbar with one item in it.
        // Replacing the group removes both, and what replaces them is the menu's one item
        // of the app's own: the switch between a Markdown note's two views.
        //
        // ONE item whose title names the view it would switch TO, always present so ⇧⌘M
        // stays registered, and disabled unless a Markdown note is open. The title and
        // enablement are read from the store's observable state, so the menu is current
        // whenever it is opened. The switch itself belongs to the editor, which is told
        // by notification, as the Find items tell the find bar.
        CommandGroup(replacing: .toolbar) {
            // The open note's top or, with none open, the list's. Disabled only when there
            // is nothing to scroll: no note open and the list fits its viewport.
            Button("Scroll to Top") {
                NotificationCenter.default.post(name: .nvNotesScrollToTop, object: nil)
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(!store.isMainWindowKey || (store.selectedNote == nil && !store.isNotesListScrollable))

            Divider()

            let isMarkdownOpen = store.noteForCommands?.isMarkdown == true
            Button(isMarkdownOpen && store.isShowingStaticMarkdown
                   ? "View as Text" : "View as Markdown (Static)") {
                NotificationCenter.default.post(name: .nvNotesToggleViewMode, object: nil)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(!isMarkdownOpen)

            Divider()

            // The note body's text size, one point a step, for every note at once and for
            // both of a Markdown note's views. Not tied to an open note: it is a setting,
            // and the next note opened shows it. Printing keeps its own size.
            let size = Preferences.clampedNoteTextSize(textSize)
            Button("Make Text Bigger") { Preferences.adjustNoteTextSize(by: 1) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(size >= Preferences.noteTextSizeRange.upperBound)

            Button("Make Text Normal Size") { Preferences.resetNoteTextSize() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(size == Preferences.bodyFontSize)

            Button("Make Text Smaller") { Preferences.adjustNoteTextSize(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(size <= Preferences.noteTextSizeRange.lowerBound)

            // Sets the group off from the system's Enter Full Screen, which follows it.
            Divider()
        }

        // No help book, so no Help menu. Emptying the group is what stops SwiftUI putting
        // a populated Help menu back each time it rebuilds the menu bar; the AppDelegate
        // then takes out the empty title that remains via MenuBarKit's `HelpMenuRemover`.
        EmptyCommandGroup(.help)
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, Loggable {
    nonisolated static let logTag = "[AppDelegate]"

    /// Set from the App's initializer. Static because NSApplicationDelegateAdaptor
    /// constructs the delegate itself, leaving no initializer to inject through.
    @MainActor static var store: NoteStore?

    /// The Settings window. Owned here because the delegate is the end of the responder
    /// chain, which is where the menu item below dispatches to — and because it must
    /// outlive any one window or view. Built at launch rather than at init because its
    /// one tab needs the store, which is set from the App's initializer.
    /// See 40.00 SettingsView.swift.
    private var settingsWindowController: SettingsWindowController?

    /// ⌘Z restores deleted notes, most recent first, until a note is edited — see
    /// `NoteStore.canUndoDeletion` — and ⌘Z and ⇧⌘Z do nothing at all while a Markdown
    /// note shows its static view. See `undoKeyResponse(to:in:store:)`.
    private func installDeletionUndoKey() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Not in the Settings window, which has no notes to restore or protect.
            guard let store = AppDelegate.store,
                  event.window?.delegate !== self?.settingsWindowController
            else { return event }
            switch Self.undoKeyResponse(to: event, in: event.window, store: store) {
            case .pass:
                return event
            case .swallow:
                return nil
            case .restoreDeletion:
                Task { await store.undoLastDeletion() }
                return nil
            }
        }
    }

    /// ⌘= as a second key for View ▸ Make Text Bigger, as Safari and TextEdit have it.
    ///
    /// The menu item's key is ⌘+, and AppKit matches it only when "+" is what is typed —
    /// ⇧⌘= on most layouts. Plain ⌘= reaches no menu item (checked: `NSMenu` does not
    /// match "+" against it), so it is taken here. Not in a panel or under a sheet, whose
    /// keys are their own.
    private func installTextSizeKeyAlias() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "=",
                  let window = event.window, !(window is NSPanel), window.attachedSheet == nil
            else { return event }
            // At the largest size the menu item is disabled, and a key aimed at a disabled
            // item beeps — as ⌘− does at the smallest. This key reaches no item, so the
            // beep is given here.
            guard Preferences.noteTextSize < Preferences.noteTextSizeRange.upperBound else {
                NSSound.beep()
                return nil
            }
            Preferences.adjustNoteTextSize(by: 1)
            return nil
        }
    }

    /// Keeps `NoteStore.isMainWindowKey` current. A panel (an alert) taking the keyboard
    /// leaves it as it was: the main window is still the one being worked in.
    private func trackMainWindowKey() {
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, !(window is NSPanel),
              let store = Self.store else { return }
        let isMain = window.delegate !== settingsWindowController
        if store.isMainWindowKey != isMain { store.isMainWindowKey = isMain }
    }

    /// What the undo key monitor does with a key press.
    enum UndoKeyResponse: Equatable {
        /// Passed on untouched, to the menu and the responder chain.
        case pass
        /// Taken, and nothing done: no undo, no restored note, no beep.
        case swallow
        /// Taken, and the most recent deletion restored.
        case restoreDeletion
    }

    /// Decides what ⌘Z or ⇧⌘Z pressed in `window` does before the menu sees it. Every
    /// other key, and any key in an alert or under a sheet — whose ⌘Z is about that, not
    /// the library — is passed on.
    ///
    ///  - While a Markdown note shows its static view, both keys are swallowed: the view
    ///    is read-only, so there is nothing in it to undo, and a note restored by a key
    ///    that is meant to do nothing there would be a surprise. So too from the notes
    ///    list, or with nothing holding the keyboard (under the loading spinner).
    ///
    ///    The exception is a text field being typed in — the search field, a note's name
    ///    in the list — which has nothing to do with the view beside it: ⌘Z and ⇧⌘Z undo
    ///    and redo its typing there as anywhere. Short of restoring a deleted note, which
    ///    is not the field's to undo, and which a field's undo can reach (measured): a
    ///    field's own history, once empty, hands undo on to the window's undo manager,
    ///    where a deletion is recorded — and the search field keeps its typing in that
    ///    manager to begin with. So what decides is the next step to be undone: the
    ///    field's own, or failing one (an empty name) the window's.
    ///  - Otherwise ⌘Z restores the most recent deletion once the standard undo has
    ///    nothing left: the window's undo manager holds the latest deletion as Edit ▸ Undo
    ///    Delete only until something else is registered above it, and the editor's
    ///    history, which is its own, never holds one. So this acts only when whatever
    ///    holds the keyboard has nothing to undo, and otherwise passes ⌘Z on untouched.
    static func undoKeyResponse(to event: NSEvent, in window: NSWindow?, store: NoteStore) -> UndoKeyResponse {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == .command || modifiers == [.command, .shift],
              event.charactersIgnoringModifiers?.lowercased() == "z",
              let window, !(window is NSPanel), window.attachedSheet == nil
        else { return .pass }
        if store.isStaticMarkdownOnScreen {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return .swallow }
            let isUndo = modifiers == .command
            let next = [editor.undoManager, window.undoManager]
                .compactMap { manager in isUndo ? manager?.undoActionName : manager?.redoActionName }
                .first { !$0.isEmpty }
            // Nothing named is nothing to undo: taken quietly rather than beeped at.
            guard let next, next != NoteStore.deletionUndoActionName else { return .swallow }
            return .pass
        }
        guard modifiers == .command, store.canUndoDeletion,
              (window.firstResponder?.undoManager ?? window.undoManager)?.canUndo != true
        else { return .pass }
        return .restoreDeletion
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Defaults are registered in `nvNotesApp.init()`, which runs before this and before
        // anything can read a preference. Registering again here was a no-op — the
        // registration is a `static let` — so it is not repeated.
        if let store = Self.store {
            settingsWindowController = NotesSettingsWindow.makeController(store: store)
        }
        ExternalEditors.MenuIconDecorator.install()

        // SwiftUI rebuilds the menu bar whenever a `Commands` body re-evaluates (here, on
        // every selected-note change and when the library finishes loading), and a rebuild
        // puts the emptied Help title back. MenuBarKit's HelpMenuRemover removes it at
        // launch and again after every rebuild.
        HelpMenuRemover.install()

        installDeletionUndoKey()
        installTextSizeKeyAlias()
        trackMainWindowKey()

        // So the first switch to the static Markdown view is as quick as the rest. Mostly
        // in the background; its short main-thread part waits until launch has settled.
        if let store = Self.store { NoteMarkdownWarmUp.schedule(store: store) }

        Self.log("nvNotes launched")
    }

    // MARK: - Responder-Chain Actions

    /// Opens Settings on its default tab, behind "Settings…" and behind the main window's
    /// "Source Folder Unavailable" alert.
    @objc func openSettingsWindow(_ sender: Any?) {
        // The controller is nil only if the store was missing at launch — the window is
        // then not opened rather than opened broken.
        guard let settingsWindowController else {
            Self.log("Settings window requested before the store was available.")
            return
        }
        settingsWindowController.open()
    }

    /// Quitting when the window closes is correct for a single-window utility: there is
    /// nothing left to interact with, and leaving a menu bar behind with no window is a
    /// state the person cannot act on.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Defers termination just long enough to flush an in-flight note edit and the log
    /// buffer. `.terminateLater` makes AppKit wait for the matching
    /// `reply(toApplicationShouldTerminate:)`, so the debounced write is not lost to the
    /// process exiting first. Both steps are bounded and fast.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            let saved = await Self.store?.shutdown() ?? true

            // The one case where quitting would destroy something: the open note's text
            // could not be written, so it exists only in memory and dies with the process.
            // The person is asked, with a BLOCKING alert, rather than told with a sheet
            // that termination outruns — see `NoteStore.confirmQuitDiscardingUnsavedNote()`.
            if !saved, let store = Self.store, !store.confirmQuitDiscardingUnsavedNote() {
                await Logger.logAwaiting("Termination canceled: a note could not be saved",
                                         cName: Self.logTag)
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }

            await Logger.logAwaiting("nvNotes terminating", cName: Self.logTag)
            await Logger.shutdownLoggingAwaiting()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

