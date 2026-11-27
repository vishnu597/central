import Foundation

public struct EmailAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    public var address: String
    public var name: String?

    public init(_ address: String, name: String? = nil) {
        self.address = address
        self.name = name
    }

    public var domain: String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let domain = address[address.index(after: at)...]
        return domain.isEmpty ? nil : String(domain)
    }

    public var description: String {
        if let name, !name.isEmpty { return "\(name) <\(address)>" }
        return address
    }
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

/// Outgoing message state machine.
///
/// ```
///   draft ──send(delay)──▶ queued ──(sendAt reached, online)──▶ sending ──▶ sent
///     ▲                     │  ▲                                  │
///     └──── undo send ──────┘  └──── transient / offline / ───────┤
///     ▲                                ambiguous (verify first)   │
///     └──── edit ─── failed ◀──── permanent / attempts exhausted ─┘
/// ```
/// `sending` is persisted *before* the network call. Finding a message in `sending`
/// at launch means the app died mid-send, so it is re-queued with
/// `requiresVerification`, and the provider is asked whether a message with this
/// Message-ID already exists before anything is re-sent.
public enum OutgoingStatus: String, Codable, Sendable, Hashable {
    case draft
    case queued
    case sending
    case sent
    case failed
}

public struct OutgoingMessage: Identifiable, Codable, Sendable, Hashable {
    public var id: OutgoingMessageID
    public var accountID: AccountID
    /// RFC 5322 Message-ID, generated once per draft and reused on every attempt.
    /// It is the idempotency key the provider uses to dedupe and the outbox uses to
    /// check whether an ambiguous send already went out.
    public var messageIDHeader: String
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var body: MessageBody
    public var attachments: [OutgoingAttachment]
    /// Threading headers for replies/forwards.
    public var inReplyTo: String?
    public var references: [String]
    public var conversationID: ConversationID?

    public var status: OutgoingStatus
    /// Incremented on every draft save; lets the composer detect stale writes.
    public var revision: Int
    public var createdAt: Date
    public var updatedAt: Date
    /// When a queued message becomes eligible to send (end of the undo-send window).
    public var sendAt: Date?
    public var nextAttemptAt: Date?
    public var attempts: Int
    /// The previous attempt may have reached the provider; look it up before re-sending.
    public var requiresVerification: Bool
    public var lastError: String?
    public var failureReason: String?
    public var receipt: SentMessageReceipt?

    public init(
        id: OutgoingMessageID = OutgoingMessageID(),
        accountID: AccountID,
        messageIDHeader: String? = nil,
        from: EmailAddress,
        to: [EmailAddress] = [],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        subject: String = "",
        body: MessageBody = MessageBody(plainText: ""),
        attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil,
        references: [String] = [],
        conversationID: ConversationID? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.accountID = accountID
        self.messageIDHeader = messageIDHeader ?? Self.makeMessageID(domain: from.domain)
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
        self.status = .draft
        self.revision = 0
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.sendAt = nil
        self.nextAttemptAt = nil
        self.attempts = 0
        self.requiresVerification = false
        self.lastError = nil
        self.failureReason = nil
        self.receipt = nil
    }

    public var allRecipients: [EmailAddress] { to + cc + bcc }

    /// Content fields the composer may edit; status/bookkeeping is owned by the outbox.
    public mutating func updateContent(from other: OutgoingMessage) {
        from = other.from
        to = other.to
        cc = other.cc
        bcc = other.bcc
        subject = other.subject
        body = other.body
        attachments = other.attachments
        inReplyTo = other.inReplyTo
        references = other.references
        conversationID = other.conversationID
    }

    public static func makeMessageID(domain: String?) -> String {
        "<\(UUID().uuidString.lowercased())@\(domain ?? "central.local")>"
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
