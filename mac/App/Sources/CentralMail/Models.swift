import Foundation

// MARK: - Accounts & mailboxes

public enum Provider: String, Sendable, Codable, Hashable, CaseIterable {
    case gmail
    case outlook

    public var displayName: String {
        switch self {
        case .gmail: "Gmail"
        case .outlook: "Outlook"
        }
    }
}

public struct AccountID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public var description: String { raw }
}

public struct Account: Identifiable, Hashable, Sendable {
    public let id: AccountID
    public var provider: Provider
    public var displayName: String
    public var email: String
    /// Index into the label hue palette; identifies the account in the unified inbox.
    public var hue: Int

    public init(id: AccountID, provider: Provider, displayName: String, email: String, hue: Int) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.email = email
        self.hue = hue
    }
}

/// What a mailbox *is*, independent of what the provider calls it.
/// Gmail "Sent Mail" and Outlook "Sent Items" are both `.sent`.
public enum MailboxRole: String, Sendable, Hashable, Codable {
    case inbox, starred, snoozed, important, sent, drafts, archive, spam, trash
    /// Gmail user label (many-per-conversation).
    case label
    /// Outlook user folder (one-per-message).
    case folder
}

public struct Mailbox: Identifiable, Hashable, Sendable {
    /// Unique within its account.
    public let id: String
    public var accountID: AccountID
    /// The provider's own name — "All Mail", "Deleted Items", "Junk Email".
    public var name: String
    public var role: MailboxRole
    public var unreadCount: Int
    public var hue: Int?
    /// For nested Outlook folders / Gmail "Parent/Child" labels.
    public var depth: Int

    public init(id: String, accountID: AccountID, name: String, role: MailboxRole, unreadCount: Int = 0, hue: Int? = nil, depth: Int = 0) {
        self.id = id
        self.accountID = accountID
        self.name = name
        self.role = role
        self.unreadCount = unreadCount
        self.hue = hue
        self.depth = depth
    }

    public var isUserDefined: Bool { role == .label || role == .folder }
}

/// The list the user is looking at.
public enum MailboxScope: Hashable, Sendable {
    /// A role across every account (Unified Inbox, Unified Starred …).
    case unified(MailboxRole)
    /// One mailbox of one account.
    case mailbox(AccountID, String)
}

// MARK: - Conversations

public struct ConversationID: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let raw: Int
    public init(_ raw: Int) { self.raw = raw }
    public static func < (a: Self, b: Self) -> Bool { a.raw < b.raw }
    public var description: String { "c\(raw)" }
}

public struct Person: Hashable, Sendable, Codable {
    public var name: String
    public var email: String
    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }
    public var displayName: String { name.isEmpty ? email : name }
    public var firstName: String { String(displayName.split(separator: " ").first ?? Substring(displayName)) }
}

/// What the conversation list needs, and nothing more. Kept small so 100k of
/// them can live in memory and diff cheaply.
public struct ConversationSummary: Identifiable, Hashable, Sendable {
    public let id: ConversationID
    public var accountID: AccountID
    public var subject: String
    public var snippet: String
    /// Most recent sender first.
    public var participants: [Person]
    public var date: Date
    public var messageCount: Int
    public var isUnread: Bool
    public var isStarred: Bool
    public var hasAttachments: Bool
    /// Mailbox ids within the account (labels for Gmail; one folder for Outlook).
    public var mailboxIDs: Set<String>
    /// User labels to show as pills (subset of `mailboxIDs`).
    public var labelIDs: [String]
    /// The conversation includes a message the user sent.
    public var userReplied: Bool

    public init(id: ConversationID, accountID: AccountID, subject: String, snippet: String, participants: [Person], date: Date,
                messageCount: Int, isUnread: Bool, isStarred: Bool, hasAttachments: Bool, mailboxIDs: Set<String>,
                labelIDs: [String], userReplied: Bool) {
        self.id = id
        self.accountID = accountID
        self.subject = subject
        self.snippet = snippet
        self.participants = participants
        self.date = date
        self.messageCount = messageCount
        self.isUnread = isUnread
        self.isStarred = isStarred
        self.hasAttachments = hasAttachments
        self.mailboxIDs = mailboxIDs
        self.labelIDs = labelIDs
        self.userReplied = userReplied
    }

    public var sender: Person { participants.first ?? Person(name: "Unknown", email: "") }
}

public struct AttachmentID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public var description: String { raw }
}

public struct Attachment: Identifiable, Hashable, Sendable {
    public let id: AttachmentID
    public var filename: String
    public var byteCount: Int
    public var mimeType: String
    public init(id: AttachmentID, filename: String, byteCount: Int, mimeType: String) {
        self.id = id
        self.filename = filename
        self.byteCount = byteCount
        self.mimeType = mimeType
    }
}

public struct MessageID: Hashable, Sendable, Codable {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
}

public struct Message: Identifiable, Hashable, Sendable {
    public let id: MessageID
    public var from: Person
    public var to: [Person]
    public var cc: [Person]
    public var date: Date
    /// Untrusted HTML. Must be rendered with scripts disabled and remote
    /// resources blocked until the user opts in.
    public var html: String
    /// Plain-text preview for collapsed messages and accessibility.
    public var preview: String
    public var attachments: [Attachment]
    /// Message references remote (tracking-capable) resources.
    public var hasRemoteContent: Bool
    /// Layout-heavy marketing HTML that brings its own colours.
    public var isDesigned: Bool
    public var isFromUser: Bool

