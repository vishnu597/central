import AppKit
import CentralMail

/// Single-key shortcuts (j, k, e, r …) for the whole window.
///
/// A local event monitor sees key-downs before the responder chain, so the
/// router can act on them anywhere in the window — but it steps aside whenever
/// a text field or editor has focus, so typing "e" in a search never archives.
/// Shortcuts with ⌘/⌃/⌥ are left to the menu bar.
@MainActor
final class KeyRouter {
    private let model: AppModel
    private var monitor: Any?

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
        let typing = (window?.firstResponder as? NSTextView)?.isEditable == true

        if model.onboardingVisible { return false }

        if model.paletteVisible {
            if isEscape { model.paletteVisible = false; return true }
            if isUp || (flags.contains(.control) && event.charactersIgnoringModifiers == "p") { model.paletteMove(-1); return true }
            if isDown || (flags.contains(.control) && event.charactersIgnoringModifiers == "n") { model.paletteMove(1); return true }
            if isReturn { model.paletteRun(); return true }
            return false
        }

        if model.shortcutsVisible {
            if isEscape || event.characters == "?" { model.shortcutsVisible = false; return true }
            return false
        }

        if let composer = model.composer {
            if composer.autocomplete.isVisible, flags.isDisjoint(with: [.command, .control, .option]) {
                if isEscape { composer.autocomplete.clear(); return true }
                if isUp { composer.autocomplete.move(-1); return true }
                if isDown { composer.autocomplete.move(1); return true }
                if isReturn || code == Key.tab { composer.acceptSuggestion(); return true }
            }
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

        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) { return false }

        let ch = event.charactersIgnoringModifiers ?? ""

        if let prefix = model.pendingPrefix {
            model.endPrefix()
            switch (prefix, ch) {
            case ("g", "i"): model.perform(.goInbox)
            case ("g", "s"): model.perform(.goStarred)
            case ("g", "t"): model.perform(.goSent)
            case ("g", "d"): model.perform(.goDrafts)
            case ("g", "a"): model.perform(.goArchive)
            case ("*", "a"): model.perform(.selectAll)
            case ("*", "n"): model.perform(.clearSelection)
            default: break
            }
            return true
        }

        if isEscape {
            if !model.bulk.isEmpty { model.perform(.clearSelection) }
            else if model.focusMode { model.perform(.back) }
            else if model.isSearching { model.clearSearch() }
            else if model.focusedPane == .reader { model.focus(.list) }
            return true
        }
        if isReturn {
            switch model.focusedPane {
            case .sidebar: model.focus(.list)
            case .list: model.perform(.open)
            case .reader: break
            }
            return true
        }
        if code == Key.tab {
            model.perform(flags.contains(.shift) ? .focusPreviousPane : .focusNextPane)
            return true
        }
        if isUp || isDown {
            // In the reader, arrows scroll the message; elsewhere they move the cursor.
            if model.focusedPane == .reader { return false }
            model.moveCursor(isDown ? 1 : -1)
            return true
        }

        let command: Command? = switch ch {
        case "j": .next
        case "k": .previous
        case "e", "y": .archive
        case "#": .trash
        case "!": .markSpam
        case "s": .toggleStar
        case "u": .toggleUnread
        case "x": .toggleSelect
        case "z": .undo
        case "r": .reply
        case "a": .replyAll
        case "f": .forward
        case "c": .compose
        case "/": .search
        case "?": .showShortcuts
        case "I": .loadImages
        case "o": .open
        default: nil
        }
        if let command {
            if command == .undo, model.pendingUndoSend != nil { model.undoSendIfPending(); return true }
            model.perform(command)
            return true
        }
        if ch == "g" || ch == "*" {
            model.beginPrefix(ch)
            return true
        }
        return false
    }
}

extension AppModel {
    func undoSendIfPending() {
        if let id = pendingUndoSend { undoSend(id) }
    }
}
