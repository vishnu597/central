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
    /// Discarded by the user, kept only until its server draft is deleted.
    case discarded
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
    /// What the composer needs to resume the draft (reply/forward context). `nil` = new message.
    public var context: DraftContext?
    /// Server copy of the draft (Gmail `users.drafts` / Graph Drafts folder). `nil` for records
    /// written before server drafts existed; treated as "never uploaded".
    public var serverDraft: ServerDraftSync?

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
        self.context = nil
        self.serverDraft = nil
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
        context = other.context
    }

    public static func makeMessageID(domain: String?) -> String {
        "<\(UUID().uuidString.lowercased())@\(domain ?? "central.local")>"
    }
}

extension OutgoingMessage {
    /// The header the *server draft* carries. Deliberately different from `messageIDHeader`
    /// (the send idempotency key), so a sent message and a not-yet-deleted draft never share
    /// a Message-ID, and `findSentMessage` can never mistake the draft for the sent copy.
    public var draftMessageIDHeader: String {
        if let header = serverDraft?.header { return header }
        let inner = messageIDHeader.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        return "<draft.\(inner)>"
    }

    /// The payload for `MailProvider.saveDraft`: the draft's content under its draft header.
    public var draftRequest: SendRequest {
        var request = sendRequest
        request.messageIDHeader = draftMessageIDHeader
        return request
    }

    /// Edited since the server last received it (or never uploaded).
    public var hasUnsyncedEdits: Bool { revision > (serverDraft?.syncedRevision ?? -1) }

    /// The provider-neutral payload for `MailProvider.send`.
    public var sendRequest: SendRequest {
        SendRequest(
            accountID: accountID, messageIDHeader: messageIDHeader, from: from, to: to, cc: cc, bcc: bcc,
            subject: subject, body: body, attachments: attachments, inReplyTo: inReplyTo,
            references: references, conversationID: conversationID)
    }
}

/// How a draft was started, so a resumed draft reopens as the same kind of message.
public struct DraftContext: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable { case new, reply, replyAll, forward }
    public var kind: Kind
    /// The conversation replied to or forwarded.
    public var source: ConversationID?

    public init(kind: Kind, source: ConversationID? = nil) {
        self.kind = kind
        self.source = source
    }
}

/// Where a draft's server copy stands.
public enum DraftSyncStatus: String, Codable, Sendable, Hashable {
    /// Local edits are waiting to be uploaded (debounced; also while offline or retrying).
    case pending
    /// An upload is in flight.
    case syncing
    /// The server has the latest revision.
    case synced
    /// The server rejected the draft (or the account doesn't support server drafts). The
    /// local copy is intact; the next edit tries again.
    case failed
}

/// Bookkeeping for the server copy of one draft. Content lives in the `OutgoingMessage`;
/// only the latest revision is ever uploaded (older unsent revisions are simply superseded).
public struct ServerDraftSync: Codable, Sendable, Hashable {
    /// The server draft, once created. Every later upload updates it in place.
    public var ref: RemoteDraftRef?
    /// The Message-ID / correlation header the server draft is created with. A detached
    /// draft (see `Outbox.reconcileServerDrafts`) gets a new one, so recovery after an
    /// ambiguous create can never land on somebody else's copy.
    public var header: String?
    /// The local `revision` the server has; `-1` before the first upload.
    public var syncedRevision: Int
    public var status: DraftSyncStatus
    /// A create was sent and its outcome is unknown (crash, timeout, 5xx). Before creating
    /// again, look the draft up by `draftMessageIDHeader` so a retry never duplicates it.
    public var createMayHaveSucceeded: Bool
    /// Versions this Mac produced or adopted, newest last. A listing showing one of these is
    /// not a change made elsewhere (it may just predate our latest upload).
    public var knownVersions: [String]
    /// When the server last confirmed our revision (used to ignore listings taken earlier).
    public var syncedAt: Date?
    public var nextAttemptAt: Date?
    public var attempts: Int
    public var lastError: String?

    public init(ref: RemoteDraftRef? = nil, header: String? = nil, domain: String? = nil, syncedRevision: Int = -1,
                status: DraftSyncStatus = .pending, nextAttemptAt: Date? = nil) {
        self.ref = ref
        self.header = header ?? "<draft.\(UUID().uuidString.lowercased())@\(domain ?? "central.local")>"
        self.syncedRevision = syncedRevision
        self.status = status
        self.createMayHaveSucceeded = false
        self.knownVersions = ref.map { [$0.version] } ?? []
        self.syncedAt = nil
        self.nextAttemptAt = nextAttemptAt
        self.attempts = 0
        self.lastError = nil
    }

    /// Something may exist on the server that a delete has to clean up.
    public var mayExistOnServer: Bool { ref != nil || createMayHaveSucceeded }

    mutating func remember(_ version: String) {
        knownVersions.removeAll { $0 == version }
        knownVersions.append(version)
        if knownVersions.count > 8 { knownVersions.removeFirst(knownVersions.count - 8) }
    }
}