    public init(id: MessageID, from: Person, to: [Person], cc: [Person], date: Date, html: String, preview: String,
                attachments: [Attachment], hasRemoteContent: Bool, isDesigned: Bool, isFromUser: Bool) {
        self.id = id
        self.from = from
        self.to = to
        self.cc = cc
        self.date = date
        self.html = html
        self.preview = preview
        self.attachments = attachments
        self.hasRemoteContent = hasRemoteContent
        self.isDesigned = isDesigned
        self.isFromUser = isFromUser
    }
}

public struct ConversationDetail: Identifiable, Sendable, Hashable {
    public var summary: ConversationSummary
    public var messages: [Message]
    public var id: ConversationID { summary.id }
    public init(summary: ConversationSummary, messages: [Message]) {
        self.summary = summary
        self.messages = messages
    }
}

// MARK: - Operations

public struct OperationID: Hashable, Sendable, CustomStringConvertible {
    public let raw: UUID
    public init(_ raw: UUID = UUID()) { self.raw = raw }
    public var description: String { raw.uuidString.prefix(8).lowercased() }
}

/// A mailbox change. Applied to the local store immediately, then sent to the
/// provider through a durable queue.
public enum MailAction: Sendable, Hashable {
    case archive
    case unarchive
    case trash
    case restore
    case setStarred(Bool)
    case setUnread(Bool)
    case move(toMailbox: String)
    case addLabel(String)
    case removeLabel(String)
    case markSpam

    /// The action that undoes this one.
    public var inverse: MailAction? {
        switch self {
        case .archive: .unarchive
        case .unarchive: .archive
        case .trash: .restore
        case .restore: .trash
        case .setStarred(let v): .setStarred(!v)
        case .setUnread(let v): .setUnread(!v)
        case .addLabel(let l): .removeLabel(l)
        case .removeLabel(let l): .addLabel(l)
        case .move, .markSpam: nil
        }
    }
}

public struct MailOperation: Sendable, Hashable, Identifiable {
    public let id: OperationID
    public var action: MailAction
    public var conversationIDs: [ConversationID]
    public init(id: OperationID = OperationID(), action: MailAction, conversationIDs: [ConversationID]) {
        self.id = id
        self.action = action
        self.conversationIDs = conversationIDs
    }
}

public enum OperationState: Sendable, Hashable {
    /// Committed locally; in flight to the provider.
    case pending
    /// Committed locally; offline, will be sent on reconnect.
    case queued
    case completed
    /// Provider rejected it; the local store has been rolled back.
    case failed(reason: String)
}

// MARK: - Drafts & sending

public struct DraftID: Hashable, Sendable, Codable {
    public let raw: UUID
    public init(_ raw: UUID = UUID()) { self.raw = raw }
}

public enum ComposeMode: Sendable, Hashable {
    case new
    case reply(ConversationID)
    case replyAll(ConversationID)
    case forward(ConversationID)
}

public struct DraftAttachment: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var filename: String
    public var byteCount: Int
    public var fileURL: URL?
    public init(id: UUID = UUID(), filename: String, byteCount: Int, fileURL: URL?) {
        self.id = id
        self.filename = filename
        self.byteCount = byteCount
        self.fileURL = fileURL
    }
}

public struct Draft: Identifiable, Hashable, Sendable {
    public let id: DraftID
    public var mode: ComposeMode
    public var fromAccountID: AccountID
    public var to: [String]
    public var cc: [String]
    public var subject: String
    public var body: String
    public var attachments: [DraftAttachment]

    public init(id: DraftID = DraftID(), mode: ComposeMode, fromAccountID: AccountID, to: [String] = [], cc: [String] = [],
                subject: String = "", body: String = "", attachments: [DraftAttachment] = []) {
        self.id = id
        self.mode = mode
        self.fromAccountID = fromAccountID
        self.to = to
        self.cc = cc
        self.subject = subject
        self.body = body
        self.attachments = attachments
    }

    public var isEmpty: Bool { to.isEmpty && cc.isEmpty && subject.isEmpty && body.isEmpty && attachments.isEmpty }
}

public enum SendState: Sendable, Hashable {
    /// Within the undo-send window; nothing has left the Mac.
    case scheduled(until: Date)
    case sending
    /// Offline; will send on reconnect.
    case queued
    case sent
    case failed(reason: String)
}

public struct OutboxItem: Identifiable, Hashable, Sendable {
    public var draft: Draft
    public var state: SendState
    public var id: DraftID { draft.id }
    public init(draft: Draft, state: SendState) {
        self.draft = draft
        self.state = state
    }
}

// MARK: - Sync

public struct SyncProgress: Sendable, Hashable {
    public var accountID: AccountID
    public var indexed: Int
    public var total: Int
    public init(accountID: AccountID, indexed: Int, total: Int) {
        self.accountID = accountID
        self.indexed = indexed
        self.total = total
    }
    public var fraction: Double { total == 0 ? 1 : Double(indexed) / Double(total) }
    public var isComplete: Bool { indexed >= total }
}

public enum AttachmentDownload: Sendable, Hashable {
    case notDownloaded
    case downloading(Double)
    case downloaded(URL)
    case failed(String)
}
