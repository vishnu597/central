import CentralAuth
import CentralCore
import Foundation
import Synchronization

/// Adapts `GmailClient` to Central's provider-neutral `MailProvider` boundary.
///
/// Conversations are Gmail threads (`ConversationID == threadId`). Mailbox locations map
/// onto system labels: inbox = `INBOX`, trash = `TRASH`, spam = `SPAM`, archive = none of
/// them. Every error is mapped onto `MailProviderError` so the operation queue and outbox
/// can choose a recovery.
public struct GmailMailProvider: MailProvider {
    public let client: GmailClient
    /// Threads mutated concurrently by one `apply` call.
    public let mutationConcurrency: Int

    public init(client: GmailClient, mutationConcurrency: Int = 4) {
        self.client = client
        self.mutationConcurrency = max(1, mutationConcurrency)
    }

    public var kind: ProviderKind { .gmail }
    public var accountID: AccountID { client.accountID }

    // MARK: Account & folders

    public func accountProfile() async throws -> ProviderAccountProfile {
        try await mapped { ProviderAccountProfile(emailAddress: try await client.profile().emailAddress) }
    }

    public func folders() async throws -> [RemoteFolder] {
        try await mapped { try await client.labels().compactMap(Self.folder) }
    }

    static func folder(_ label: GmailLabel) -> RemoteFolder? {
        if hiddenLabels.contains(label.id) || label.id.hasPrefix("CATEGORY_") { return nil }
        let system = label.type == "system"
        let role = systemRoles[label.id]
        let name = system ? (systemNames[label.id] ?? label.name.capitalized) : label.name
        return RemoteFolder(providerId: label.id, name: name, kind: .label, role: role, isSystem: system)
    }

    static let systemRoles: [String: FolderRole] = [
        "INBOX": .inbox, "SENT": .sent, "DRAFT": .drafts, "TRASH": .trash, "SPAM": .spam,
        "STARRED": .starred, "IMPORTANT": .important,
    ]
    static let systemNames: [String: String] = [
        "INBOX": "Inbox", "SENT": "Sent", "DRAFT": "Drafts", "TRASH": "Trash", "SPAM": "Spam",
        "STARRED": "Starred", "IMPORTANT": "Important",
    ]
    /// Flags expressed as labels; they are message state, not mailboxes.
    static let hiddenLabels: Set<String> = ["UNREAD", "CHAT"]

    // MARK: Sync

    public func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws {
        let saved = cursors.first { $0.kind == .gmailHistoryId }
            .map { GmailHistoryCursor(accountID: accountID, historyID: $0.value) }
        let phase = Mutex(SyncPhase.initial)
        let client = client
        try await mapped {
            try await client.sync(from: saved) { event in
                switch event {
                case .snapshotStarted:
                    try await receive(.snapshotStarted(scope: ""))
                case .upsert(let messages, let gmailPhase, let processed, let total):
                    let mapped: SyncPhase = switch gmailPhase {
                    case .inbox: .initial
                    case .backfill: .backfill
                    case .incremental: .incremental
                    }
                    phase.withLock { $0 = mapped }
                    var upserts: [RemoteMessage] = []
                    upserts.reserveCapacity(messages.count)
                    for message in messages { upserts.append(try await Self.remoteMessage(message, client: client)) }
                    try await receive(.batch(SyncBatch(phase: mapped, upserts: upserts, processed: processed, estimatedTotal: total)))
                case .deleted(let ids):
                    try await receive(.batch(SyncBatch(phase: phase.withLock { $0 }, deletedMessageIDs: ids)))
                case .snapshotCompleted:
                    try await receive(.snapshotCompleted(scope: ""))
                case .checkpoint(let cursor):
                    try await receive(.batch(SyncBatch(
                        phase: .incremental, cursor: SyncCursor(kind: .gmailHistoryId, value: cursor.historyID))))
                case .historyExpired, .completed:
                    break
                }
            }
        }
    }

