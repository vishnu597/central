import Foundation

/// The shipped bindings for every command in the app's command table. Ids are
/// the app's `Command` raw values; the app asserts at launch that the two match.
public enum DefaultKeyBindings {
    public static let all: [KeyBindingDefinition] = [
        // Compose
        .init("compose", key: "c", menu: "cmd+n"),
        .init("reply", key: "r", menu: "cmd+r"),
        .init("replyAll", key: "a", menu: "shift+cmd+r"),
        .init("forward", key: "f", menu: "shift+cmd+f"),
        .init("sendLater", menu: "shift+cmd+return"),
        .init("insertSnippet", menu: "cmd+j"),
        .init("manageSnippets"),
        // Message
        .init("archive", key: "e", menu: "ctrl+cmd+a", alternates: ["y"]),
        .init("trash", key: "#", menu: "cmd+delete"),
        .init("markSpam", key: "!", menu: "shift+cmd+j"),
        .init("toggleStar", key: "s", menu: "shift+cmd+l"),
        .init("toggleUnread", key: "u", menu: "shift+cmd+u"),
        .init("toggleSelect", key: "x"),
        .init("selectAll", key: "* a"),
        .init("clearSelection", scope: .selection, key: "esc", alternates: ["* n"]),
        .init("undo", key: "z"),
        .init("snooze", key: "h"),
        .init("unsnooze", key: "H"),
        // Navigate
        .init("next", key: "j", menu: "opt+cmd+down"),
        .init("previous", key: "k", menu: "opt+cmd+up"),
        .init("open", key: "return", alternates: ["o"]),
        .init("back", scope: .focusedReading, key: "esc"),
        .init("search", key: "/", menu: "opt+cmd+f"),
        .init("palette", menu: "cmd+k"),
        .init("focusNextPane", key: "tab"),
        .init("focusPreviousPane", key: "shift+tab"),
        .init("goInbox", key: "g i", menu: "cmd+1"),
        .init("goStarred", key: "g s", menu: "cmd+2"),
        .init("goSent", key: "g t", menu: "cmd+3"),
        .init("goDrafts", key: "g d", menu: "cmd+4"),
        .init("goArchive", key: "g a", menu: "cmd+5"),
        .init("goSnoozed", key: "g h", menu: "cmd+6"),
        .init("goScheduled", key: "g l", menu: "cmd+7"),
        // View
        .init("loadImages", key: "I", menu: "shift+cmd+i"),
        .init("toggleFocusMode", menu: "opt+cmd+return"),
        .init("toggleSidebar", menu: "ctrl+cmd+s"),
        .init("showShortcuts", key: "?", menu: "cmd+?"),
        // Accounts
        .init("addAccount"),
        // Developer
        .init("devToggleOffline"),
        .init("devFailNextAction"),
        .init("devFailNextSend"),
        .init("devDeliverMail"),
        .init("devShowOnboarding"),
    ]
}
