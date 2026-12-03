@_exported import CentralCore
import Foundation

// MARK: - Accounts & mailboxes

// Accounts, providers and identifiers are CentralCore's shared domain types
// (`Account`, `AccountID`, `ProviderKind`, `ConversationKey`, `EmailAddress`).

extension Account {
    /// Index into the label hue palette; identifies the account in the unified inbox.
    public var hue: Int { sortOrder }
}

/// What a mailbox *is*, independent of what the provider calls it.
/// Gmail "Sent Mail" and Outlook "Sent Items" are both `.sent`.
public enum MailboxRole: String, Sendable, Hashable, Codable {
    case inbox, starred, snoozed, important, sent, drafts, archive, spam, trash
    /// Messages waiting in the outbox for their "Send later" time (local, not a provider folder).
    case scheduled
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

/// A list row is identified by its provider conversation inside its account.
/// (`ConversationKey` comes from CentralCore and is what CentralSync queues actions on.)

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
    public let id: ConversationKey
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
    /// Snoozed: when it comes back to the inbox.
    public var snoozedUntil: Date?

    public init(id: ConversationKey, accountID: AccountID, subject: String, snippet: String, participants: [Person], date: Date,
                messageCount: Int, isUnread: Bool, isStarred: Bool, hasAttachments: Bool, mailboxIDs: Set<String>,
                labelIDs: [String], userReplied: Bool, snoozedUntil: Date? = nil) {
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
        self.snoozedUntil = snoozedUntil
    }

    public var sender: Person { participants.first ?? Person(name: "Unknown", email: "") }
}

public struct AttachmentID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public var description: String { raw }
}

public struct AttachmentSummary: Identifiable, Hashable, Sendable {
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

/// A message as the reader shows it.
public struct MessageDetail: Identifiable, Hashable, Sendable {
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
    public var attachments: [AttachmentSummary]
    /// Message references remote (tracking-capable) resources.
    public var hasRemoteContent: Bool
    /// Layout-heavy marketing HTML that brings its own colours.
    public var isDesigned: Bool
    public var isFromUser: Bool

    public init(id: MessageID, from: Person, to: [Person], cc: [Person], date: Date, html: String, preview: String,
                attachments: [AttachmentSummary], hasRemoteContent: Bool, isDesigned: Bool, isFromUser: Bool) {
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
    public var messages: [MessageDetail]
    public var id: ConversationKey { summary.id }
    public init(summary: ConversationSummary, messages: [MessageDetail]) {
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
    /// Leave the inbox until `until` (archived on the provider), then come back unread.
    case snooze(until: Date)
    /// Back to the inbox now, forgetting the snooze.
    case unsnooze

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
        case .snooze: .unsnooze
        case .move, .markSpam, .unsnooze: nil
        }
    }
}

public struct MailOperation: Sendable, Hashable, Identifiable {
    public let id: OperationID
    public var action: MailAction
    public var conversationIDs: [ConversationKey]
    public init(id: OperationID = OperationID(), action: MailAction, conversationIDs: [ConversationKey]) {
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
    case reply(ConversationKey)
    case replyAll(ConversationKey)
    case forward(ConversationKey)
}

public struct ComposeAttachment: Identifiable, Hashable, Sendable {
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

/// The composer's state. Its `id` doubles as the outbox idempotency key.
public struct ComposeDraft: Identifiable, Hashable, Sendable {
    public let id: DraftID
    public var mode: ComposeMode
    public var fromAccountID: AccountID
    /// The send-as address (a Gmail alias). `nil` sends from the account's primary address.
    public var fromAddress: String?
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String
    public var attachments: [ComposeAttachment]

    public init(id: DraftID = DraftID(), mode: ComposeMode, fromAccountID: AccountID, to: [String] = [], cc: [String] = [],
                bcc: [String] = [], subject: String = "", body: String = "", attachments: [ComposeAttachment] = [],
                fromAddress: String? = nil) {
        self.id = id
        self.mode = mode
        self.fromAccountID = fromAccountID
        self.fromAddress = fromAddress
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachments = attachments
    }

    public var isEmpty: Bool { to.isEmpty && cc.isEmpty && bcc.isEmpty && subject.isEmpty && body.isEmpty && attachments.isEmpty }
}

/// Where a saved draft's copy on the mail server stands. The local copy is always durable
/// first; this only describes the server copy.
public enum DraftSyncState: Sendable, Hashable {
    /// Saved on this Mac; the server copy is waiting to be updated (debounced, offline or retrying).
    case savedLocally
    case syncing
    /// The server has the latest version.
    case synced
    /// The server rejected the draft. It's safe on this Mac and the next edit tries again.
    case failed(reason: String)
}

/// A local draft row in a Drafts list lives under a synthetic conversation id.
extension ConversationKey {
    public static let localDraftPrefix = "local-draft:"

    public static func localDraft(_ id: DraftID, account: AccountID) -> ConversationKey {
        ConversationKey(account: account, conversation: ConversationID(localDraftPrefix + id.raw.uuidString))
    }

    /// The draft behind a synthetic Drafts row, if this is one.
    public var localDraftID: DraftID? {
        let raw = conversation.rawValue
        guard raw.hasPrefix(Self.localDraftPrefix), let uuid = UUID(uuidString: String(raw.dropFirst(Self.localDraftPrefix.count))) else { return nil }
        return DraftID(uuid)
    }
}

public enum SendState: Sendable, Hashable {
    /// Within the undo-send window; nothing has left the Mac.
    case scheduled(until: Date)
    /// "Send later": waiting in the outbox until `at`. Sends only while the Mac is awake and
    /// online with Central running, or at the next launch/wake once due.
    case scheduledLater(at: Date)
    case sending
    /// Offline; will send on reconnect.
    case queued
    case sent
    case failed(reason: String)
}

public struct OutboxItem: Identifiable, Hashable, Sendable {
    public var draft: ComposeDraft
    public var state: SendState
    public var id: DraftID { draft.id }
    public init(draft: ComposeDraft, state: SendState) {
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

/// How much of the mail store the on-device semantic index covers.
public struct SearchIndexProgress: Sendable, Hashable {
    public var indexed: Int
    public var total: Int
    public init(indexed: Int, total: Int) {
        self.indexed = indexed
        self.total = total
    }
    public var fraction: Double { total == 0 ? 1 : min(1, Double(indexed) / Double(total)) }
    public var isComplete: Bool { indexed >= total }
}

public enum AttachmentDownload: Sendable, Hashable {
    case notDownloaded
    case downloading(Double)
    case downloaded(URL)
    case failed(String)
}
