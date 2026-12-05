import CentralAuth
import CentralCore
import Foundation
import Synchronization

/// Adapts `GraphMailProvider` to Central's provider-neutral `MailProvider` boundary.
///
/// Conversations are Graph `conversationId`s. Each mail folder is a sync scope with its own
/// delta cursor (`SyncCursor.scope` = folder id, `value` = JSON `GraphSyncCheckpoint`).
/// Inbox syncs first so the first page is visible immediately; other folders follow.
public struct OutlookMailProvider: MailProvider {
    public let graph: GraphMailProvider
    public let accountID: AccountID
    public let pageSize: Int
    private let wellKnown = WellKnownFolderCache()

    public init(graph: GraphMailProvider, accountID: AccountID, pageSize: Int = 50) {
        self.graph = graph
        self.accountID = accountID
        self.pageSize = min(1000, max(1, pageSize))
    }

    /// Builds the Graph client with CentralAuth (or any `AccessTokenProvider`) supplying tokens.
    public init(accountID: AccountID, tokens: any AccessTokenProvider, session: URLSession = .shared,
                baseURL: URL = URL(string: "https://graph.microsoft.com/v1.0")!, retry: GraphRetryPolicy = .init()) throws {
        self.init(graph: try GraphMailProvider(accountID: accountID, tokens: tokens, session: session,
                                               baseURL: baseURL, retry: retry), accountID: accountID)
    }

    public var kind: ProviderKind { .outlook }

    // MARK: Account & folders

    public func accountProfile() async throws -> ProviderAccountProfile {
        try await mapped {
            let profile = try await graph.profile()
            guard let address = profile.mail ?? profile.userPrincipalName else {
                throw MailProviderError.permanent("The Microsoft account has no mailbox address")
            }
            return ProviderAccountProfile(emailAddress: address, displayName: profile.displayName)
        }
    }

    public func folders() async throws -> [RemoteFolder] {
        try await mapped {
            let roles = try await wellKnownRoles()
            return try await graph.folders(recursive: true).compactMap { folder in
                if folder.isHidden == true { return nil }
                let role = roles[folder.id]
                if role == nil, roles.isEmpty == false, Self.ignoredFolderNames.contains(folder.displayName ?? "") { return nil }
                return RemoteFolder(providerId: folder.id, name: folder.displayName ?? "Folder", kind: .folder,
                                    role: role, isSystem: role != nil, parentProviderId: folder.parentFolderId)
            }
        }
    }

    /// Non-mail system folders Graph lists alongside mail folders.
    static let ignoredFolderNames: Set<String> = ["Conversation History", "Outbox", "Sync Issues"]

    static let roleFolders: [(WellKnownFolder, FolderRole)] = [
        (.inbox, .inbox), (.sentitems, .sent), (.drafts, .drafts), (.deleteditems, .trash),
        (.junkemail, .spam), (.archive, .archive),
    ]

    /// Folder id → role, resolved through Graph's well-known names (display names are localized).
    func wellKnownRoles() async throws -> [String: FolderRole] {
        if let cached = await wellKnown.roles { return cached }
        var roles: [String: FolderRole] = [:]
        // Sequential: six small GETs, once per provider instance.
        for (name, role) in Self.roleFolders {
            do { roles[try await graph.folder(name).id] = role }
            catch let error as GraphHTTPError where error.status == 404 { continue } // e.g. no Archive folder
        }
        await wellKnown.store(roles)
        return roles
    }

    // MARK: Sync

    public func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws {
        let graph = graph, pageSize = pageSize
        try await mapped {
            let roles = try await wellKnownRoles()
            let inboxID = roles.first { $0.value == .inbox }?.key ?? WellKnownFolder.inbox.rawValue
            var order = [inboxID]
            for folder in try await folders() where folder.providerId != inboxID { order.append(folder.providerId) }
            let saved = Dictionary(cursors.filter { $0.kind == .graphDeltaLink }.map { ($0.scope, $0) }, uniquingKeysWith: { a, _ in a })
            for folderID in order {
                try Task.checkCancellation()
                let checkpoint = try saved[folderID].map { try JSONDecoder().decode(GraphSyncCheckpoint.self, from: Data($0.value.utf8)) }
                let isInbox = folderID == inboxID
                let firstPage = Mutex(true)
                try await graph.sync(folderID: folderID, checkpoint: checkpoint, pageSize: pageSize) { event in
                    switch event {
                    case .beginFullResync(let folder, _):
                        try await receive(.snapshotStarted(scope: folder))
                    case .page(let page):
                        let isFirst = firstPage.withLock { value in defer { value = false }; return value }
                        let phase: SyncPhase = page.phase == .incremental ? .incremental
                            : (isInbox && isFirst && checkpoint == nil ? .initial : .backfill)
                        let encoded = String(decoding: try JSONEncoder().encode(page.checkpoint), as: UTF8.self)
                        let (upserts, gone) = try await Self.completingPartialChanges(page.upserts, graph: graph)
                        try await receive(.batch(SyncBatch(
                            phase: phase, scope: folderID,
                            upserts: upserts.map { Self.remoteMessage($0, folderID: folderID) },
                            removedFromScope: page.removedIDs + gone,
                            cursor: SyncCursor(scope: folderID, kind: .graphDeltaLink, value: encoded),
                            processed: page.processedCount)))
                        if page.phase == .initial && page.isComplete {
                            try await receive(.snapshotCompleted(scope: folderID))
                        }
                    }
                }
            }
        }
    }

