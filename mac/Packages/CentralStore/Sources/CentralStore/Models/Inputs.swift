import Foundation

/// Provider-agnostic message payload handed to `CentralStore.upsertMessages`.
/// Sync engines map Gmail / Graph payloads into this shape.
public struct NewMessage: Sendable, Hashable {
    public var providerMessageId: String
    public var providerThreadId: String
    public var rfc822MessageId: String?
    public var inReplyTo: String?
    public var references: [String]
    public var from: EmailAddress?
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var subject: String
    public var snippet: String
    /// Plain-text body. `nil` keeps whatever body is already stored (metadata-only sync).
    public var bodyText: String?
    public var internalDate: Date
    public var isRead: Bool
    public var isStarred: Bool
    public var isFlagged: Bool
    public var isDraft: Bool
    /// Gmail label ids / Graph parent folder id. Unknown ids create placeholder folders.
    public var folderProviderIds: [String]
    public var attachments: [NewAttachment]
    public var sizeBytes: Int?
    public var headers: [MessageHeader]

    public init(
        providerMessageId: String, providerThreadId: String, rfc822MessageId: String? = nil,
        inReplyTo: String? = nil, references: [String] = [], from: EmailAddress? = nil,
        to: [EmailAddress] = [], cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [], subject: String = "", snippet: String = "",
        bodyText: String? = nil, internalDate: Date, isRead: Bool = false, isStarred: Bool = false,
        isFlagged: Bool = false, isDraft: Bool = false, folderProviderIds: [String] = [],
        attachments: [NewAttachment] = [], sizeBytes: Int? = nil, headers: [MessageHeader] = []
    ) {
        self.providerMessageId = providerMessageId
        self.providerThreadId = providerThreadId
        self.rfc822MessageId = rfc822MessageId
        self.inReplyTo = inReplyTo
        self.references = references
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.subject = subject
        self.snippet = snippet
        self.bodyText = bodyText
        self.internalDate = internalDate
        self.isRead = isRead
        self.isStarred = isStarred
        self.isFlagged = isFlagged
        self.isDraft = isDraft
        self.folderProviderIds = folderProviderIds
        self.attachments = attachments
        self.sizeBytes = sizeBytes
        self.headers = headers
    }
}

public struct NewAttachment: Sendable, Hashable {
    public var providerAttachmentId: String
    public var filename: String
    public var mimeType: String
    public var sizeBytes: Int
    public var contentId: String?
    public var isInline: Bool

    public init(providerAttachmentId: String, filename: String, mimeType: String = "application/octet-stream",
                sizeBytes: Int = 0, contentId: String? = nil, isInline: Bool = false) {
        self.providerAttachmentId = providerAttachmentId
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.contentId = contentId
        self.isInline = isInline
    }
}

public struct NewFolder: Sendable, Hashable {
    public var providerId: String
    public var name: String
    public var kind: FolderKind
    public var role: FolderRole?
    public var isSystem: Bool
    public var parentProviderId: String?

    public init(providerId: String, name: String, kind: FolderKind, role: FolderRole? = nil,
                isSystem: Bool = false, parentProviderId: String? = nil) {
        self.providerId = providerId
        self.name = name
        self.kind = kind
        self.role = role
        self.isSystem = isSystem
        self.parentProviderId = parentProviderId
    }
}

/// Which conversations a list shows.
public enum MailboxScope: Sendable, Hashable {
    /// A specific folder or label.
    case folder(FolderID)
    /// A well-known role; `account == nil` is the unified view across accounts.
    case role(FolderRole, account: AccountID?)
    /// Everything except trash and spam.
    case allMail(account: AccountID?)
    /// Starred (Gmail) or flagged (Outlook) conversations.
    case starredOrFlagged(account: AccountID?)
}

/// Keyset pagination cursor for conversation lists (exclusive).
public struct ConversationCursor: Sendable, Hashable {
    public var lastMessageDate: Date
    public var conversationId: ConversationID
    public init(lastMessageDate: Date, conversationId: ConversationID) {
        self.lastMessageDate = lastMessageDate
        self.conversationId = conversationId
    }
    public init?(after conversation: Conversation) {
        guard let id = conversation.id else { return nil }
        self.init(lastMessageDate: conversation.lastMessageDate, conversationId: id)
    }
}

public struct FlagChange: Sendable, Hashable {
    public var read: Bool?
    public var starred: Bool?
    public var flagged: Bool?
    public init(read: Bool? = nil, starred: Bool? = nil, flagged: Bool? = nil) {
        self.read = read
        self.starred = starred
        self.flagged = flagged
    }
}

public enum CentralStoreError: Error, Equatable, Sendable {
    case accountNotFound(AccountID)
    case messageNotFound(MessageID)
    case attachmentNotFound(AttachmentID)
    case folderNotFound(FolderID)
    case invalidPath(String)
}
