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
            if isEscape || event.characters == "?" { model.shortcutsVisible = false; return true }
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

        // The Scheduled mailbox lists outbox messages, not conversations.
        if model.isScheduledScope, model.focusedPane != .sidebar, model.pendingPrefix == nil {
            if ch == "j" || isDown { model.moveScheduledCursor(1); return true }
            if ch == "k" || isUp { model.moveScheduledCursor(-1); return true }
            if isReturn { if let id = model.scheduledCursorItem?.id { model.editScheduled(id) }; return true }
            if ch == "#" || code == Key.delete { if let id = model.scheduledCursorItem?.id { model.cancelScheduled(id) }; return true }
        }

        if let prefix = model.pendingPrefix {
            model.endPrefix()
            switch (prefix, ch) {
            case ("g", "i"): model.perform(.goInbox)
            case ("g", "s"): model.perform(.goStarred)
            case ("g", "t"): model.perform(.goSent)
            case ("g", "d"): model.perform(.goDrafts)
            case ("g", "a"): model.perform(.goArchive)
            case ("g", "h"): model.perform(.goSnoozed)
            case ("g", "l"): model.perform(.goScheduled)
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
        case "h": .snooze
        case "H": .unsnooze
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
