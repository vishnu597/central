import CentralMail
import CentralStore
import CentralSync
import Foundation

/// `MailboxDataSource` backed by the real stack:
///
/// - reads: CentralStore (keyset-paged lists, FTS5 search, cached bodies) — never the network,
///   except to fetch a body the provider delivered metadata-only (Outlook delta);
/// - writes: CentralSync's durable operation queue (optimistic apply → provider in the
///   background, undo, coalescing) and outbox (idempotent sends);
/// - background: `MailSyncCoordinator` progress and store changes become `MailEvent`s.
///
/// An actor, so none of this runs on the main thread.
public actor LiveMailboxDataSource: MailboxDataSource {
    let store: CentralStore
    let engine: SyncEngine
    let router: MailProviderRouter
    let coordinator: MailSyncCoordinator
    let outboxDirectory: URL

    private let stream: AsyncStream<MailEvent>
    private let continuation: AsyncStream<MailEvent>.Continuation
    private var pumping = false
    private var isOnline = true

    // UI operation ↔ engine batch.
    private struct Tracked {
        var batch: BatchID
        var keys: [ConversationKey]
        var outstanding: Set<CentralSync.OperationID>
        var failed = false
    }
    private var tracked: [UIOperationID: Tracked] = [:]
    private var operationOwner: [CentralSync.OperationID: UIOperationID] = [:]

    // Composer drafts ↔ outbox messages (same UUID).
    private var drafts: [DraftID: ComposeDraft] = [:]
    private var changeDebounce: Task<Void, Never>?

    public init(store: CentralStore, engine: SyncEngine, router: MailProviderRouter, coordinator: MailSyncCoordinator,
                outboxDirectory: URL) {
        self.store = store
        self.engine = engine
        self.router = router
        self.coordinator = coordinator
        self.outboxDirectory = outboxDirectory
        (stream, continuation) = AsyncStream<MailEvent>.makeStream(bufferingPolicy: .bufferingNewest(512))
    }

    // MARK: - Reads

    public func accounts() async -> [Account] {
        (try? await store.accounts()) ?? []
    }

    public func mailboxes() async -> [Mailbox] {
        guard let accounts = try? await store.accounts(), let counts = try? await store.unreadConversationCounts() else { return [] }
        var result: [Mailbox] = []
        for account in accounts {
            guard let folders = try? await store.folders(accountID: account.id) else { continue }
            result += MailboxMapping.mailboxes(account: account, folders: folders, unread: counts)
        }
        return result
    }

    public func conversations(in scope: UIScope, after cursor: ListCursor?, limit: Int) async -> ConversationPage {
        guard let storeScope = await resolve(scope) else { return ConversationPage(items: [], next: nil) }
        let after = cursor.map { ConversationCursor(lastMessageDate: $0.date, conversationId: $0.token) }
        guard let rows = try? await store.conversations(in: storeScope, limit: limit, after: after) else {
            return ConversationPage(items: [], next: nil)
        }
        let items = await summaries(rows)
        let next = rows.count == limit ? rows.last.flatMap { row in row.id.map { ListCursor(date: row.lastMessageDate, token: $0) } } : nil
        return ConversationPage(items: items, next: next)
    }

    public func conversation(_ id: ConversationKey) async throws -> ConversationDetail {
        guard let row = try await store.conversation(key: id), let rowID = row.id else { throw MailDataError.notFound }
        var messages = try await store.messages(conversationID: rowID)
        // Bodies the provider synced metadata-only are fetched once, then served from the cache.
        let missing = messages.filter { $0.bodyText == nil && $0.sanitizedHTMLPath == nil }
        if !missing.isEmpty, let provider = await router.provider(for: id.account) {
            await fetchBodies(missing.map(\.providerMessageId), provider: provider, account: id.account)
            messages = try await store.messages(conversationID: rowID)
        }
        guard let summary = await summaries([row]).first else { throw MailDataError.notFound }
        var details: [MessageDetail] = []
        for message in messages {
            guard let messageID = message.id else { continue }
            let html = (try? await store.sanitizedHTML(messageID: messageID))
                ?? HTMLSanitizer.html(fromPlainText: message.bodyText ?? message.snippet)
            let attachments = ((try? await store.attachments(messageID: messageID)) ?? []).filter { !$0.isInline }.compactMap { a in
                a.id.map { AttachmentSummary(id: AttachmentID(String($0)), filename: a.filename, byteCount: a.sizeBytes, mimeType: a.mimeType) }
            }
            details.append(MessageDetail(
                id: MessageID(String(messageID)), from: person(message.from), to: message.toRecipients.map(person),
                cc: message.ccRecipients.map(person), date: message.internalDate, html: html,
                preview: message.snippet, attachments: attachments, hasRemoteContent: MailboxMapping.hasRemoteContent(html),
                isDesigned: MailboxMapping.isDesigned(html), isFromUser: message.isFromMe))
        }
        return ConversationDetail(summary: summary, messages: details)
    }

    private func fetchBodies(_ ids: [String], provider: any MailProvider, account: AccountID) async {
        var fetched: [RemoteMessage] = []
        for id in ids.prefix(25) {
            if let message = try? await provider.message(providerMessageID: id) { fetched.append(message) }
        }
        guard !fetched.isEmpty else { return }
        _ = try? await store.applySyncBatch(SyncBatch(phase: .incremental, upserts: fetched), accountID: account,
                                            sanitizeHTML: HTMLSanitizer.sanitize)
    }

    public func search(_ query: UISearchQuery, in scope: UIScope?) async -> [ConversationSummary] {
        let text = MailboxMapping.queryString(query)
        // A per-account scope restricts results to that account; unified scopes search everything.
        var options = SearchOptions(limit: 200)
        if case .mailbox(let account, _) = scope { options.accountIDs = [account] }
        guard let hits = try? await store.searchConversations(text, options: options) else { return [] }
        return await summaries(hits.map(\.conversation))
    }

    // MARK: - Mailbox actions

    public func enqueue(_ operation: MailOperation) async {
        await ensureStarted()
        let action = MailboxMapping.action(operation.action)
        let keys = operation.conversationIDs
        do {
            let receipt = try await engine.perform(action, on: keys)
            let ids = Set(receipt.operationIDs.values)
            var still = Set<CentralSync.OperationID>()
            for id in ids where await engine.queue.operation(id)?.isActive == true { still.insert(id) }
            tracked[operation.id] = Tracked(batch: receipt.batchID, keys: keys, outstanding: still)
            for id in still { operationOwner[id] = operation.id }
            if still.isEmpty {
                // Coalesced away (e.g. read → unread before sending): nothing left to deliver.
                continuation.yield(.operation(operation.id, .completed))
                tracked[operation.id] = nil
            } else {
                continuation.yield(.operation(operation.id, isOnline ? .pending : .queued))
            }
        } catch {
            continuation.yield(.operation(operation.id, .failed(reason: "Couldn't save the change: \(error.localizedDescription)")))
        }
    }

    public func retry(_ operation: UIOperationID) async {
        guard var entry = tracked[operation] else { return }
        entry.failed = false
        for id in await engine.queue.failedOperations().map(\.id) where operationOwner[id] == operation {
            try? await engine.queue.retry(id)
            entry.outstanding.insert(id)
        }
        tracked[operation] = entry
        continuation.yield(.operation(operation, isOnline ? .pending : .queued))
    }

    public func undo(_ operation: UIOperationID) async -> Bool {
        guard let entry = tracked[operation] ?? completedBatches[operation] else { return false }
        for undo in await engine.undoEntries {
            guard case .mailbox(let record) = undo.kind, record.batchID == entry.batch else { continue }
            return (try? await engine.undo(entryID: undo.id)) != nil
        }
        return false
    }
    /// Batches that already completed stay undoable (the engine enqueues an inverse).
    private var completedBatches: [UIOperationID: Tracked] = [:]

    // MARK: - Drafts & sending

    public func saveDraft(_ draft: ComposeDraft) async throws -> Date {
        await ensureStarted()
        _ = try await upsertOutgoing(draft)
        return Date()
    }

    public func discardDraft(_ id: DraftID) async {
        drafts[id] = nil
        guard let outgoing = outgoingIDs.removeValue(forKey: id) else { return }
        try? await engine.outbox.discardDraft(outgoing)
    }

    /// Idempotent per draft: one outbox message per composer draft, whose RFC Message-ID
    /// never changes, so retries are verified, never duplicated.
    public func send(_ draft: ComposeDraft) async {
        await ensureStarted()
        do {
            let message = try await upsertOutgoing(draft)
            switch message.status {
            case .draft: _ = try await engine.send(message.id, undoDelay: 0) // the UI already ran its undo-send window
            case .failed: _ = try await engine.outbox.retry(message.id)
            case .queued, .sending, .sent: break
            }
        } catch {
            continuation.yield(.outbox(OutboxItem(draft: draft, state: .failed(reason: error.localizedDescription))))
        }
    }

    private func upsertOutgoing(_ draft: ComposeDraft) async throws -> OutgoingMessage {
        drafts[draft.id] = draft
        guard let account = try await store.account(id: draft.fromAccountID) else { throw MailDataError.rejected("Choose an account to send from.") }
        let from = try await fromAddress(for: draft, account: account)
        let thread = try await threading(for: draft.mode)
        let attachments = try stage(draft.attachments, for: draft.id)
        var content = OutgoingMessage(
            accountID: account.id, from: from,
            to: draft.to.compactMap(EmailAddress.parse), cc: draft.cc.compactMap(EmailAddress.parse),
            bcc: draft.bcc.compactMap(EmailAddress.parse), subject: draft.subject, body: MessageBody(plainText: draft.body), attachments: attachments,
            inReplyTo: thread.inReplyTo, references: thread.references, conversationID: thread.conversation, createdAt: Date())
        if let id = outgoingIDs[draft.id], let existing = await engine.outbox.message(id),
           existing.accountID != account.id, existing.status == .draft || existing.status == .failed {
            // The From moved to another account: the outbox message belongs to the old one.
            try? await engine.outbox.discardDraft(id)
            outgoingIDs[draft.id] = nil
        }
        if let id = outgoingIDs[draft.id], let existing = await engine.outbox.message(id) {
            guard existing.status == .draft || existing.status == .failed else { return existing }
            content.messageIDHeader = existing.messageIDHeader
            var updated = existing
            updated.updateContent(from: content)
            return try await engine.outbox.saveDraft(updated)
        }
        let created = try await engine.outbox.createDraft(
            account: account.id, from: from, to: content.to, cc: content.cc, bcc: content.bcc, subject: content.subject, body: content.body,
            attachments: attachments, inReplyTo: thread.inReplyTo, references: thread.references, conversationID: thread.conversation)
        outgoingIDs[draft.id] = created.id
        return created
    }
    private var outgoingIDs: [DraftID: OutgoingMessageID] = [:]

    /// The From for a draft: the chosen send-as alias when it's one the account really has
    /// (Gmail rejects unverified ones), otherwise the primary address.
    private func fromAddress(for draft: ComposeDraft, account: Account) async throws -> EmailAddress {
        let primaryName = account.displayName.isEmpty ? nil : account.displayName
        guard let chosen = draft.fromAddress, account.emailAddress.caseInsensitiveCompare(chosen) != .orderedSame else {
            return EmailAddress(name: primaryName, address: account.emailAddress)
        }
        let identities = try await store.sendIdentities(accountID: account.id)
        guard let alias = identities.first(where: { $0.matches(chosen) }) else {
            throw MailDataError.rejected("\(chosen) isn't a send-as address of \(account.emailAddress) anymore. Choose another From address.")
        }
        return EmailAddress(name: alias.displayName.isEmpty ? primaryName : alias.displayName, address: alias.address)
    }

    // MARK: - Identities & contacts

    public func sendIdentities() async -> [SendIdentity] {
        let stored = (try? await store.sendIdentities()) ?? []
        // Accounts whose identities haven't been fetched yet still offer their primary address.
        let covered = Set(stored.map(\.accountID))
        let missing = ((try? await store.accounts()) ?? []).filter { !covered.contains($0.id) }.map {
            SendIdentity(accountID: $0.id, address: $0.emailAddress, displayName: $0.displayName, isPrimary: true, isDefault: true)
        }
        return stored + missing
    }

    public func setSignature(_ signature: String?, account: AccountID, address: String) async {
        try? await store.setSignature(signature, accountID: account, address: address)
        continuation.yield(.accountsChanged)
    }

    public func contactSuggestions(_ text: String, limit: Int) async -> [Person] {
        let hits = (try? await store.contactSuggestions(matching: text, limit: limit)) ?? []
        return hits.map { Person(name: $0.name, email: $0.address) }
    }

    // MARK: - Account lifecycle (called by MailEnvironment)

    func accountsChanged() {
        continuation.yield(.accountsChanged)
        scheduleChanged()
    }

    /// Drops in-memory state that refers to a removed account.
    func forget(account: AccountID, outgoing: [OutgoingMessage]) {
        let removed = Set(outgoing.map(\.id))
        for (draft, id) in outgoingIDs where removed.contains(id) {
            outgoingIDs[draft] = nil
            drafts[draft] = nil
        }
        for (draft, value) in drafts where value.fromAccountID == account { drafts[draft] = nil }
        for (id, entry) in tracked where entry.keys.contains(where: { $0.account == account }) {
            tracked[id] = nil
            for op in entry.outstanding { operationOwner[op] = nil }
        }
        completedBatches = completedBatches.filter { !$0.value.keys.contains { $0.account == account } }
    }

    private func threading(for mode: ComposeMode) async throws -> (conversation: ConversationID?, inReplyTo: String?, references: [String]) {
        let key: ConversationKey
        switch mode {
        case .new: return (nil, nil, [])
        case .reply(let k), .replyAll(let k): key = k
        case .forward: return (nil, nil, [])
        }
        guard let row = try await store.conversation(key: key), let rowID = row.id,
              let last = try await store.messages(conversationID: rowID).last(where: { !$0.isDraft }) else { return (key.conversation, nil, []) }
        let parent = last.rfc822MessageId
        return (key.conversation, parent, last.references + (parent.map { [$0] } ?? []))
    }

    /// Copies composer attachments into the app container so a queued send never depends
    /// on the user's original file still existing.
    private func stage(_ attachments: [ComposeAttachment], for draft: DraftID) throws -> [OutgoingAttachment] {
        try attachments.compactMap { attachment -> OutgoingAttachment? in
            guard let source = attachment.fileURL else { return nil }
            let directory = outboxDirectory.appendingPathComponent(draft.raw.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(attachment.id.uuidString + "-" + source.lastPathComponent)
            if !FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.copyItem(at: source, to: destination) }
            return OutgoingAttachment(id: attachment.id, filename: attachment.filename, mimeType: MailboxMapping.mimeType(for: source),
                                      fileURL: destination, byteCount: Int64(attachment.byteCount))
        }
    }

    // MARK: - Attachments

    public nonisolated func download(_ attachment: AttachmentID) -> AsyncThrowingStream<AttachmentDownload, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.downloading(0))
                    let url = try await self.fetchAttachment(attachment)
                    continuation.yield(.downloaded(url))
                    continuation.finish()
                } catch {
                    continuation.yield(.failed("Download didn't finish. Try again."))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func fetchAttachment(_ attachment: AttachmentID) async throws -> URL {
        guard let rowID = Int64(attachment.raw), let record = try await store.attachment(id: rowID) else { throw MailDataError.notFound }
        if let cached = try await store.cachedAttachmentURL(id: rowID) { return cached }
        guard let message = try await store.message(id: record.messageId),
              let provider = await router.provider(for: record.accountId) else { throw MailDataError.offline }
        try await store.markAttachmentDownloading(id: rowID)
        do {
            let data = try await provider.attachment(providerMessageID: message.providerMessageId,
                                                     providerAttachmentID: record.providerAttachmentId)
            return try await store.storeAttachmentContent(data, id: rowID)
        } catch {
            try? await store.markAttachmentDownloadFailed(id: rowID, error: String(describing: error))
            throw error
        }
    }

    // MARK: - Events

    public nonisolated func events() -> AsyncStream<MailEvent> {
        Task { await self.startPumping() }
        return stream
    }

    private func ensureStarted() async {
        try? await engine.start()
    }

    private func startPumping() async {
        guard !pumping else { return }
        pumping = true
        await ensureStarted()
        isOnline = await engine.isOnline
        let engineEvents = engine.events.stream()
        let incoming = coordinator.updates.stream()
        Task { for await event in engineEvents { self.handle(event) } }
        Task { for await event in incoming { self.handle(event) } }
    }

    private func handle(_ event: SyncEvent) {
        switch event {
        case .operationCompleted(let op):
            finish(op.id, failedReason: nil)
        case .operationCoalesced(let id, _), .operationDiscarded(let id):
            finish(id, failedReason: nil)
        case .operationFailed(let op):
            finish(op.id, failedReason: op.failureReason ?? op.lastError ?? "The server rejected the change.")
        case .operationRetryScheduled(let op):
            if let owner = operationOwner[op.id], !isOnline { continuation.yield(.operation(owner, .queued)) }
        case .conflictResolved:
            scheduleChanged()
        case .connectivityChanged(let online):
            isOnline = online
            continuation.yield(.connectivity(isOnline: online))
            for (id, entry) in tracked where !entry.failed && !entry.outstanding.isEmpty {
                continuation.yield(.operation(id, online ? .pending : .queued))
            }
        case .authenticationRequired(let account):
            continuation.yield(.authenticationRequired(account))
        case .outgoingChanged(let message):
            guard let draft = draft(for: message.id) else { return }
            continuation.yield(.outbox(OutboxItem(draft: draft, state: MailboxMapping.sendState(message, isOnline: isOnline))))
            if message.status == .sent { drafts[draft.id] = nil }
        case .operationEnqueued, .outgoingDiscarded, .suspended, .resumed, .recoveryRequested, .persistenceError:
            break
        }
    }

    private func draft(for id: OutgoingMessageID) -> ComposeDraft? {
        outgoingIDs.first { $0.value == id }.flatMap { drafts[$0.key] }
    }

    private func finish(_ id: CentralSync.OperationID, failedReason: String?) {
        guard let owner = operationOwner.removeValue(forKey: id), var entry = tracked[owner] else { return }
        entry.outstanding.remove(id)
        if let failedReason {
            entry.failed = true
            tracked[owner] = entry
            continuation.yield(.operation(owner, .failed(reason: failedReason)))
            scheduleChanged()
            return
        }
        tracked[owner] = entry
        if entry.outstanding.isEmpty, !entry.failed {
            tracked[owner] = nil
            completedBatches[owner] = entry
            if completedBatches.count > 100 { completedBatches.removeValue(forKey: completedBatches.keys.first!) }
            continuation.yield(.operation(owner, .completed))
        }
    }

    private func handle(_ event: IncomingSyncEvent) {
        switch event {
        case .progress(let account, let indexed, let total):
            continuation.yield(.sync(SyncProgress(accountID: account, indexed: indexed, total: total)))
        case .changed:
            scheduleChanged()
        case .authenticationRequired(let account):
            continuation.yield(.authenticationRequired(account))
        case .failed:
            break
        }
    }

    /// Coalesces bursts of store changes (a backfill page, a reconciliation) into one reload.
    private func scheduleChanged() {
        changeDebounce?.cancel()
        changeDebounce = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            continuation.yield(.conversationsChanged)
            continuation.yield(.mailboxesChanged)
        }
    }

    // MARK: - Mapping helpers

    private func resolve(_ scope: UIScope) async -> StoreScope? {
        switch scope {
        case .unified(let role):
            return MailboxMapping.unifiedScope(role)
        case .mailbox(let account, let id):
            if let synthetic = MailboxMapping.syntheticScope(id, account: account) { return synthetic }
            guard let folders = try? await store.folders(accountID: account),
                  let folder = folders.first(where: { $0.providerId == id }) else { return nil }
            return MailboxMapping.scope(for: folder)
        }
    }

    private func summaries(_ rows: [Conversation]) async -> [ConversationSummary] {
        let ids = rows.compactMap(\.id)
        let folders = (try? await store.conversationFolders(ids)) ?? [:]
        let providers = Dictionary(((try? await store.accounts()) ?? []).map { ($0.id, $0.provider) }, uniquingKeysWith: { a, _ in a })
        return rows.map { row in
            MailboxMapping.summary(row, folders: row.id.flatMap { folders[$0] } ?? [], provider: providers[row.accountId] ?? .gmail)
        }
    }

    private nonisolated func person(_ address: EmailAddress?) -> Person {
        Person(name: address?.name ?? "", email: address?.address ?? "")
    }
}