    public func message(providerMessageID: String) async throws -> RemoteMessage {
        try await mapped { try await Self.remoteMessage(try await client.getMessage(id: providerMessageID, format: .full), client: client) }
    }

    /// Maps a Gmail `format=full` message onto the provider-neutral shape.
    static func remoteMessage(_ message: GmailMessage, client: GmailClient) async throws -> RemoteMessage {
        let labels = message.labelIDs ?? []
        var parsed = ParsedMail()
        if let payload = message.payload { parsed = try MIMEParser.parse(payload: payload) }
        // Large text bodies can sit behind an attachment id; fetch them so the reader works offline.
        if parsed.plainText == nil, parsed.html == nil {
            for part in parsed.remoteBodyParts {
                let text = part.decode(try await client.attachment(messageID: message.id, attachmentID: part.attachmentID))
                if part.mimeType.lowercased() == "text/html" { parsed.html = (parsed.html ?? "") + text }
                else { parsed.plainText = (parsed.plainText ?? "") + text }
            }
        }
        let header = { (name: String) in parsed.header(name) }
        let attachments = parsed.attachments.compactMap { part -> RemoteAttachment? in
            guard let id = part.remoteAttachmentID ?? part.partID.map({ "part:" + $0 }) else { return nil }
            return RemoteAttachment(
                providerAttachmentId: id, filename: part.filename ?? "attachment", mimeType: part.mimeType,
                sizeBytes: part.size ?? part.data?.count ?? 0, contentId: part.contentID, isInline: part.isInline)
        }
        return RemoteMessage(
            providerMessageId: message.id,
            providerThreadId: message.threadID ?? message.id,
            rfc822MessageId: header("Message-ID")?.trimmingCharacters(in: .whitespaces),
            inReplyTo: header("In-Reply-To")?.trimmingCharacters(in: .whitespaces),
            references: header("References").map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? [],
            from: header("From").flatMap { EmailAddress.parseList($0).first },
            to: header("To").map(EmailAddress.parseList) ?? [],
            cc: header("Cc").map(EmailAddress.parseList) ?? [],
            bcc: header("Bcc").map(EmailAddress.parseList) ?? [],
            replyTo: header("Reply-To").map(EmailAddress.parseList) ?? [],
            subject: header("Subject") ?? "",
            snippet: HTMLEntities.decode(message.snippet ?? ""),
            bodyText: parsed.plainText,
            bodyHTML: parsed.html,
            internalDate: message.receivedAt ?? Date(),
            isRead: !labels.contains("UNREAD"),
            isStarred: labels.contains("STARRED"),
            isDraft: labels.contains("DRAFT"),
            folderProviderIds: labels.filter { !hiddenLabels.contains($0) && !$0.hasPrefix("CATEGORY_") },
            attachments: attachments,
            sizeBytes: message.sizeEstimate,
            headers: parsed.headers)
    }

    // MARK: Mutations

