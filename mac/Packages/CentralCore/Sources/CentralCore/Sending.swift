import Foundation

/// A message for a provider to send. Built from a draft by the outbox; providers turn it
/// into RFC 5322 (Gmail) or a Graph `sendMail` payload (Outlook).
public struct SendRequest: Hashable, Codable, Sendable {
    public var accountID: AccountID
    /// RFC 5322 Message-ID, generated once per draft and reused on every attempt. Gmail
    /// sends it verbatim; Outlook carries it as the correlation id so a lost response can
    /// be reconciled with `findSentMessage`.
    public var messageIDHeader: String
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var body: MessageBody
    public var attachments: [OutgoingAttachment]
    public var inReplyTo: String?
    public var references: [String]
    /// The provider thread to file the message into (Gmail threadId, Graph conversationId).
    public var conversationID: ConversationID?

    public init(
        accountID: AccountID, messageIDHeader: String, from: EmailAddress, to: [EmailAddress] = [],
        cc: [EmailAddress] = [], bcc: [EmailAddress] = [], subject: String = "",
        body: MessageBody = MessageBody(plainText: ""), attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil, references: [String] = [], conversationID: ConversationID? = nil
    ) {
        self.accountID = accountID
        self.messageIDHeader = messageIDHeader
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
        self.conversationID = conversationID
    }

    public var allRecipients: [EmailAddress] { to + cc + bcc }
}


/// An attachment staged on disk by the composer (copied into the app container so the
/// outbox never depends on the user's original file still existing).
public struct OutgoingAttachment: Hashable, Codable, Sendable, Identifiable {
    public var id: UUID
    public var filename: String
    public var mimeType: String
    public var fileURL: URL
    public var byteCount: Int64

    public init(id: UUID = UUID(), filename: String, mimeType: String, fileURL: URL, byteCount: Int64) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.fileURL = fileURL
        self.byteCount = byteCount
    }
}

public struct MessageBody: Hashable, Codable, Sendable {
    public var plainText: String
    public var html: String?

    public init(plainText: String, html: String? = nil) {
        self.plainText = plainText
        self.html = html
    }
}

/// What the provider returns once a message is accepted.
public struct SentMessageReceipt: Hashable, Codable, Sendable {
    public var remoteMessageID: String
    public var conversationID: ConversationID?
    public var sentAt: Date?

    public init(remoteMessageID: String, conversationID: ConversationID? = nil, sentAt: Date? = nil) {
        self.remoteMessageID = remoteMessageID
        self.conversationID = conversationID
        self.sentAt = sentAt
    }
}
