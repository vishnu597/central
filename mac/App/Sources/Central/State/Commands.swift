import CentralDesign
import SwiftUI

/// Every user-facing action, defined once. Menus, the command palette, the
/// hint bar, tooltips and the keyboard router all read from this table, so an
/// action has the same name, icon and shortcut everywhere it appears.
enum Command: String, CaseIterable, Identifiable, Sendable {
    // Compose
    case compose, reply, replyAll, forward
    case sendLater, insertSnippet, manageSnippets
    // Triage
    case archive, trash, markSpam, toggleStar, toggleUnread, toggleSelect, selectAll, clearSelection, undo
    case snooze, unsnooze
    // Navigate
    case next, previous, open, back, search, palette, focusNextPane, focusPreviousPane
    case goInbox, goStarred, goSent, goDrafts, goArchive
    case goSnoozed, goScheduled
    // Reader
    case loadImages, toggleFocusMode, toggleSidebar, showShortcuts
    // Developer (mock data source)
    case devToggleOffline, devFailNextAction, devFailNextSend, devDeliverMail, devShowOnboarding

    var id: String { rawValue }

    enum Group: String, CaseIterable {
        case compose = "Compose"
        case triage = "Message"
        case navigate = "Navigate"
        case view = "View"
        case developer = "Developer"
    }

    var title: String {
        switch self {
        case .compose: "New message"
        case .reply: "Reply"
        case .replyAll: "Reply all"
        case .forward: "Forward"
        case .sendLater: "Send later…"
        case .insertSnippet: "Insert snippet…"
        case .manageSnippets: "Manage snippets…"
        case .snooze: "Snooze…"
        case .unsnooze: "Unsnooze"
        case .goSnoozed: "Go to Snoozed"
        case .goScheduled: "Go to Scheduled"
        case .archive: "Archive"
        case .trash: "Move to trash"
        case .markSpam: "Report spam"
        case .toggleStar: "Star"
        case .toggleUnread: "Mark as unread"
        case .toggleSelect: "Select"
        case .selectAll: "Select all"
        case .clearSelection: "Clear selection"
        case .undo: "Undo last action"
        case .next: "Next conversation"
        case .previous: "Previous conversation"
        case .open: "Open in focused reading"
        case .back: "Back to list"
        case .search: "Search mail"
        case .palette: "Command palette"
        case .focusNextPane: "Focus next pane"
        case .focusPreviousPane: "Focus previous pane"
        case .goInbox: "Go to Inbox"
        case .goStarred: "Go to Starred"
        case .goSent: "Go to Sent"
        case .goDrafts: "Go to Drafts"
        case .goArchive: "Go to Archive"
        case .loadImages: "Load images"
        case .toggleFocusMode: "Focused reading"
        case .toggleSidebar: "Show or hide sidebar"
        case .showShortcuts: "Keyboard shortcuts"
        case .devToggleOffline: "Simulate offline"
        case .devFailNextAction: "Fail next mailbox change"
        case .devFailNextSend: "Fail next send"
        case .devDeliverMail: "Deliver a new message"
        case .devShowOnboarding: "Show onboarding"
        }
    }

    var icon: CentralIcon {
        switch self {
        case .compose: .compose
        case .reply: .reply
        case .replyAll: .replyAll
        case .forward: .forward
        case .sendLater, .goScheduled: .outbox
        case .insertSnippet, .manageSnippets: .drafts
        case .snooze, .goSnoozed: .snoozed
        case .unsnooze: .inbox
        case .archive: .archive
        case .trash: .trash
        case .markSpam: .spam
        case .toggleStar: .starred
        case .toggleUnread: .markUnread
        case .toggleSelect, .selectAll: .select
        case .clearSelection: .close
        case .undo: .undo
        case .next: .next
        case .previous: .previous
        case .open: .focus
        case .back: .unfocus
        case .search: .search
        case .palette: .command
        case .focusNextPane, .focusPreviousPane: .sidebar
        case .goInbox: .inbox
        case .goStarred: .starred
        case .goSent: .sent
        case .goDrafts: .drafts
        case .goArchive: .allMail
        case .loadImages: .image
        case .toggleFocusMode: .focus
        case .toggleSidebar: .sidebar
        case .showShortcuts: .keyboard
        case .devToggleOffline: .offline
        case .devFailNextAction, .devFailNextSend: .warning
        case .devDeliverMail: .inbox
        case .devShowOnboarding: .person
        }
    }

    var group: Group {
        switch self {
        case .compose, .reply, .replyAll, .forward, .sendLater, .insertSnippet, .manageSnippets: .compose
        case .archive, .trash, .markSpam, .toggleStar, .toggleUnread, .toggleSelect, .selectAll, .clearSelection, .undo,
             .snooze, .unsnooze: .triage
        case .next, .previous, .open, .back, .search, .palette, .focusNextPane, .focusPreviousPane,
             .goInbox, .goStarred, .goSent, .goDrafts, .goArchive, .goSnoozed, .goScheduled: .navigate
        case .loadImages, .toggleFocusMode, .toggleSidebar, .showShortcuts: .view
        case .devToggleOffline, .devFailNextAction, .devFailNextSend, .devDeliverMail, .devShowOnboarding: .developer
        }
    }