    /// Graph's message delta sometimes reports an update as just the message ID and the changed
    /// properties (seen live on Outlook.com: `isRead` alone after reading a message). Mapping that
    /// as-is overwrites the stored message with a blank one ("(no subject)", no sender, dated now),
    /// so fetch the whole message for any change that lacks its identifying summary fields.
    static func completingPartialChanges(_ messages: [GraphMessage], graph: any GraphMailAPI) async throws
        -> (complete: [GraphMessage], gone: [String]) {
        var complete: [GraphMessage] = [], gone: [String] = []
        for message in messages {
            guard isPartial(message) else { complete.append(message); continue }
            do { complete.append(try await graph.message(id: message.id, format: .html)) }
            catch let error as GraphHTTPError where error.status == 404 { gone.append(message.id) }
        }
        return (complete, gone)
    }

    static func isPartial(_ message: GraphMessage) -> Bool {
        message.receivedDateTime == nil && message.sentDateTime == nil && message.conversationId == nil
    }

    public func message(providerMessageID: String) async throws -> RemoteMessage {
        try await mapped {
            async let detail = graph.message(id: providerMessageID, format: .html)
            async let attachments = graph.attachments(messageID: providerMessageID)
            var message = Self.remoteMessage(try await detail, folderID: nil)
            message.attachments = try await attachments.compactMap(Self.remoteAttachment)
            return message
        }
    }

    static func remoteAttachment(_ attachment: GraphAttachment) -> RemoteAttachment? {
        guard attachment.kind == .file else { return nil }
        return RemoteAttachment(providerAttachmentId: attachment.id, filename: attachment.name ?? "attachment",
                                mimeType: attachment.contentType ?? "application/octet-stream",
                                sizeBytes: Int(attachment.size ?? 0), contentId: attachment.contentId,
                                isInline: attachment.isInline ?? false)
    }

    static func remoteMessage(_ message: GraphMessage, folderID: String?) -> RemoteMessage {
        let html = message.body.flatMap { $0.contentType == .html ? $0.content : nil }
        let text = message.body.map { $0.contentType == .text ? $0.content : PlainText.fromHTML($0.content) }
        let folder = message.parentFolderId ?? folderID
        return RemoteMessage(
            providerMessageId: message.id,
            providerThreadId: message.conversationId ?? message.id,
            rfc822MessageId: message.internetMessageId,
            inReplyTo: header("In-Reply-To", in: message),
            references: header("References", in: message).map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? [],
            from: (message.from ?? message.sender)?.emailAddress,
            to: message.toRecipients?.map(\.emailAddress).filter { !$0.address.isEmpty } ?? [],
            cc: message.ccRecipients?.map(\.emailAddress).filter { !$0.address.isEmpty } ?? [],
            bcc: message.bccRecipients?.map(\.emailAddress).filter { !$0.address.isEmpty } ?? [],
            replyTo: message.replyTo?.map(\.emailAddress).filter { !$0.address.isEmpty } ?? [],
            subject: message.subject ?? "",
            snippet: message.bodyPreview ?? "",
            bodyText: text,
            bodyHTML: html,
            internalDate: message.receivedDateTime ?? message.sentDateTime ?? Date(),
            isRead: message.isRead ?? false,
            isStarred: message.flag?.flagStatus == .flagged,
            isFlagged: message.flag?.flagStatus == .flagged,
            isDraft: message.isDraft ?? false,
            folderProviderIds: folder.map { [$0] } ?? [],
            headers: message.internetMessageHeaders ?? [])
    }

