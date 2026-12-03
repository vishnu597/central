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
    /// On-device semantic index (nil when no NaturalLanguage model is available).
    let indexer: SemanticIndexer?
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
    /// Drafts open in a composer: remote edits never replace them silently.
    private var openDrafts: Set<DraftID> = []
    private var changeDebounce: Task<Void, Never>?
    private var snoozer: SnoozeScheduler?
    private var draftReconcile: Task<Void, Never>?
    private var draftStates: [DraftID: DraftSyncState] = [:]
    let draftReconcileDelay: Duration

    public init(store: CentralStore, engine: SyncEngine, router: MailProviderRouter, coordinator: MailSyncCoordinator,
                outboxDirectory: URL, indexer: SemanticIndexer? = nil,
                draftReconcileDelay: Duration = .seconds(3), clock: any SyncClock = SystemClock()) {
        self.indexer = indexer
        self.draftReconcileDelay = draftReconcileDelay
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
        var items = await summaries(rows)
        let next = rows.count == limit ? rows.last.flatMap { row in row.id.map { ListCursor(date: row.lastMessageDate, token: $0) } } : nil
        let drafts = await draftsScope(storeScope)
        if drafts.isDrafts {
            items = await mergeDrafts(items, rows: rows, account: drafts.account, firstPage: cursor == nil)
        }
        return ConversationPage(items: items, next: next)
    }

    public func conversation(_ id: ConversationKey) async throws -> ConversationDetail {
        if let draftID = id.localDraftID { return try await localDraftDetail(id, draftID: draftID) }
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

    /// Keyword results first, then semantic-only matches appended below (CentralStore keeps
    /// the shown prefix unchanged). Deterministic filters apply to both.
    public nonisolated func searchUpdates(_ query: UISearchQuery, in scope: UIScope?) -> AsyncStream<[ConversationSummary]> {
        let text = MailboxMapping.queryString(query)
        let store = store
        let semantic = indexer?.index
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await update in store.searchConversationUpdates(text, options: SearchOptions(limit: 200), semantic: semantic) {
                        let hits: [ConversationSearchHit] = switch update {
                        case .initial(let h), .refined(let h): h
                        }
                        let items = await self.summaries(hits.map(\.conversation))
                        guard !Task.isCancelled else { break }
                        continuation.yield(items)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Mailbox actions

    public func enqueue(_ operation: MailOperation) async {
        await ensureStarted()
        // Local draft rows aren't provider conversations: trashing one discards the draft;
        // other actions don't apply to drafts.
        let localDrafts = operation.conversationIDs.compactMap(\.localDraftID)
        if !localDrafts.isEmpty {
            if case .trash = operation.action { for id in localDrafts { await discardDraft(id) } }
            let rest = operation.conversationIDs.filter { $0.localDraftID == nil }
            guard !rest.isEmpty else {
                continuation.yield(.operation(operation.id, .completed))
                scheduleChanged()
                return
            }
            await enqueue(MailOperation(id: operation.id, action: operation.action, conversationIDs: rest))
            return
        }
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
    //
    // A composer draft and its outbox message share one UUID (`DraftID.raw ==
    // OutgoingMessageID.rawValue`), so a draft found in the outbox after relaunch maps straight
    // back to the composer. The outbox persists every save (SQLite, WAL, synchronous=FULL)
    // before `saveDraft` returns, and uploads the latest revision to the server in the
    // background (`Outbox` server-draft sync: coalesced, create-then-update, idempotent).

    public func saveDraft(_ draft: ComposeDraft) async throws -> Date {
        await ensureStarted()
        openDrafts.insert(draft.id)
        _ = try await upsertOutgoing(draft)
        return Date()
    }

    public func discardDraft(_ id: DraftID) async {
        await ensureStarted()
        drafts[id] = nil
        openDrafts.remove(id)
        try? await engine.outbox.discardDraft(Self.outgoingID(id))
    }

    public func draftClosed(_ id: DraftID) async {
        openDrafts.remove(id)
    }

    /// Idempotent per draft: one outbox message per composer draft, whose RFC Message-ID
    /// never changes, so retries are verified, never duplicated. A synced server draft is
    /// deleted by the outbox once the send succeeds (send, then delete: exactly one sent copy).
    public func send(_ draft: ComposeDraft) async {
        await ensureStarted()
        openDrafts.remove(draft.id)
        do {
            let message = try await upsertOutgoing(draft)
            switch message.status {
            case .draft: _ = try await engine.send(message.id, undoDelay: 0) // the UI already ran its undo-send window
            case .failed: _ = try await engine.outbox.retry(message.id)
            case .queued, .sending, .sent, .discarded: break
            }
        } catch {
            continuation.yield(.outbox(OutboxItem(draft: draft, state: .failed(reason: error.localizedDescription))))
        }
    }

    static func outgoingID(_ id: DraftID) -> OutgoingMessageID { OutgoingMessageID(rawValue: id.raw) }
    static func draftID(_ id: OutgoingMessageID) -> DraftID { DraftID(id.rawValue) }

    /// "Send later". Same outbox message (and Message-ID) as `send`, so scheduling twice, or
    /// sending and scheduling the same draft, can never deliver it twice.
    public func scheduleSend(_ draft: ComposeDraft, at date: Date) async throws {
        await ensureStarted()
        let message = try await upsertOutgoing(draft)
        switch message.status {
        case .draft, .failed: try await engine.outbox.schedule(message.id, at: date)
        case .queued, .sending, .sent, .discarded: break
        }
    }

    public func scheduledSends() async -> [OutboxItem] {
        await ensureStarted()
        let now = clock.now
        return await engine.outbox.scheduledMessages().map { message in
            OutboxItem(draft: drafts[Self.draftID(message.id)] ?? adopt(message), state: MailboxMapping.sendState(message, isOnline: isOnline, now: now))
        }
    }

    public func cancelScheduledSend(_ id: DraftID) async -> ComposeDraft? {
        await ensureStarted()
        let outgoing = Self.outgoingID(id)  // draft ID == outbox ID
        guard case .cancelled(let message)? = try? await engine.outbox.cancelSend(outgoing) else { return nil }
        let draft = adopt(message)
        continuation.yield(.outbox(OutboxItem(draft: draft, state: .queued)))
        return draft
    }

    /// Registers an outbox message this run didn't create (a scheduled send from an earlier
    /// launch) as a composer draft. Its `DraftID` reuses the outbox UUID, so it's stable.
    @discardableResult
    private func adopt(_ message: OutgoingMessage) -> ComposeDraft {
        let draft = Self.composeDraft(message)
        drafts[draft.id] = draft
        return draft
    }

    private func upsertOutgoing(_ draft: ComposeDraft) async throws -> OutgoingMessage {
        drafts[draft.id] = draft
        guard let account = try await store.account(id: draft.fromAccountID) else { throw MailDataError.rejected("Choose an account to send from.") }
        let from = try await fromAddress(for: draft, account: account)
        let id = Self.outgoingID(draft.id)
        var existing = await engine.outbox.message(id)
        if existing?.status == .discarded { existing = try await engine.outbox.restoreDiscardedDraft(id) }
        if let existing, existing.status != .draft && existing.status != .failed { return existing }
        // Keep the threading the draft started with (a reply resumed after relaunch).
        let thread = try await threading(for: draft.mode, existing: existing)
        let attachments = try stage(draft.attachments, for: draft.id)
        let context = Self.context(for: draft.mode)
        if var updated = existing {
            if updated.accountID != account.id {
                // Moved to another account: the old server copy goes; a new one is made there.
                try await engine.outbox.discardDraft(id)
                return try await create(draft, id: id, account: account.id, from: from, thread: thread, attachments: attachments, context: context)
            }
            updated.from = from
            updated.to = draft.to.compactMap(EmailAddress.parse)
            updated.cc = draft.cc.compactMap(EmailAddress.parse)
            updated.bcc = draft.bcc.compactMap(EmailAddress.parse)
            updated.subject = draft.subject
            updated.body = MessageBody(plainText: draft.body)
            updated.attachments = attachments
            updated.inReplyTo = thread.inReplyTo
            updated.references = thread.references
            updated.conversationID = thread.conversation
            updated.context = context
            return try await engine.outbox.saveDraft(updated)
        }
        return try await create(draft, id: id, account: account.id, from: from, thread: thread, attachments: attachments, context: context)
    }

    private func create(_ draft: ComposeDraft, id: OutgoingMessageID, account: AccountID, from: EmailAddress,
                        thread: (conversation: ConversationID?, inReplyTo: String?, references: [String]),
                        attachments: [OutgoingAttachment], context: DraftContext) async throws -> OutgoingMessage {
        try await engine.outbox.createDraft(
            id: id, account: account, from: from, to: draft.to.compactMap(EmailAddress.parse), cc: draft.cc.compactMap(EmailAddress.parse),
            bcc: draft.bcc.compactMap(EmailAddress.parse), subject: draft.subject, body: MessageBody(plainText: draft.body),
            attachments: attachments, inReplyTo: thread.inReplyTo, references: thread.references, conversationID: thread.conversation,
            context: context)
    }

    static func context(for mode: ComposeMode) -> DraftContext {
        switch mode {
        case .new: DraftContext(kind: .new)
        case .reply(let key): DraftContext(kind: .reply, source: key.conversation)
        case .replyAll(let key): DraftContext(kind: .replyAll, source: key.conversation)
        case .forward(let key): DraftContext(kind: .forward, source: key.conversation)
        }
    }

    static func mode(for context: DraftContext?, account: AccountID) -> ComposeMode {
        guard let context, let source = context.source else { return .new }
        let key = ConversationKey(account: account, conversation: source)
        switch context.kind {
        case .new: return .new
        case .reply: return .reply(key)
        case .replyAll: return .replyAll(key)
        case .forward: return .forward(key)
        }
    }

    /// The composer's view of an outbox draft (used to resume it after relaunch).
    static func composeDraft(_ message: OutgoingMessage) -> ComposeDraft {
        ComposeDraft(
            id: draftID(message.id), mode: mode(for: message.context, account: message.accountID), fromAccountID: message.accountID,
            to: message.to.map(\.address), cc: message.cc.map(\.address), bcc: message.bcc.map(\.address), subject: message.subject,
            body: message.body.plainText,
            attachments: message.attachments.map {
                ComposeAttachment(id: $0.id, filename: $0.filename, byteCount: Int($0.byteCount), fileURL: $0.fileURL)
            },
            // Keeps a send-as alias across relaunch; the primary address resolves to the same From.
            fromAddress: message.from.address)
    }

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
        // Draft ID == outbox ID, so the removed outbox messages name the drafts to drop.
        for message in outgoing {
            let draft = Self.draftID(message.id)
            drafts[draft] = nil
            draftStates[draft] = nil
            openDrafts.remove(draft)
        }
        for (draft, value) in drafts where value.fromAccountID == account {
            drafts[draft] = nil
            draftStates[draft] = nil
            openDrafts.remove(draft)
        }
        for (id, entry) in tracked where entry.keys.contains(where: { $0.account == account }) {
            tracked[id] = nil
            for op in entry.outstanding { operationOwner[op] = nil }
        }
        completedBatches = completedBatches.filter { !$0.value.keys.contains { $0.account == account } }
    }

    private func threading(for mode: ComposeMode, existing: OutgoingMessage?) async throws
        -> (conversation: ConversationID?, inReplyTo: String?, references: [String]) {
        if let existing, existing.inReplyTo != nil || existing.conversationID != nil {
            return (existing.conversationID, existing.inReplyTo, existing.references)
        }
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
            if source.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                // Already staged (a resumed draft).
                return OutgoingAttachment(id: attachment.id, filename: attachment.filename, mimeType: MailboxMapping.mimeType(for: source),
                                          fileURL: source, byteCount: Int64(attachment.byteCount))
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(attachment.id.uuidString + "-" + source.lastPathComponent)
            if !FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.copyItem(at: source, to: destination) }
            return OutgoingAttachment(id: attachment.id, filename: attachment.filename, mimeType: MailboxMapping.mimeType(for: source),
                                      fileURL: destination, byteCount: Int64(attachment.byteCount))
        }
    }

    // MARK: - Drafts list, resume and remote edits

    /// Local drafts shown in Drafts: still being edited here (or failed to send) and not deleted.
    private func localDrafts(account: AccountID?) async -> [OutgoingMessage] {
        await engine.outbox.allMessages().filter { message in
            (message.status == .draft || message.status == .failed) && (account == nil || message.accountID == account)
        }
    }

    /// Whether a store scope is a Drafts mailbox, and for which account (`nil` = unified).
    private func draftsScope(_ scope: StoreScope) async -> (isDrafts: Bool, account: AccountID?) {
        switch scope {
        case .role(.drafts, let account): return (true, account)
        case .folder(let id):
            guard let folder = try? await store.folder(id: id), folder.role == .drafts else { return (false, nil) }
            return (true, folder.accountId)
        default: return (false, nil)
        }
    }

    /// Merges local drafts into a Drafts page: every local draft is one row (its latest
    /// content, under a synthetic key), and server rows whose draft this Mac tracks are hidden,
    /// so a draft never shows twice. Server drafts created elsewhere show as ordinary rows.
    private func mergeDrafts(_ items: [ConversationSummary], rows: [Conversation], account: AccountID?, firstPage: Bool) async -> [ConversationSummary] {
        let all = await engine.outbox.allMessages()
        var trackedIDs = Set<String>(), trackedHeaders = Set<String>()
        for message in all {
            if let ref = message.serverDraft?.ref { trackedIDs.insert(ref.messageID); trackedIDs.insert(ref.draftID) }
            trackedHeaders.insert(message.draftMessageIDHeader)
        }
        var hidden = Set<ConversationKey>()
        for row in rows {
            guard let rowID = row.id, let messages = try? await store.messages(conversationID: rowID) else { continue }
            let draftMessages = messages.filter(\.isDraft)
            guard !draftMessages.isEmpty else { continue }
            if draftMessages.allSatisfy({ trackedIDs.contains($0.providerMessageId) || ($0.rfc822MessageId.map(trackedHeaders.contains) ?? false) }) {
                hidden.insert(ConversationKey(account: row.accountId, conversation: ConversationID(row.providerThreadId)))
            }
        }
        var merged = items.filter { !hidden.contains($0.id) }
        if firstPage {
            let locals = all.filter { ($0.status == .draft || $0.status == .failed) && (account == nil || $0.accountID == account) }
            merged += locals.map(Self.summary)
            merged.sort { $0.date > $1.date }
        }
        return merged
    }

    static func summary(_ message: OutgoingMessage) -> ConversationSummary {
        let recipients = message.to.isEmpty ? message.cc : message.to
        let snippet = message.body.plainText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return ConversationSummary(
            id: .localDraft(draftID(message.id), account: message.accountID), accountID: message.accountID,
            subject: message.subject.isEmpty ? "(no subject)" : message.subject, snippet: String(snippet.prefix(200)),
            participants: recipients.map { Person(name: $0.name ?? "", email: $0.address) }, date: message.updatedAt,
            messageCount: 1, isUnread: false, isStarred: false, hasAttachments: !message.attachments.isEmpty,
            mailboxIDs: [], labelIDs: [], userReplied: false)
    }

    /// The reader's view of a local draft row.
    private func localDraftDetail(_ key: ConversationKey, draftID: DraftID) async throws -> ConversationDetail {
        guard let message = await engine.outbox.message(Self.outgoingID(draftID)),
              message.status == .draft || message.status == .failed else { throw MailDataError.notFound }
        let summary = Self.summary(message)
        let html = HTMLSanitizer.html(fromPlainText: message.body.plainText)
        let detail = MessageDetail(
            id: MessageID(key.conversation.rawValue), from: person(message.from), to: message.to.map(person), cc: message.cc.map(person),
            date: message.updatedAt, html: html, preview: summary.snippet,
            attachments: message.attachments.map { AttachmentSummary(id: AttachmentID("draft:" + $0.id.uuidString), filename: $0.filename,
                                                                     byteCount: Int($0.byteCount), mimeType: $0.mimeType) },
            hasRemoteContent: false, isDesigned: false, isFromUser: true)
        return ConversationDetail(summary: summary, messages: [detail])
    }

    public func resumeDraft(_ conversation: ConversationKey) async -> ComposeDraft? {
        await ensureStarted()
        let draft: ComposeDraft?
        if let id = conversation.localDraftID {
            draft = await engine.outbox.message(Self.outgoingID(id)).flatMap { m in
                m.status == .draft || m.status == .failed ? Self.composeDraft(m) : nil
            }
        } else {
            draft = await importServerDraft(in: conversation)
        }
        if let draft { openDrafts.insert(draft.id); drafts[draft.id] = draft }
        return draft
    }

    /// Opens a server draft from a store row: the tracked local draft if there is one,
    /// otherwise the server draft is fetched (attachments included) and adopted locally.
    private func importServerDraft(in key: ConversationKey) async -> ComposeDraft? {
        guard let row = try? await store.conversation(key: key), let rowID = row.id,
              let draftMessage = (try? await store.messages(conversationID: rowID))?.last(where: \.isDraft) else { return nil }
        if let tracked = await engine.outbox.trackedDraft(account: key.account, serverDraftID: draftMessage.providerMessageId,
                                                          serverMessageID: draftMessage.providerMessageId),
           tracked.status == .draft || tracked.status == .failed {
            return Self.composeDraft(tracked)
        }
        guard let provider = await router.provider(for: key.account), let account = try? await store.account(id: key.account) else { return nil }
        do {
            // Gmail addresses drafts by draft id, not message id: find it in the listing.
            let refs = try await provider.drafts()
            guard let ref = refs.first(where: { $0.messageID == draftMessage.providerMessageId || $0.draftID == draftMessage.providerMessageId })
            else { return nil }
            let remote = try await provider.draft(id: ref.draftID)
            let attachments = await stageRemoteAttachments(remote, provider: provider, draftKey: ref.draftID)
            let from = EmailAddress(name: account.displayName.isEmpty ? nil : account.displayName, address: account.emailAddress)
            let adopted = try await engine.outbox.adoptRemoteDraft(remote, account: key.account, from: from, attachments: attachments)
            scheduleChanged()
            return Self.composeDraft(adopted)
        } catch {
            return nil
        }
    }

    /// Downloads a server draft's attachments into the outbox directory so later uploads keep them.
    private func stageRemoteAttachments(_ remote: RemoteDraft, provider: any MailProvider, draftKey: String) async -> [OutgoingAttachment] {
        var staged: [OutgoingAttachment] = []
        let safeKey = String(draftKey.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.prefix(64))
        let directory = outboxDirectory.appendingPathComponent("remote-" + safeKey, isDirectory: true)
        for attachment in remote.message.attachments where !attachment.isInline {
            guard let data = try? await provider.attachment(providerMessageID: remote.ref.messageID,
                                                            providerAttachmentID: attachment.providerAttachmentId) else { continue }
            let id = UUID()
            let name = attachment.filename.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            let url = directory.appendingPathComponent(id.uuidString + "-" + (name.isEmpty ? "attachment" : name))
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch { continue }
            staged.append(OutgoingAttachment(id: id, filename: attachment.filename, mimeType: attachment.mimeType,
                                             fileURL: url, byteCount: Int64(data.count)))
        }
        return staged
    }

    /// Throttled: after incoming sync changes, compare server drafts with local ones.
    private func scheduleDraftReconcile() {
        guard draftReconcile == nil else { return }
        draftReconcile = Task {
            try? await Task.sleep(for: draftReconcileDelay)
            await reconcileDrafts()
            draftReconcile = nil
        }
    }

    /// Applies the outbox's last-writer rules (see `Outbox.reconcileServerDrafts`) for every
    /// account, fetching server content where a draft changed elsewhere.
    public func reconcileDrafts() async {
        await ensureStarted()
        for account in await router.accounts {
            guard let provider = await router.provider(for: account) else { continue }
            let listedAt = Date()
            guard let refs = try? await provider.drafts() else { continue }
            let open = Set(openDrafts.map(Self.outgoingID))
            let plan = await engine.outbox.reconcileServerDrafts(account: account, remote: refs, listedAt: listedAt, open: open)
            guard !plan.isEmpty else { continue }
            let from = (try? await store.account(id: account)).map {
                EmailAddress(name: $0.displayName.isEmpty ? nil : $0.displayName, address: $0.emailAddress)
            } ?? EmailAddress(account.rawValue)
            for id in plan.removed {
                continuation.yield(.draftChangedElsewhere(Self.draftID(id), nil, keptBoth: false))
            }
            for id in plan.changedRemotely + plan.conflicts {
                guard let draftID = await engine.outbox.message(id)?.serverDraft?.ref?.draftID,
                      let remote = try? await provider.draft(id: draftID) else { continue }
                let attachments = await stageRemoteAttachments(remote, provider: provider, draftKey: draftID)
                if plan.conflicts.contains(id) {
                    guard (try? await engine.outbox.forkConflictedDraft(id, remote: remote, from: from, attachments: attachments)) != nil else { continue }
                    continuation.yield(.draftChangedElsewhere(Self.draftID(id), nil, keptBoth: true))
                } else if let adopted = try? await engine.outbox.adoptRemoteDraft(remote, into: id, account: account, from: from,
                                                                                    attachments: attachments) {
                    continuation.yield(.draftChangedElsewhere(Self.draftID(id), Self.composeDraft(adopted), keptBoth: false))
                }
            }
            scheduleChanged()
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
        if let indexer {
            let continuation = continuation
            Task {
                for await p in indexer.progress {
                    continuation.yield(.searchIndex(SearchIndexProgress(indexed: p.indexed, total: p.total)))
                }
            }
            await indexer.schedule()
        }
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
            switch message.status {
            case .draft:
                // Saving and server sync of a draft, not a send.
                let state = MailboxMapping.draftSyncState(message)
                let id = Self.draftID(message.id)
                if draftStates.updateValue(state, forKey: id) != state { scheduleDraftListChanged() }
                continuation.yield(.draftSync(id, state))
                return
            case .discarded:
                return
            default:
                break
            }
            // Scheduled sends can outlive the launch that created them; adopt those.
            let draft = drafts[Self.draftID(message.id)] ?? (message.scheduledSendAt != nil ? adopt(message) : draft(for: message.id))
            continuation.yield(.outbox(OutboxItem(draft: draft, state: MailboxMapping.sendState(message, isOnline: isOnline))))
            if message.status == .sent { drafts[draft.id] = nil }
        case .outgoingDiscarded:
            scheduleDraftListChanged()
        case .operationEnqueued, .suspended, .resumed, .recoveryRequested, .persistenceError:
            break
        }
    }

    private func draft(for id: OutgoingMessageID) -> ComposeDraft {
        drafts[Self.draftID(id)] ?? ComposeDraft(id: Self.draftID(id), mode: .new, fromAccountID: AccountID("unknown"))
    }

    /// Draft rows change with saves; refresh a visible Drafts list (coalesced with other changes).
    private func scheduleDraftListChanged() {
        scheduleChanged()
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
            if let indexer { Task { await indexer.schedule() } }
            scheduleDraftReconcile()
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