    /// The single-key (Superhuman/Gmail style) shortcut, as displayed.
    var keys: [String] {
        switch self {
        case .compose: ["c"]
        case .reply: ["r"]
        case .replyAll: ["a"]
        case .forward: ["f"]
        case .sendLater: ["shift", "cmd", "return"]
        case .insertSnippet: ["cmd", "j"]
        case .manageSnippets: []
        case .snooze: ["h"]
        case .unsnooze: ["shift", "h"]
        case .goSnoozed: ["g", "h"]
        case .goScheduled: ["g", "l"]
        case .archive: ["e"]
        case .trash: ["#"]
        case .markSpam: ["!"]
        case .toggleStar: ["s"]
        case .toggleUnread: ["u"]
        case .toggleSelect: ["x"]
        case .selectAll: ["*", "a"]
        case .clearSelection: ["esc"]
        case .undo: ["z"]
        case .next: ["j"]
        case .previous: ["k"]
        case .open: ["return"]
        case .back: ["esc"]
        case .search: ["/"]
        case .palette: ["cmd", "k"]
        case .focusNextPane: ["tab"]
        case .focusPreviousPane: ["shift", "tab"]
        case .goInbox: ["g", "i"]
        case .goStarred: ["g", "s"]
        case .goSent: ["g", "t"]
        case .goDrafts: ["g", "d"]
        case .goArchive: ["g", "a"]
        case .loadImages: ["shift", "i"]
        case .toggleFocusMode: ["opt", "cmd", "return"]
        case .toggleSidebar: ["ctrl", "cmd", "s"]
        case .showShortcuts: ["?"]
        case .devToggleOffline, .devFailNextAction, .devFailNextSend, .devDeliverMail, .devShowOnboarding: []
        }
    }

    var keyStyle: KeyCombo.Style {
        switch self {
        case .selectAll, .goInbox, .goStarred, .goSent, .goDrafts, .goArchive, .goSnoozed, .goScheduled: .sequence
        default: .chord
        }
    }

    /// Conventional Mac menu equivalent. Single-letter shortcuts are handled by
    /// the key router instead so they never fire while typing.
    var menuShortcut: KeyboardShortcut? {
        switch self {
        case .compose: KeyboardShortcut("n", modifiers: .command)
        case .reply: KeyboardShortcut("r", modifiers: .command)
        case .replyAll: KeyboardShortcut("r", modifiers: [.command, .shift])
        case .forward: KeyboardShortcut("f", modifiers: [.command, .shift])
        case .archive: KeyboardShortcut("a", modifiers: [.command, .control])
        case .trash: KeyboardShortcut(.delete, modifiers: .command)
        case .markSpam: KeyboardShortcut("j", modifiers: [.command, .shift])
        case .toggleStar: KeyboardShortcut("l", modifiers: [.command, .shift])
        case .toggleUnread: KeyboardShortcut("u", modifiers: [.command, .shift])
        case .search: KeyboardShortcut("f", modifiers: [.command, .option])
        case .palette: KeyboardShortcut("k", modifiers: .command)
        case .goInbox: KeyboardShortcut("1", modifiers: .command)
        case .goStarred: KeyboardShortcut("2", modifiers: .command)
        case .goSent: KeyboardShortcut("3", modifiers: .command)
        case .goDrafts: KeyboardShortcut("4", modifiers: .command)
        case .goArchive: KeyboardShortcut("5", modifiers: .command)
        case .goSnoozed: KeyboardShortcut("6", modifiers: .command)
        case .goScheduled: KeyboardShortcut("7", modifiers: .command)
        case .sendLater: KeyboardShortcut(.return, modifiers: [.command, .shift])
        case .insertSnippet: KeyboardShortcut("j", modifiers: .command)
        case .loadImages: KeyboardShortcut("i", modifiers: [.command, .shift])
        case .toggleFocusMode: KeyboardShortcut(.return, modifiers: [.command, .option])
        case .toggleSidebar: KeyboardShortcut("s", modifiers: [.command, .control])
        case .showShortcuts: KeyboardShortcut("/", modifiers: [.command, .shift])
        case .next: KeyboardShortcut(.downArrow, modifiers: [.command, .option])
        case .previous: KeyboardShortcut(.upArrow, modifiers: [.command, .option])
        default: nil
        }
    }

    /// Title that reflects current state (Star ↔ Unstar).
    @MainActor func title(in model: AppModel) -> String {
        switch self {
        case .toggleStar: model.targetsAreStarred ? "Unstar" : "Star"
        case .toggleUnread: model.targetsAreUnread ? "Mark as read" : "Mark as unread"
        case .toggleSelect: model.cursorIsSelected ? "Deselect" : "Select"
        case .devToggleOffline: model.isOnline ? "Simulate offline" : "Go back online"
        case .toggleFocusMode: model.focusMode ? "Leave focused reading" : "Focused reading"
        default: title
        }
    }

    static var paletteCommands: [Command] {
        allCases.filter { ![.palette, .next, .previous, .focusPreviousPane].contains($0) }
    }
}
