import AppKit
import CentralMail

/// Single-key shortcuts (j, k, e, r …) for the whole window.
///
/// A local event monitor sees key-downs before the responder chain, so the
/// router can act on them anywhere in the window — but it steps aside whenever
/// a text field or editor has focus, so typing "e" in a search never archives.
/// Which key runs which command comes from `model.shortcuts`, the same store
/// the menus, palette and hint bar read. Menu shortcuts are left to the menu bar.
@MainActor
final class KeyRouter {
    private let model: AppModel
    private var monitor: Any?
    /// The main window. Keys typed in other windows (Settings) are ignored.
    weak var window: NSWindow? {
        didSet { if let window { claimLaunchFocus(in: window) } }
    }
    private var launchFocusClaimed = false
    /// Set by the first key-down, so the launch reset never undoes something the user did.
    private var userTyped = false

    init(model: AppModel) {
        self.model = model
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Local monitors are always called on the main thread.
            nonisolated(unsafe) let e = event
            let consumed = MainActor.assumeIsolated { self?.handle(e) ?? false }
            return consumed ? nil : event
        }
    }

    private enum Key {
        static let escape: UInt16 = 53
        static let returnKey: UInt16 = 36
        static let enter: UInt16 = 76
        static let tab: UInt16 = 48
        static let up: UInt16 = 126
        static let down: UInt16 = 125
        static let delete: UInt16 = 51
        static let left: UInt16 = 123
        static let right: UInt16 = 124
    }

    /// Whether a text field or editor in `window` has keyboard focus.
    static func textHasFocus(in window: NSWindow?) -> Bool {
        switch window?.firstResponder {
        case let text as NSText: text.isEditable
        case let field as NSTextField: field.isEditable
        default: false
        }
    }

    /// On launch the conversation list has focus, not the search field. AppKit's window
    /// restoration (and SwiftUI's first-key-view pick) can hand the first responder to the
    /// search field after the window appears, so the reset runs on the next turn and once
    /// more after restoration settles — unless the user has started typing by then.
    private func claimLaunchFocus(in window: NSWindow) {
        guard !launchFocusClaimed else { return }
        launchFocusClaimed = true
        window.initialFirstResponder = nil
        let reset = { @MainActor [weak self, weak window] in
            guard let self, let window, !self.userTyped, self.model.composer == nil, !self.model.paletteVisible else { return }
            if Self.textHasFocus(in: window) { window.makeFirstResponder(nil) }
            self.model.searchFocused = false
            self.model.focus(.list)
        }
        DispatchQueue.main.async { MainActor.assumeIsolated(reset) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated(reset) }
    }

    /// Returns true when the event was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let code = event.keyCode
        let isEscape = code == Key.escape
        let isReturn = code == Key.returnKey || code == Key.enter
        let isUp = code == Key.up
        let isDown = code == Key.down
        let window = event.window
        if let main = self.window, window !== main { return false }
        userTyped = true
        if model.shortcuts.isRecording { return false }
        // A stale `searchFocused` also counts: better a dead key than a stray command.
        let typing = Self.textHasFocus(in: window) || model.searchFocused
        let resolver = model.shortcuts.resolver
        let stroke = KeyStroke(event: event)

        if model.onboardingVisible { return false }

        if model.paletteVisible {
            if isEscape { model.paletteVisible = false; return true }
            if isUp || (flags.contains(.control) && event.charactersIgnoringModifiers == "p") { model.paletteMove(-1); return true }
            if isDown || (flags.contains(.control) && event.charactersIgnoringModifiers == "n") { model.paletteMove(1); return true }
            if isReturn { model.paletteRun(); return true }
            return false
        }

        if model.schedulePicker != nil {
            if isEscape { model.closeSchedulePicker(); return true }
            if isReturn { model.schedulePickerChoose(); return true }
            // The custom date field takes its own keys.
            if model.schedulePicker?.isCustom == true { return false }
            if isUp || event.charactersIgnoringModifiers == "k" { model.schedulePickerMove(-1); return true }
            if isDown || event.charactersIgnoringModifiers == "j" { model.schedulePickerMove(1); return true }
            if let ch = event.charactersIgnoringModifiers, let n = Int(ch), n >= 1, n <= (model.schedulePicker?.rowCount ?? 0) {
                model.schedulePickerChoose(n - 1)
                return true
            }
            return true
        }

        if model.shortcutsVisible {
            let toggle = stroke.map { resolver.binding(Command.showShortcuts.bindingID, .key) == KeyBinding($0) } ?? false
            if isEscape || toggle { model.shortcutsVisible = false; return true }
            return false
        }

        if let composer = model.composer {
            if composer.snippetPicker != nil {
                let count = model.snippets.library.matching(composer.snippetPicker?.query ?? "").count
                if isEscape { composer.closeSnippetPicker(); return true }
                if isUp { composer.moveSnippetCursor(-1, count: count); return true }
                if isDown { composer.moveSnippetCursor(1, count: count); return true }
                if isReturn {
                    let matches = model.snippets.library.matching(composer.snippetPicker?.query ?? "")
                    let i = composer.snippetPicker?.index ?? 0
                    if matches.indices.contains(i) { composer.insert(matches[i]) }
                    return true
                }
                return false
            }
            if composer.autocomplete.isVisible, flags.isDisjoint(with: [.command, .control, .option]) {
                if isEscape { composer.autocomplete.clear(); return true }
                if isUp { composer.autocomplete.move(-1); return true }
                if isDown { composer.autocomplete.move(1); return true }
                if isReturn || code == Key.tab { composer.acceptSuggestion(); return true }
            }
            if isEscape { model.closeComposer(); return true }
            if isReturn && flags.contains(.command) && flags.contains(.shift) { model.openSendLaterPicker(composer); return true }
            if isReturn && flags.contains(.command) { composer.commitRecipients(); model.send(composer); return true }
            if flags.contains(.command), event.charactersIgnoringModifiers == "j" {
                composer.openSnippetPicker(target: window?.firstResponder as? NSTextView)
                return true
            }
            return false
        }

        if typing {
            // ⌘K (and any other always-available chord) still reaches the app from a text field;
            // single keys and sequences never do.
            if let stroke {
                let command = resolver.command(forMenu: KeyBinding(stroke))
                    ?? resolver.command(forKey: KeyBinding(stroke), activeScopes: model.activeShortcutScopes)
                if KeyRoutePolicy.route(stroke, command: command, textFocused: true) == .app,
                   let command, let c = Command(rawValue: command) {
                    run(c)
                    return true
                }
            }
            guard model.searchFocused else { return false }
            if isEscape {
                model.escapeSearch()
                window?.makeFirstResponder(nil)
                return true
            }
            if code == Key.delete, model.searchInput.isEmpty, !model.searchTokens.isEmpty {
                model.removeLastSearchToken()
                return true
            }
            if isReturn || isDown {
                model.searchFocused = false
                model.focus(.list)
                window?.makeFirstResponder(nil)
                return true
            }
            return false
        }

        guard let stroke else { return false }
        let scopes = model.activeShortcutScopes

        // Chords: run a customised key binding unless the menu bar owns it.
        if stroke.isChord {
            guard model.pendingPrefix == nil, resolver.command(forMenu: KeyBinding(stroke)) == nil,
                  let id = resolver.command(forKey: KeyBinding(stroke), activeScopes: scopes),
                  let command = Command(rawValue: id) else { return false }
            run(command)
            return true
        }

        // The Scheduled mailbox lists outbox messages, not conversations.
        if model.isScheduledScope, model.focusedPane != .sidebar, model.pendingPrefix == nil {
            // Follow the user's bindings for next / previous / open / trash.
            let bound = resolver.command(forKey: KeyBinding(stroke), activeScopes: scopes).flatMap(Command.init(rawValue:))
            if bound == .next || isDown { model.moveScheduledCursor(1); return true }
            if bound == .previous || isUp { model.moveScheduledCursor(-1); return true }
            if isReturn || bound == .open { if let id = model.scheduledCursorItem?.id { model.editScheduled(id) }; return true }
            if bound == .trash || code == Key.delete { if let id = model.scheduledCursorItem?.id { model.cancelScheduled(id) }; return true }
        }

        if let prefix = model.pendingPrefix {
            model.endPrefix()
            if let id = resolver.command(forKey: KeyBinding([prefix, stroke]), activeScopes: scopes),
               let command = Command(rawValue: id) {
                run(command)
            }
            return true
        }

        // Return in the sidebar opens the list; in the reader it does nothing
        // (the message has focus) unless it's been bound to something there.
        if isReturn && model.focusedPane == .sidebar { model.focus(.list); return true }
        // Right and left show and hide the folders of the account under the cursor.
        if model.focusedPane == .sidebar, model.pendingPrefix == nil, code == Key.right || code == Key.left,
           case .mailbox(let account, _) = model.sidebarCursor {
            model.setAccountExpanded(account, code == Key.right)
            return true
        }

        if let id = resolver.command(forKey: KeyBinding(stroke), activeScopes: scopes),
           let command = Command(rawValue: id) {
            if command == .open && model.focusedPane == .reader { return true }
            run(command)
            return true
        }
        if resolver.isPrefix(stroke, activeScopes: scopes) {
            model.beginPrefix(stroke)
            return true
        }

        // Built-in navigation that isn't a command.
        if isEscape {
            if model.isSearching { model.clearSearch() }
            else if model.focusedPane == .reader { model.focus(.list) }
            return true
        }
        if isReturn { return true }
        if isUp || isDown {
            // In the reader, arrows scroll the message; elsewhere they move the cursor.
            if model.focusedPane == .reader { return false }
            model.moveCursor(isDown ? 1 : -1)
            return true
        }
        return false
    }
}

extension KeyRouter {
    private func run(_ command: Command) {
        if command == .undo { model.performUndo(); return }
        model.perform(command)
    }
}

extension AppModel {
    /// The app's Undo (`z`, and ⌘Z outside text fields): an unsent message first, then the last action.
    func performUndo() {
        if pendingUndoSend != nil { undoSendIfPending() } else { perform(.undo) }
    }

    func undoSendIfPending() {
        if let id = pendingUndoSend { undoSend(id) }
    }
}
