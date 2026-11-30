import CentralCore
import Foundation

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
    /// The time the user chose with "Send later", or `nil` for an ordinary send. Optional so
    /// messages persisted before scheduled send existed still decode.
    public var scheduledSendAt: Date?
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
        self.scheduledSendAt = nil
        self.nextAttemptAt = nil
        self.attempts = 0
        self.requiresVerification = false
        self.lastError = nil
        self.failureReason = nil
        self.receipt = nil
    }

    public var allRecipients: [EmailAddress] { to + cc + bcc }

    /// Waiting in the outbox for a time the user chose ("Send later").
    public var isScheduled: Bool { status == .queued && scheduledSendAt != nil }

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

extension OutgoingMessage {
    /// The provider-neutral payload for `MailProvider.send`.
    public var sendRequest: SendRequest {
        SendRequest(
            accountID: accountID, messageIDHeader: messageIDHeader, from: from, to: to, cc: cc, bcc: bcc,
            subject: subject, body: body, attachments: attachments, inReplyTo: inReplyTo,
            references: references, conversationID: conversationID)
    }
}