    private static func header(_ name: String, in message: GraphMessage) -> String? {
        message.internetMessageHeaders?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // MARK: Mutations

    public func apply(_ action: MailboxAction, to conversations: [ConversationID]) async throws {
        try await mapped {
            let roles = try await wellKnownRoles()
            let protected = Set(roles.filter { $0.value == .sent || $0.value == .drafts }.keys)
            var bulk: [BulkAction] = []
            for conversation in conversations {
                let messages = try await allMessages(in: conversation)
                if messages.isEmpty { throw MailProviderError.notFound }
                bulk += Self.bulkActions(for: action, messages: messages, protectedFolders: protected)
            }
            guard !bulk.isEmpty else { return }
            let results = try await graph.batch(bulk)
            // Already-gone messages satisfy any action; anything else is a real failure.
            if let failure = results.first(where: { !$0.succeeded && $0.status != 404 }) {
                throw Self.providerError(failure.error ?? GraphHTTPError(status: failure.status))
            }
        }
    }

    func allMessages(in conversation: ConversationID) async throws -> [GraphMessage] {
        var messages: [GraphMessage] = [], next: URL?
        do {
            repeat {
                let page = try await graph.conversation(id: conversation.rawValue, continuation: next, pageSize: 100)
                messages += page.value
                next = page.nextLink
            } while next != nil && messages.count < 2_000
        } catch let error as GraphHTTPError where error.status == 400 && messages.isEmpty {
            // Items Graph returns without a conversationId (some system and meeting items) are
            // stored under their message ID instead (see `providerThreadId`). That isn't a valid
            // conversationId, so Graph rejects the filter: treat the ID as the lone message.
            return [try await graph.message(id: conversation.rawValue, format: .text)]
        }
        return messages
    }

    /// Per-message Graph mutations reproducing a conversation-level action.
    static func bulkActions(for action: MailboxAction, messages: [GraphMessage], protectedFolders: Set<String>) -> [BulkAction] {
        let movable = messages.filter { !protectedFolders.contains($0.parentFolderId ?? "") && $0.isDraft != true }
        func each(_ list: [GraphMessage], _ mutation: (GraphMessage) -> MessageMutation?) -> [BulkAction] {
            list.compactMap { message in mutation(message).map { BulkAction(id: message.id, messageID: message.id, mutation: $0) } }
        }
        switch action {
        case .setRead(let read):
            return each(messages.filter { $0.isRead != read }) { _ in .read(read) }
        case .setStarred(true):
            // Outlook flags messages; flag the newest one, like Outlook does for a conversation.
            let newest = movable.max { ($0.receivedDateTime ?? .distantPast) < ($1.receivedDateTime ?? .distantPast) }
            return each(newest.map { [$0] } ?? []) { _ in .flag(.flagged) }
        case .setStarred(false):
            return each(messages.filter { $0.flag?.flagStatus == .flagged }) { _ in .flag(.notFlagged) }
        case .move(let location):
            let destination: String = switch location {
            case .inbox: WellKnownFolder.inbox.rawValue
            case .archive: WellKnownFolder.archive.rawValue
            case .trash: WellKnownFolder.deleteditems.rawValue
            case .spam: WellKnownFolder.junkemail.rawValue
            case .folder(let id): id.rawValue
            }
            return each(movable) { _ in .move(to: destination) }
        case .addLabel(let label):
            return each(messages) { message in
                let categories = message.categories ?? []
                return categories.contains(label.rawValue) ? nil : .categories(categories + [label.rawValue])
            }
        case .removeLabel(let label):
            return each(messages) { message in
                let categories = message.categories ?? []
                return categories.contains(label.rawValue) ? .categories(categories.filter { $0 != label.rawValue }) : nil
            }
        case .deletePermanently:
            return each(movable) { _ in .permanentDelete }
        }
    }

    // MARK: Send

    /// Graph's `sendMail` has no idempotency key. The RFC Message-ID becomes a correlation
    /// header so `findSentMessage` can reconcile an ambiguous failure before any resend.
    public func send(_ request: SendRequest) async throws -> SentMessageReceipt {
        try await mapped {
            let correlation = Self.correlationID(for: request.messageIDHeader)
            let content = DraftContent(
                subject: request.subject,
                body: request.body.html.map { GraphBody($0, format: .html) } ?? GraphBody(request.body.plainText, format: .text),
                to: request.to.map { GraphRecipient($0.address, name: $0.name) },
                cc: request.cc.isEmpty ? nil : request.cc.map { GraphRecipient($0.address, name: $0.name) },
                bcc: request.bcc.isEmpty ? nil : request.bcc.map { GraphRecipient($0.address, name: $0.name) })
            guard !request.attachments.isEmpty else {
                try await graph.sendMail(content, correlationID: correlation)
                return SentMessageReceipt(remoteMessageID: correlation, conversationID: request.conversationID, sentAt: Date())
            }
            // Attachments need a draft: create, attach, then send it through the reconciling coordinator.
            let draft = try await graph.createDraft(content, correlationID: correlation)
            for attachment in request.attachments {
                if attachment.byteCount < Int64(GraphMailProvider.smallAttachmentLimit) {
                    _ = try await graph.addFileAttachment(draftID: draft.id, name: attachment.filename,
                                                          data: try Data(contentsOf: attachment.fileURL),
                                                          contentType: attachment.mimeType)
                } else {
                    let session = try await graph.createUploadSession(draftID: draft.id, name: attachment.filename,
                                                                      size: attachment.byteCount, contentType: attachment.mimeType)
                    _ = try await graph.uploadFile(at: attachment.fileURL, session: session)
                }
            }
            let ledger = MemorySendLedger()
            try await ledger.insert(SendRecord(operationID: correlation, draftID: draft.id, correlationID: correlation))
            switch try await graph.send(operationID: correlation, ledger: ledger) {
            case .accepted, .confirmed:
                return SentMessageReceipt(remoteMessageID: draft.id,
                                          conversationID: draft.conversationId.map(ConversationID.init) ?? request.conversationID,
                                          sentAt: Date())
            case .uncertain:
                throw MailProviderError.timedOut
            }
        }
    }

    public func findSentMessage(messageIDHeader: String) async throws -> SentMessageReceipt? {
        try await mapped {
            let since = Date().addingTimeInterval(-7 * 24 * 60 * 60)
            guard let found = try await graph.findSentMessage(correlationID: Self.correlationID(for: messageIDHeader), since: since)
            else { return nil }
            return SentMessageReceipt(remoteMessageID: found.id, conversationID: found.conversationId.map(ConversationID.init),
                                      sentAt: found.sentDateTime)
        }
    }

    /// Graph correlation ids allow `[A-Za-z0-9._-]{1,128}`; RFC Message-IDs carry `<`, `@`, `>`.
    static func correlationID(for messageIDHeader: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let mapped = String(messageIDHeader.map { allowed.contains($0) ? $0 : "_" }.prefix(128))
        return mapped.isEmpty ? "central" : mapped
    }

    // MARK: Attachments

    public func attachment(providerMessageID: String, providerAttachmentID: String) async throws -> Data {
        try await mapped {
            guard let bytes = try await graph.attachment(messageID: providerMessageID, attachmentID: providerAttachmentID).contentBytes
            else { throw MailProviderError.permanent("This attachment type can't be downloaded") }
            return bytes
        }
    }

    // MARK: Errors

    private func mapped<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.providerError(error) }
    }

    public static func providerError(_ error: any Error) -> MailProviderError {
        switch error {
        case let error as MailProviderError:
            return error
        case let error as GraphHTTPError:
            switch error.status {
            case 404: return .notFound
            case 401: return .authenticationRequired
            case 408, 429, 500...599: return .transient(error.message ?? "Microsoft Graph returned HTTP \(error.status)", retryAfter: error.retryAfter)
            default: return .permanent(error.message ?? "Microsoft Graph returned HTTP \(error.status)")
            }
        case let error as OutlookError:
            switch error {
            case .sendOutcomeUnknown: return .timedOut
            case .sendAlreadyInProgress: return .transient("send already in progress")
            case .invalidResponse(let message): return .transient(message)
            default: return .permanent(String(describing: error))
            }
        case let error as BulkExecutionError:
            // Mutations are absolute, so re-issuing the indeterminate chunk is safe.
            return .transient("Batch interrupted: \(providerError(error.underlyingError))")
        case let error as OAuthError:
            switch error {
            case .tokenEndpoint(let status, _) where status >= 500 || status == 429:
                return .transient("Token endpoint returned HTTP \(status)")
            case .reauthenticationRequired, .authorizationDenied, .invalidCallback, .stateMismatch:
                return .authenticationRequired
            case .cancelled: return .transient("cancelled")
            default: return .permanent(String(describing: error))
            }
        default:
            return MailProviderError.classify(error)
        }
    }
}

/// Caches folder roles per provider instance (folder ids are stable).
private actor WellKnownFolderCache {
    var roles: [String: FolderRole]?
    func store(_ roles: [String: FolderRole]) { self.roles = roles }
}

/// Crude HTML → text for full-text indexing of Graph bodies (rendering uses the HTML).
enum PlainText {
    static func fromHTML(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<(script|style)[^>]*>[\\s\\S]*?</\\1>", with: " ",
                                             options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>|</li>|</tr>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, value) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        return text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
