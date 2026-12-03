import CentralStore
import CentralSync
import Foundation

/// What incoming sync reports to the data source.
public enum IncomingSyncEvent: Sendable, Hashable {
    /// Progress of the first full sync (backfill). `total` is the provider's estimate.
    case progress(AccountID, indexed: Int, total: Int)
    /// Conversations changed in the store.
    case changed(Set<ConversationKey>)
    case failed(AccountID, MailProviderError)
    case authenticationRequired(AccountID)
}

/// Pulls provider changes into CentralStore: progressive first sync (newest inbox page
/// first, then backfill), then incremental catch-up on a polling interval, on wake,
/// reconnect and whenever the sync engine asks for recovery.
///
/// Every batch is applied together with its cursor in one transaction
/// (`CentralStore.applySyncBatch`). Conversations with unsent local operations get those
/// operations re-applied on top of the fresh server state, so incoming sync never
/// visually reverts an optimistic action.
public actor MailSyncCoordinator {
    public let store: CentralStore
    private let queue: MailboxOperationQueue?
    private let pollingInterval: Duration
    private let events: Broadcaster<IncomingSyncEvent>
    private var providers: [AccountID: any MailProvider] = [:]
    private var active: [AccountID: Task<Void, Never>] = [:]
    private var rerun: Set<AccountID> = []
    private var polling: Task<Void, Never>?

    public init(store: CentralStore, queue: MailboxOperationQueue?, pollingInterval: Duration = .seconds(60),
                events: Broadcaster<IncomingSyncEvent> = Broadcaster()) {
        self.store = store
        self.queue = queue
        self.pollingInterval = pollingInterval
        self.events = events
    }

    public nonisolated var updates: Broadcaster<IncomingSyncEvent> { events }

    public func register(_ provider: any MailProvider) { providers[provider.accountID] = provider }

    /// Stops syncing the account and waits for a sync already running to wind down, so
    /// nothing it fetched lands in the store after the account's data is deleted.
    public func remove(account: AccountID) async {
        providers[account] = nil
        needsReauthentication.remove(account)
        rerun.remove(account)
        guard let task = active.removeValue(forKey: account) else { return }
        task.cancel()
        await task.value
    }

    /// Accounts whose last sync failed for lack of valid credentials. Polling and recovery
    /// skip them (each attempt would fail the same way) until `syncNow` runs after a reconnect.
    public private(set) var needsReauthentication: Set<AccountID> = []

    /// Starts periodic catch-up for every registered account (backend-free; push hints
    /// from a relay would call `syncNow` too).
    public func startPolling() {
        guard polling == nil else { return }
        let interval = pollingInterval
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.syncAll()
            }
        }
    }

    public func stop() {
        polling?.cancel()
        polling = nil
        for task in active.values { task.cancel() }
        active.removeAll()
    }

    public func syncAll() {
        for account in providers.keys where !needsReauthentication.contains(account) { syncNow(account) }
    }

    /// Runs a sync for the account, or schedules one more pass if one is already running
    /// (overlapping requests coalesce).
    public func syncNow(_ account: AccountID) {
        guard providers[account] != nil else { return }
        needsReauthentication.remove(account)
        if active[account] != nil { rerun.insert(account); return }
        active[account] = Task { [weak self] in await self?.run(account) }
    }

    /// Awaits the account's current sync, if any (tests, sign-in).
    public func waitForIdle(_ account: AccountID) async {
        while let task = active[account] { await task.value }
    }

    private func run(_ account: AccountID) async {
        repeat {
            rerun.remove(account)
            guard let provider = providers[account] else { break }
            do {
                try await synchronize(provider)
            } catch {
                let mapped = MailProviderError.classify(error)
                if mapped == .authenticationRequired {
                    needsReauthentication.insert(account)
                    events.yield(.authenticationRequired(account))
                    break
                }
                else if !(error is CancellationError) { events.yield(.failed(account, mapped)) }
            }
        } while rerun.contains(account) && !Task.isCancelled
        active[account] = nil
    }

    /// One full provider pass: folders, then the event stream from saved cursors.
    func synchronize(_ provider: any MailProvider) async throws {
        let account = provider.accountID
        try await store.upsertFolders(try await provider.folders(), accountID: account)
        let cursors = try await store.syncCursors(accountID: account)
        let sink = SyncSink(store: store, queue: queue, account: account, events: events)
        try await provider.sync(from: cursors) { event in try await sink.receive(event) }
        await sink.finish()
    }
}

/// Applies one sync run's events. Snapshot bookkeeping lives here: it's only valid for
/// a snapshot this run saw start, so a resumed or interrupted snapshot never sweeps.
private actor SyncSink {
    let store: CentralStore
    let queue: MailboxOperationQueue?
    let account: AccountID
    let events: Broadcaster<IncomingSyncEvent>
    private var seen: [String: Set<String>] = [:]
    private var lastProgress: (Int, Int)?

    init(store: CentralStore, queue: MailboxOperationQueue?, account: AccountID, events: Broadcaster<IncomingSyncEvent>) {
        self.store = store
        self.queue = queue
        self.account = account
        self.events = events
    }

    func receive(_ event: ProviderSyncEvent) async throws {
        switch event {
        case .snapshotStarted(let scope):
            seen[scope] = []
        case .batch(let batch):
            let result = try await store.applySyncBatch(batch, accountID: account, sanitizeHTML: HTMLSanitizer.sanitize)
            if seen[batch.scope] != nil { seen[batch.scope]!.formUnion(batch.upserts.map(\.providerMessageId)) }
            try await overlayPending(result.touchedConversations)
            if !result.touchedConversations.isEmpty { events.yield(.changed(result.touchedConversations)) }
            if batch.phase != .incremental {
                let total = max(batch.estimatedTotal ?? batch.processed, batch.processed)
                lastProgress = (batch.processed, total)
                events.yield(.progress(account, indexed: batch.processed, total: total))
            }
        case .snapshotCompleted(let scope):
            guard let visited = seen.removeValue(forKey: scope) else { return }
            let removed = try await store.sweepSnapshot(accountID: account, scope: scope, seenProviderIDs: visited)
            if !removed.isEmpty { events.yield(.changed(removed)) }
        }
    }

    func finish() {
        if let (_, total) = lastProgress { events.yield(.progress(account, indexed: total, total: total)) }
    }

    /// Re-applies unsent local intent on top of freshly synced server state.
    private func overlayPending(_ keys: Set<ConversationKey>) async throws {
        guard let queue, !keys.isEmpty else { return }
        var pending: [ConversationKey] = []
        for key in keys where await !queue.operations(for: key).filter(\.isActive).isEmpty { pending.append(key) }
        guard !pending.isEmpty else { return }
        let states = try await store.conversationStates(pending)
        for key in pending {
            let server = states[key]
            let merged = await queue.overlayPending(on: server, for: key)
            if merged != server { try await store.replaceConversationState(merged, for: key) }
        }
    }
}
