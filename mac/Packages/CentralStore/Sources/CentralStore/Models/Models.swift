import CentralCore
import Foundation
import GRDB

// MARK: - Shared record conventions

/// All Central records store dates as Unix timestamps (REAL) so range filters and
/// recency ranking can be computed in SQL cheaply.
public protocol CentralRecord: Codable, Sendable, FetchableRecord, MutablePersistableRecord {}

extension CentralRecord {
    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy { .timeIntervalSince1970 }
    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy { .timeIntervalSince1970 }
}

public typealias FolderRowID = Int64
public typealias ConversationRowID = Int64
public typealias MessageRowID = Int64
public typealias AttachmentRowID = Int64
public typealias DraftRowID = Int64

// MARK: - Shared types (CentralCore) as database values

extension AccountID: @retroactive DatabaseValueConvertible {}
extension ProviderKind: @retroactive DatabaseValueConvertible {}
extension FolderKind: @retroactive DatabaseValueConvertible {}
extension FolderRole: @retroactive DatabaseValueConvertible {}
extension SyncCursorKind: @retroactive DatabaseValueConvertible {}

extension EmailAddress {
    /// Text that goes into the full-text index: display name and address.
    var searchText: String {
        [name, address].compactMap { $0 }.joined(separator: " ")
    }
}

// MARK: - Account

extension Account: CentralRecord, @retroactive FetchableRecord, @retroactive MutablePersistableRecord,
    @retroactive EncodableRecord, @retroactive TableRecord {
    public static var databaseTableName: String { "account" }
}

// MARK: - Folder / Label

public struct Folder: CentralRecord, Hashable, Identifiable {
    public static let databaseTableName = "folder"

    public var id: FolderRowID?
    public var accountId: AccountID
    /// Gmail label id (e.g. `INBOX`, `Label_12`) or Graph folder id.
    public var providerId: String
    public var name: String
    public var kind: FolderKind
    public var role: FolderRole?
    /// System labels/well-known folders vs. user-created ones.
    public var isSystem: Bool
    public var parentId: FolderRowID?

