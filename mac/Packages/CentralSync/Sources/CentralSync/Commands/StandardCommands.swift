import CentralCore
import Foundation

/// Central's built-in command catalogue: stable IDs, titles and default shortcuts.
/// The app supplies availability and handlers when registering:
///
/// ```swift
/// try registry.register(Command(StandardCommands.archive,
///     isAvailable: { $0.hasSelection },
///     perform: { ctx in try await engine.perform(.archive, on: ctx.selection) }))
/// ```
public enum StandardCommands {
    // Application
    public static let commandPalette = CommandDescriptor(
        id: "app.commandPalette", title: "Command Palette", category: .application,
        defaultBinding: "cmd+k", keywords: ["actions", "commands"], showsInPalette: false)
    public static let undo = CommandDescriptor(
        id: "app.undo", title: "Undo", category: .application, defaultBinding: "cmd+z", keywords: ["revert"])
    public static let preferences = CommandDescriptor(
        id: "app.preferences", title: "Settings", category: .application, defaultBinding: "cmd+,",
        keywords: ["preferences", "options"])
    public static let keyboardShortcuts = CommandDescriptor(
        id: "app.keyboardShortcuts", title: "Keyboard Shortcuts", category: .application,
        defaultBinding: "shift+/", keywords: ["help", "keys", "bindings"])

    // Navigation
    public static let goToInbox = CommandDescriptor(
        id: "nav.inbox", title: "Go to Inbox", category: .navigation, defaultBinding: "g i")
    public static let goToStarred = CommandDescriptor(
        id: "nav.starred", title: "Go to Starred", category: .navigation, defaultBinding: "g s",
        keywords: ["flagged"])
    public static let goToSent = CommandDescriptor(
        id: "nav.sent", title: "Go to Sent", category: .navigation, defaultBinding: "g t")
    public static let goToDrafts = CommandDescriptor(
        id: "nav.drafts", title: "Go to Drafts", category: .navigation, defaultBinding: "g d")
    public static let goToArchive = CommandDescriptor(
        id: "nav.archive", title: "Go to Archive", category: .navigation, defaultBinding: "g a",
        keywords: ["all mail"])
    public static let nextConversation = CommandDescriptor(
        id: "nav.next", title: "Next Conversation", category: .navigation, defaultBinding: "j",
        scope: .conversationList, keywords: ["down"])
    public static let previousConversation = CommandDescriptor(
        id: "nav.previous", title: "Previous Conversation", category: .navigation, defaultBinding: "k",
        scope: .conversationList, keywords: ["up"])
    public static let openConversation = CommandDescriptor(
        id: "nav.open", title: "Open Conversation", category: .navigation, defaultBinding: "return",
        scope: .conversationList)
    public static let backToList = CommandDescriptor(
        id: "nav.back", title: "Back to List", category: .navigation, defaultBinding: "escape", scope: .reader)
    public static let switchAccount = CommandDescriptor(
        id: "account.switch", title: "Switch Account", category: .account, defaultBinding: "ctrl+tab",
        keywords: ["unified inbox"])

    // Mailbox
    public static let archive = CommandDescriptor(
        id: "mailbox.archive", title: "Archive", category: .mailbox, defaultBinding: "e", scope: .conversationList,
        keywords: ["done"])
    public static let trash = CommandDescriptor(
        id: "mailbox.trash", title: "Move to Trash", category: .mailbox, defaultBinding: "#",
        scope: .conversationList, keywords: ["delete", "remove"])
    public static let markRead = CommandDescriptor(
        id: "mailbox.markRead", title: "Mark as Read", category: .mailbox, defaultBinding: "shift+i",
        scope: .conversationList)
    public static let markUnread = CommandDescriptor(
        id: "mailbox.markUnread", title: "Mark as Unread", category: .mailbox, defaultBinding: "shift+u",
        scope: .conversationList)
    public static let toggleStar = CommandDescriptor(
        id: "mailbox.toggleStar", title: "Star / Unstar", category: .mailbox, defaultBinding: "s",
        scope: .conversationList, keywords: ["flag", "favorite"])
    public static let moveTo = CommandDescriptor(
        id: "mailbox.moveTo", title: "Move to…", category: .mailbox, defaultBinding: "v", scope: .conversationList,
        keywords: ["folder"])
    public static let label = CommandDescriptor(
        id: "mailbox.label", title: "Label…", category: .mailbox, defaultBinding: "l", scope: .conversationList,
        keywords: ["tag", "category"])
    public static let moveToInbox = CommandDescriptor(
        id: "mailbox.moveToInbox", title: "Move to Inbox", category: .mailbox, defaultBinding: "shift+m",
        scope: .conversationList, keywords: ["restore", "unarchive"])
    public static let markSpam = CommandDescriptor(
        id: "mailbox.spam", title: "Mark as Spam", category: .mailbox, defaultBinding: "!", scope: .conversationList,
        keywords: ["junk"])
    public static let selectAll = CommandDescriptor(
        id: "mailbox.selectAll", title: "Select All", category: .mailbox, defaultBinding: "cmd+a",
        scope: .conversationList)
    public static let toggleSelection = CommandDescriptor(
        id: "mailbox.toggleSelection", title: "Select Conversation", category: .mailbox, defaultBinding: "x",
        scope: .conversationList)

    // Compose
    public static let compose = CommandDescriptor(
        id: "compose.new", title: "Compose", category: .compose, defaultBinding: "c", keywords: ["new message", "write"])
    public static let reply = CommandDescriptor(
        id: "compose.reply", title: "Reply", category: .compose, defaultBinding: "r", scope: .reader)
    public static let replyAll = CommandDescriptor(
        id: "compose.replyAll", title: "Reply All", category: .compose, defaultBinding: "a", scope: .reader)
    public static let forward = CommandDescriptor(
        id: "compose.forward", title: "Forward", category: .compose, defaultBinding: "f", scope: .reader)
    public static let send = CommandDescriptor(
        id: "compose.send", title: "Send", category: .compose, defaultBinding: "cmd+return", scope: .composer)
    public static let discardDraft = CommandDescriptor(
        id: "compose.discard", title: "Discard Draft", category: .compose, defaultBinding: "cmd+shift+delete",
        scope: .composer)

    // Search & view
    public static let search = CommandDescriptor(
        id: "search.focus", title: "Search", category: .search, defaultBinding: "/", keywords: ["find"])
    public static let toggleSidebar = CommandDescriptor(
        id: "view.toggleSidebar", title: "Toggle Sidebar", category: .view, defaultBinding: "ctrl+cmd+s")
    public static let focusedReading = CommandDescriptor(
        id: "view.focusedReading", title: "Focused Reading", category: .view, defaultBinding: "ctrl+cmd+f",
        keywords: ["full screen", "zen"])

    public static let all: [CommandDescriptor] = [
        commandPalette, undo, preferences, keyboardShortcuts,
        goToInbox, goToStarred, goToSent, goToDrafts, goToArchive,
        nextConversation, previousConversation, openConversation, backToList, switchAccount,
        archive, trash, markRead, markUnread, toggleStar, moveTo, label, moveToInbox, markSpam,
        selectAll, toggleSelection,
        compose, reply, replyAll, forward, send, discardDraft,
        search, toggleSidebar, focusedReading,
    ]
}
