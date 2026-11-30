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
    let clock: any SyncClock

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
        /// A snooze: undoing it also forgets the local snooze record.
        var snoozed = false
    }
    private var tracked: [UIOperationID: Tracked] = [:]
    private var operationOwner: [CentralSync.OperationID: UIOperationID] = [:]

    // Composer drafts ↔ outbox messages (same UUID).
    private var drafts: [DraftID: ComposeDraft] = [:]
    private var changeDebounce: Task<Void, Never>?
    private var snoozer: SnoozeScheduler?

    public init(store: CentralStore, engine: SyncEngine, router: MailProviderRouter, coordinator: MailSyncCoordinator,
                outboxDirectory: URL, clock: any SyncClock = SystemClock()) {
        self.store = store
        self.engine = engine
        self.router = router
        self.coordinator = coordinator
        self.outboxDirectory = outboxDirectory
        self.clock = clock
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
        if let account = MailboxMapping.snoozedAccount(scope) {
            return await snoozedConversations(account: account, after: cursor, limit: limit)
        }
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
        guard let hits = try? await store.searchConversations(text, options: SearchOptions(limit: 200)) else { return [] }
        return await summaries(hits.map(\.conversation))
    }

    // MARK: - Mailbox actions

    public func enqueue(_ operation: MailOperation) async {
        await ensureStarted()
        let action = MailboxMapping.action(operation.action)
        let keys = operation.conversationIDs
        do {
            try await recordSnooze(for: operation.action, keys: keys)
            let receipt = try await engine.perform(action, on: keys)
            let ids = Set(receipt.operationIDs.values)
            var still = Set<CentralSync.OperationID>()
            for id in ids where await engine.queue.operation(id)?.isActive == true { still.insert(id) }
            var isSnooze = false
            if case .snooze = operation.action { isSnooze = true }
            tracked[operation.id] = Tracked(batch: receipt.batchID, keys: keys, outstanding: still, snoozed: isSnooze)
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
        if entry.snoozed {
            try? await store.cancelSnooze(entry.keys)
            await snoozer?.reschedule()
        }
        for undo in await engine.undoEntries {
            guard case .mailbox(let record) = undo.kind, record.batchID == entry.batch else { continue }
            return (try? await engine.undo(entryID: undo.id)) != nil
        }
        return false
    }
    /// Batches that already completed stay undoable (the engine enqueues an inverse).
    private var completedBatches: [UIOperationID: Tracked] = [:]

    // MARK: - Snooze

    /// Starts returning snoozed conversations: catches up on any that came due while Central
    /// was quit, arms a timer for the next one, and catches up again after every wake.
    public func startScheduling() async {
        guard snoozer == nil else { return }
        let scheduler = SnoozeScheduler(store: store, clock: clock) { [weak self] due in await self?.returnFromSnooze(due) }
        snoozer = scheduler
        let events = engine.events.stream()
        Task { [weak scheduler] in
            for await event in events {
                guard case .recoveryRequested(let reason) = event, reason == .didWake || reason == .launch else { continue }
                await scheduler?.catchUp()
            }
        }
        await scheduler.start()
    }

    /// Returns any snooze that is already due (e.g. after the system clock jumped). The timer and
    /// wake handling call this on their own.
    public func catchUpSnoozes() async {
        await snoozer?.catchUp()
    }

    /// Local snooze bookkeeping that rides along with the provider-facing action.
    private func recordSnooze(for action: MailAction, keys: [ConversationKey]) async throws {
        switch action {
        case .snooze(let until):
            try await store.snooze(keys, until: until, at: clock.now)
        case .unsnooze, .archive, .trash, .markSpam, .move:
            // Moving a snoozed conversation by hand ends its snooze.
            try await store.cancelSnooze(keys)
        case .unarchive, .restore, .setStarred, .setUnread, .addLabel, .removeLabel:
            return
        }
        await snoozer?.reschedule()
    }

    /// The snooze fired: back to the top of the inbox, unread, on this Mac at once and on the
    /// provider through the operation queue (Gmail adds INBOX; Outlook moves to Inbox).
    private func returnFromSnooze(_ due: [Snooze]) async {
        await ensureStarted()
        let keys = due.map(\.key)
        // Each step commits locally first; if one fails the snooze stays returned and the
        // conversation simply waits for the next sync to show where the provider has it.
        try? await store.markSnoozesReturned(keys, at: clock.now)
        _ = try? await engine.perform(.move(.inbox), on: keys, undoable: false)
        _ = try? await engine.perform(.setRead(false), on: keys, undoable: false)
        scheduleChanged()
    }

    private func snoozedConversations(account: AccountID?, after cursor: ListCursor?, limit: Int) async -> ConversationPage {
        let after = cursor.map { SnoozeCursor(until: $0.date, conversationId: $0.token) }
        guard let rows = try? await store.snoozedConversations(account: account, limit: limit, after: after) else {
            return ConversationPage(items: [], next: nil)
        }
        let items = await summaries(rows.map(\.conversation))
        let next = rows.count == limit ? rows.last.flatMap { row in row.conversation.id.map { ListCursor(date: row.until, token: $0) } } : nil
        return ConversationPage(items: items, next: next)
    }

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

    /// "Send later". Same outbox message (and Message-ID) as `send`, so scheduling twice, or
    /// sending and scheduling the same draft, can never deliver it twice.
    public func scheduleSend(_ draft: ComposeDraft, at date: Date) async throws {
        await ensureStarted()
        let message = try await upsertOutgoing(draft)
        switch message.status {
        case .draft, .failed: try await engine.outbox.schedule(message.id, at: date)
        case .queued, .sending, .sent: break
        }
    }

    public func scheduledSends() async -> [OutboxItem] {
        await ensureStarted()
        let now = clock.now
        return await engine.outbox.scheduledMessages().map { message in
            OutboxItem(draft: draft(for: message.id) ?? adopt(message), state: MailboxMapping.sendState(message, isOnline: isOnline, now: now))
        }
    }

    public func cancelScheduledSend(_ id: DraftID) async -> ComposeDraft? {
        await ensureStarted()
        var outgoing = outgoingIDs[id]
        if outgoing == nil { outgoing = await engine.outbox.message(OutgoingMessageID(rawValue: id.raw))?.id }
        guard let outgoing, case .cancelled(let message)? = try? await engine.outbox.cancelSend(outgoing) else { return nil }
        let draft = adopt(message)
        continuation.yield(.outbox(OutboxItem(draft: draft, state: .queued)))
        return draft
    }

    /// Registers an outbox message this run didn't create (a scheduled send from an earlier
    /// launch) as a composer draft. Its `DraftID` reuses the outbox UUID, so it's stable.
    @discardableResult
    private func adopt(_ message: OutgoingMessage) -> ComposeDraft {
        let id = outgoingIDs.first { $0.value == message.id }?.key ?? DraftID(message.id.rawValue)
        let mode: ComposeMode = if message.inReplyTo != nil, let conversation = message.conversationID {
            .reply(ConversationKey(account: message.accountID, conversation: conversation))
        } else { .new }
        let draft = ComposeDraft(
            id: id, mode: mode, fromAccountID: message.accountID, to: message.to.map(\.description), cc: message.cc.map(\.description),
            subject: message.subject, body: message.body.plainText,
            attachments: message.attachments.map { ComposeAttachment(id: $0.id, filename: $0.filename, byteCount: Int($0.byteCount), fileURL: $0.fileURL) })
        drafts[id] = draft
        outgoingIDs[id] = message.id
        return draft
    }

    private func upsertOutgoing(_ draft: ComposeDraft) async throws -> OutgoingMessage {
        drafts[draft.id] = draft
        guard let account = try await store.account(id: draft.fromAccountID) else { throw MailDataError.rejected("Choose an account to send from.") }
        let from = EmailAddress(name: account.displayName.isEmpty ? nil : account.displayName, address: account.emailAddress)
        let thread = try await threading(for: draft.mode)
        let attachments = try stage(draft.attachments, for: draft.id)
        var content = OutgoingMessage(
            accountID: account.id, from: from,
            to: draft.to.compactMap(EmailAddress.parse), cc: draft.cc.compactMap(EmailAddress.parse),
            subject: draft.subject, body: MessageBody(plainText: draft.body), attachments: attachments,
            inReplyTo: thread.inReplyTo, references: thread.references, conversationID: thread.conversation, createdAt: Date())
        if let id = outgoingIDs[draft.id], let existing = await engine.outbox.message(id) {
            guard existing.status == .draft || existing.status == .failed else { return existing }
            content.messageIDHeader = existing.messageIDHeader
            var updated = existing
            updated.updateContent(from: content)
            return try await engine.outbox.saveDraft(updated)
        }
        let created = try await engine.outbox.createDraft(
            account: account.id, from: from, to: content.to, cc: content.cc, subject: content.subject, body: content.body,
            attachments: attachments, inReplyTo: thread.inReplyTo, references: thread.references, conversationID: thread.conversation)
        outgoingIDs[draft.id] = created.id
        return created
    }
    private var outgoingIDs: [DraftID: OutgoingMessageID] = [:]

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
            // Scheduled sends can outlive the launch that created them; adopt those.
            guard let draft = draft(for: message.id) ?? (message.scheduledSendAt != nil ? adopt(message) : nil) else { return }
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
        let keys = rows.map { ConversationKey(account: $0.accountId, conversation: ConversationID($0.providerThreadId)) }
        let snoozes = (try? await store.pendingSnoozes(keys)) ?? [:]
        return zip(rows, keys).map { row, key in
            MailboxMapping.summary(row, folders: row.id.flatMap { folders[$0] } ?? [], provider: providers[row.accountId] ?? .gmail,
                                   snoozedUntil: snoozes[key])
        }
    }

    private nonisolated func person(_ address: EmailAddress?) -> Person {
        Person(name: address?.name ?? "", email: address?.address ?? "")
    }
}