    public func apply(_ action: MailboxAction, to conversations: [ConversationID]) async throws {
        let client = client
        let threadIDs = conversations.map(\.rawValue)
        try await mapped {
            if case .deletePermanently = action {
                // gmail.modify cannot delete permanently; never silently downgrade to trash.
                throw MailProviderError.permanent("Permanent delete isn't supported for Gmail accounts")
            }
            for offset in stride(from: 0, to: threadIDs.count, by: mutationConcurrency) {
                let chunk = threadIDs[offset..<min(offset + mutationConcurrency, threadIDs.count)]
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for id in chunk { group.addTask { try await Self.apply(action, thread: id, client: client) } }
                    try await group.waitForAll()
                }
            }
        }
    }

    static func apply(_ action: MailboxAction, thread id: String, client: GmailClient) async throws {
        switch action {
        case .move(.trash):
            _ = try await client.trashThread(id: id)
        case .deletePermanently:
            throw MailProviderError.permanent("Permanent delete isn't supported for Gmail accounts")
        default:
            _ = try await client.modifyThread(id: id, mutation: mutation(for: action))
        }
    }

    /// The label change that makes a thread match the action's absolute target state.
    static func mutation(for action: MailboxAction) -> LabelMutation {
        switch action {
        case .setRead(let read): .read(read)
        case .setStarred(let starred): .starred(starred)
        case .move(.inbox): LabelMutation(add: ["INBOX"], remove: ["SPAM", "TRASH"])
        case .move(.archive): LabelMutation(remove: ["INBOX", "SPAM", "TRASH"])
        case .move(.spam): LabelMutation(add: ["SPAM"], remove: ["INBOX", "TRASH"])
        case .move(.trash): LabelMutation(add: ["TRASH"], remove: ["INBOX", "SPAM"])
        case .move(.folder(let folder)): LabelMutation(add: [folder.rawValue], remove: ["INBOX", "SPAM", "TRASH"])
        case .addLabel(let label): LabelMutation(add: [label.rawValue])
        case .removeLabel(let label): LabelMutation(remove: [label.rawValue])
        case .deletePermanently: LabelMutation()
        }
    }

    // MARK: Send

    public func send(_ request: SendRequest) async throws -> SentMessageReceipt {
        let client = client
        return try await mapped {
            let wire: RFC5322Message
            do { wire = try MessageBuilder.build(try Self.outgoingMail(request)) }
            catch { throw MailProviderError.permanent("Couldn't build the message: \(error)") }
            let sent = try await client.send(wire, threadID: request.conversationID?.rawValue)
            return SentMessageReceipt(
                remoteMessageID: sent.id, conversationID: (sent.threadID ?? request.conversationID?.rawValue).map(ConversationID.init),
                sentAt: sent.receivedAt)
        }
    }

    static func outgoingMail(_ request: SendRequest) throws -> OutgoingMail {
        let address = { (value: EmailAddress) in try GmailAddress(value.address, displayName: value.name) }
        let attachments = try request.attachments.map { attachment in
            GmailOutgoingAttachment(filename: attachment.filename, mimeType: attachment.mimeType,
                                    data: try Data(contentsOf: attachment.fileURL))
        }
        return OutgoingMail(
            from: try address(request.from), to: try request.to.map(address), cc: try request.cc.map(address),
            bcc: try request.bcc.map(address), subject: request.subject, plainText: request.body.plainText,
            html: request.body.html, attachments: attachments, messageID: request.messageIDHeader,
            inReplyTo: request.inReplyTo, references: request.references)
    }

    public func findSentMessage(messageIDHeader: String) async throws -> SentMessageReceipt? {
        try await mapped {
            guard let found = try await client.findSentMessage(messageID: messageIDHeader).items.first else { return nil }
            return SentMessageReceipt(remoteMessageID: found.id, conversationID: found.threadID.map(ConversationID.init))
        }
    }

    // MARK: Drafts

    /// `users.drafts.create` / `users.drafts.update` with the full MIME message (attachments
    /// included). The draft header goes in the MIME `Message-ID`, so `findDraft` can recover
    /// a create whose response was lost. Gmail gives each update a new message id, which is
    /// also the draft's `version`.
    public func saveDraft(_ request: SendRequest, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef {
        let client = client
        return try await mapped {
            let wire: RFC5322Message
            do { wire = try MessageBuilder.build(try Self.outgoingMail(request)) }
            catch { throw MailProviderError.permanent("Couldn't build the draft: \(error)") }
            let thread = request.conversationID?.rawValue
            let draft = if let existing { try await client.updateDraft(id: existing.draftID, message: wire, threadID: thread) }
                        else { try await client.createDraft(wire, threadID: thread) }
            return Self.ref(draft, header: request.messageIDHeader)
        }
    }

    public func deleteDraft(_ draftID: String) async throws {
        try await mapped { try await client.deleteDraft(id: draftID) }
    }

    public func drafts() async throws -> [RemoteDraftRef] {
        let client = client
        return try await mapped {
            var refs: [RemoteDraftRef] = [], token: String?, seen = Set<String>()
            repeat {
                let page = try await client.listDrafts(pageToken: token, pageSize: 500)
                refs += page.items.map { Self.ref($0, header: nil) }
                token = page.nextPageToken
                if let token, !seen.insert(token).inserted { throw MailProviderError.transient("Gmail drafts paging loop") }
            } while token != nil && refs.count < 10_000
            return refs
        }
    }

    public func draft(id: String) async throws -> RemoteDraft {
        let client = client
        return try await mapped {
            let draft = try await client.getDraft(id: id, format: .full)
            let message = try await Self.remoteMessage(draft.message, client: client)
            return RemoteDraft(ref: Self.ref(draft, header: message.rfc822MessageId), message: message)
        }
    }

    public func findDraft(messageIDHeader: String) async throws -> RemoteDraftRef? {
        guard !messageIDHeader.contains(where: { $0.isWhitespace || $0 == "\"" }) else { return nil }
        return try await mapped {
            try await client.listDrafts(query: "rfc822msgid:\(messageIDHeader)", pageSize: 5).items.first
                .map { Self.ref($0, header: messageIDHeader) }
        }
    }

    static func ref(_ draft: GmailDraft, header: String?) -> RemoteDraftRef {
        RemoteDraftRef(draftID: draft.id, messageID: draft.message.id,
                       conversationID: draft.message.threadID.map(ConversationID.init), version: draft.message.id,
                       messageIDHeader: header, updatedAt: draft.message.receivedAt)
    }

    // MARK: Attachments

    public func attachment(providerMessageID: String, providerAttachmentID: String) async throws -> Data {
        try await mapped {
            guard providerAttachmentID.hasPrefix("part:") else {
                return try await client.attachment(messageID: providerMessageID, attachmentID: providerAttachmentID)
            }
            // Small parts are delivered inline in the payload and have no attachment id.
            let partID = String(providerAttachmentID.dropFirst(5))
            let message = try await client.getMessage(id: providerMessageID, format: .full)
            guard let payload = message.payload,
                  let data = try MIMEParser.parse(payload: payload).attachments.first(where: { $0.partID == partID })?.data
            else { throw MailProviderError.notFound }
            return data
        }
    }

    // MARK: Errors

    private func mapped<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.providerError(error) }
    }

    /// Maps Gmail/OAuth/transport failures onto the recovery categories the queue understands.
    public static func providerError(_ error: any Error) -> MailProviderError {
        switch error {
        case let error as MailProviderError:
            return error
        case let error as GmailError:
            switch error {
            case .http(404, _, _): return .notFound
            case .http(let status, let message, let retryAfter) where status == 429 || status >= 500:
                return .transient(message ?? "Gmail returned HTTP \(status)", retryAfter: retryAfter)
            case .http(401, _, _): return .authenticationRequired
            case .http(let status, let message, _): return .permanent(message ?? "Gmail returned HTTP \(status)")
            case .deliveryUncertain: return .timedOut
            case .historyExpired: return .transient("Gmail history expired")
            case .invalidArgument(let message): return .permanent(message)
            case .invalidResponse: return .transient("Gmail returned an invalid response")
            }
        case let error as OAuthError:
            switch error {
            case .reauthenticationRequired, .authorizationDenied, .invalidCallback, .stateMismatch:
                return .authenticationRequired
            case .tokenEndpoint(let status, _) where status >= 500 || status == 429:
                return .transient("Token endpoint returned HTTP \(status)")
            case .cancelled: return .transient("cancelled")
            default: return .permanent(String(describing: error))
            }
        default:
            return MailProviderError.classify(error)
        }
    }
}

/// The handful of entities Gmail emits in snippets.
enum HTMLEntities {
    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        for (entity, value) in [("&#39;", "'"), ("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        return result
    }
}
