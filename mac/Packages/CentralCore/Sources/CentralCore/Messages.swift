import Foundation

/// Provider-agnostic message payload. Providers map Gmail / Graph payloads into this shape
/// and CentralStore ingests it (`upsertMessages`).
public struct RemoteMessage: Sendable, Hashable {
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
    /// Untrusted provider HTML. Must be sanitized before it is stored or rendered.
    public var bodyHTML: String?
    public var internalDate: Date
    public var isRead: Bool
    public var isStarred: Bool
    public var isFlagged: Bool
    public var isDraft: Bool
    /// Gmail label ids / Graph parent folder id. Unknown ids create placeholder folders.
    public var folderProviderIds: [String]
    public var attachments: [RemoteAttachment]
    public var sizeBytes: Int?
    public var headers: [MessageHeader]

    public init(
        providerMessageId: String, providerThreadId: String, rfc822MessageId: String? = nil,
        inReplyTo: String? = nil, references: [String] = [], from: EmailAddress? = nil,
        to: [EmailAddress] = [], cc: [EmailAddress] = [], bcc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [], subject: String = "", snippet: String = "",
        bodyText: String? = nil, bodyHTML: String? = nil, internalDate: Date, isRead: Bool = false,
        isStarred: Bool = false, isFlagged: Bool = false, isDraft: Bool = false,
        folderProviderIds: [String] = [], attachments: [RemoteAttachment] = [], sizeBytes: Int? = nil,
        headers: [MessageHeader] = []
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
        self.bodyHTML = bodyHTML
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

public struct RemoteAttachment: Sendable, Hashable {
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
