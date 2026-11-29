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
    weak var window: NSWindow?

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
        if model.shortcuts.isRecording { return false }
        let typing = (window?.firstResponder as? NSTextView)?.isEditable == true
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

        if model.shortcutsVisible {
            let toggle = stroke.map { resolver.binding(Command.showShortcuts.bindingID, .key) == KeyBinding($0) } ?? false
            if isEscape || toggle { model.shortcutsVisible = false; return true }
            return false
        }

        if let composer = model.composer {
            if isEscape { model.closeComposer(); return true }
            if isReturn && flags.contains(.command) { composer.commitRecipients(); model.send(composer); return true }
            return false
        }

        if typing {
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
        if command == .undo, model.pendingUndoSend != nil { model.undoSendIfPending(); return }
        model.perform(command)
    }
}

extension AppModel {
    func undoSendIfPending() {
        if let id = pendingUndoSend { undoSend(id) }
    }
}