    public init(
        id: FolderRowID? = nil, accountId: AccountID, providerId: String, name: String,
        kind: FolderKind, role: FolderRole? = nil, isSystem: Bool = false, parentId: FolderRowID? = nil
    ) {
        self.id = id
        self.accountId = accountId
        self.providerId = providerId
        self.name = name
        self.kind = kind
        self.role = role
        self.isSystem = isSystem
        self.parentId = parentId
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

// MARK: - Conversation

/// A Gmail thread or an Outlook conversation. Aggregates are derived from member
/// messages by the store on every write; never edit them directly.
public struct Conversation: CentralRecord, Hashable, Identifiable {
    public static let databaseTableName = "conversation"

    public var id: ConversationRowID?
    public var accountId: AccountID
    public var providerThreadId: String
    public var subject: String
    public var snippet: String
    public var firstMessageDate: Date
    public var lastMessageDate: Date
    public var messageCount: Int
    public var unreadCount: Int
    public var hasAttachments: Bool
    public var isStarred: Bool
    public var isFlagged: Bool
    /// Distinct senders in order of first appearance (capped).
    public var participants: [EmailAddress]
    public var lastSender: EmailAddress?
    // Deterministic reply-status inputs (see `ReplyStatus`). Drafts are ignored.
    public var lastMessageIsFromMe: Bool
    public var lastInboundDate: Date?
    public var lastOutboundDate: Date?

    public var isUnread: Bool { unreadCount > 0 }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

// MARK: - Message

public struct Message: CentralRecord, Hashable, Identifiable {
    public static let databaseTableName = "message"

    public var id: MessageRowID?
    public var accountId: AccountID
    public var conversationId: ConversationRowID
    public var providerMessageId: String
    public var providerThreadId: String
    /// RFC 822 `Message-ID` header.
    public var rfc822MessageId: String?
    public var inReplyTo: String?
    public var references: [String]
    public var fromName: String?
    public var fromAddress: String?
    public var toRecipients: [EmailAddress]
    public var ccRecipients: [EmailAddress]
    public var bccRecipients: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var subject: String
    public var snippet: String
    /// Plain-text body (nil until the body has been fetched).
    public var bodyText: String?
    /// Relative path (under the store root) of the sanitized HTML body on disk.
    public var sanitizedHTMLPath: String?
    /// Provider internal date (Gmail `internalDate`, Graph `receivedDateTime`).
    public var internalDate: Date
    public var isRead: Bool
    public var isStarred: Bool
    public var isFlagged: Bool
    public var isDraft: Bool
    /// Sender is one of the account's own addresses. Computed by the store.
    public var isFromMe: Bool
    public var hasAttachments: Bool
    public var sizeBytes: Int?
    public var headers: [MessageHeader]

    public var from: EmailAddress? {
        fromAddress.map { EmailAddress(name: fromName, address: $0) }
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

// MARK: - Attachment

public enum AttachmentDownloadState: String, Codable, Sendable, DatabaseValueConvertible {
    case notDownloaded, downloading, downloaded, failed
}

public struct Attachment: CentralRecord, Hashable, Identifiable {
    public static let databaseTableName = "attachment"

    public var id: AttachmentRowID?
    public var accountId: AccountID
    public var messageId: MessageRowID
    public var providerAttachmentId: String
    public var filename: String
    public var mimeType: String
    public var sizeBytes: Int
    public var contentId: String?
    public var isInline: Bool
    public var downloadState: AttachmentDownloadState
    /// Relative path (under the store root) of the cached content.
    public var localPath: String?
    public var downloadedAt: Date?
    public var lastError: String?

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

// MARK: - Draft

public enum DraftKind: String, Codable, Sendable, DatabaseValueConvertible {
    case new, reply, replyAll, forward
}

public enum DraftSendState: String, Codable, Sendable, DatabaseValueConvertible {
    /// Being edited; not queued.
    case editing
    /// Queued for sending (possibly offline).
    case queued
    case sending
    case sent
    case failed
}

public struct DraftAttachment: Codable, Sendable, Hashable {
    public var filename: String
    public var mimeType: String
    /// Absolute file URL of the local file to attach.
    public var fileURL: URL
    public init(filename: String, mimeType: String, fileURL: URL) {
        self.filename = filename
        self.mimeType = mimeType
        self.fileURL = fileURL
    }
}

public struct Draft: CentralRecord, Hashable, Identifiable {
    public static let databaseTableName = "draft"

    public var id: DraftRowID?
    public var accountId: AccountID
    public var kind: DraftKind
    public var conversationId: ConversationRowID?
    public var replyToMessageId: MessageRowID?
    public var providerDraftId: String?
    /// Stable idempotency key for the send; reuse it on retries so a send is never duplicated.
    public var clientSendId: String
    public var toRecipients: [EmailAddress]
    public var ccRecipients: [EmailAddress]
    public var bccRecipients: [EmailAddress]
    public var subject: String
    public var bodyText: String
    public var bodyHTML: String?
    public var attachments: [DraftAttachment]
    public var sendState: DraftSendState
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: DraftRowID? = nil, accountId: AccountID, kind: DraftKind = .new,
        conversationId: ConversationRowID? = nil, replyToMessageId: MessageRowID? = nil,
        providerDraftId: String? = nil, clientSendId: String = UUID().uuidString,
        toRecipients: [EmailAddress] = [], ccRecipients: [EmailAddress] = [],
        bccRecipients: [EmailAddress] = [], subject: String = "", bodyText: String = "",
        bodyHTML: String? = nil, attachments: [DraftAttachment] = [],
        sendState: DraftSendState = .editing, lastError: String? = nil,
        createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id
        self.accountId = accountId
        self.kind = kind
        self.conversationId = conversationId
        self.replyToMessageId = replyToMessageId
        self.providerDraftId = providerDraftId
        self.clientSendId = clientSendId
        self.toRecipients = toRecipients
        self.ccRecipients = ccRecipients
        self.bccRecipients = bccRecipients
        self.subject = subject
        self.bodyText = bodyText
        self.bodyHTML = bodyHTML
        self.attachments = attachments
        self.sendState = sendState
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

// MARK: - Sync state

public struct SyncState: CentralRecord, Hashable {
    public static let databaseTableName = "syncState"

    public var accountId: AccountID
    /// Empty string for account-wide cursors (Gmail); folder provider id for per-folder cursors (Graph).
    public var scope: String
    public var kind: SyncCursorKind
    public var cursor: String
    public var updatedAt: Date
    public var lastFullSyncAt: Date?

    public init(accountId: AccountID, scope: String = "", kind: SyncCursorKind, cursor: String,
                updatedAt: Date = Date(), lastFullSyncAt: Date? = nil) {
        self.accountId = accountId
        self.scope = scope
        self.kind = kind
        self.cursor = cursor
        self.updatedAt = updatedAt
        self.lastFullSyncAt = lastFullSyncAt
    }
}
