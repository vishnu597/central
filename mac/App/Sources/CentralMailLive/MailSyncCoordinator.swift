import CentralStore
import CentralSync
import Foundation
import os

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
/// first, then backfill), then incremental catch-up on an adaptive polling schedule
/// (`PollingPolicy`), on push hints (Gmail IMAP IDLE), on app activation, wake, reconnect
/// and whenever the sync engine asks for recovery. Every trigger goes through `syncNow`,
/// so overlapping requests for one account coalesce into at most one follow-up pass.
///
/// Every batch is applied together with its cursor in one transaction
/// (`CentralStore.applySyncBatch`). Conversations with unsent local operations get those
/// operations re-applied on top of the fresh server state, so incoming sync never
/// visually reverts an optimistic action.
public actor MailSyncCoordinator {
    private static let log = Logger(subsystem: "studio.central.mac", category: "sync")
    public let store: CentralStore
    private let queue: MailboxOperationQueue?
    public let policy: PollingPolicy
    private let now: @Sendable () -> Date
    private let events: Broadcaster<IncomingSyncEvent>
    private var providers: [AccountID: any MailProvider] = [:]
    private var active: [AccountID: Task<Void, Never>] = [:]
    private var rerun: Set<AccountID> = []
    private var polling: Task<Void, Never>?
    /// When each account's last sync pass finished.
    private var lastSync: [AccountID: Date] = [:]
    /// Provider-requested backoff (`Retry-After`) for automatic syncs.
    private var notBefore: [AccountID: Date] = [:]
    private var pushConnected: Set<AccountID> = []
    private var appActive = true

    public init(store: CentralStore, queue: MailboxOperationQueue?, policy: PollingPolicy = PollingPolicy(),
                now: @escaping @Sendable () -> Date = { Date() },
                events: Broadcaster<IncomingSyncEvent> = Broadcaster()) {
        self.store = store
        self.queue = queue
        self.policy = policy
        self.now = now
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
        lastSync[account] = nil
        notBefore[account] = nil
        pushConnected.remove(account)
        guard let task = active.removeValue(forKey: account) else { return }
        task.cancel()
        await task.value
    }

    /// Accounts whose last sync failed for lack of valid credentials. Polling, push hints and
    /// recovery skip them (each attempt would fail the same way) until `syncNow` runs after a
    /// reconnect.
    public private(set) var needsReauthentication: Set<AccountID> = []

    /// Starts adaptive catch-up for every registered account: checks every `policy.tick`
    /// which accounts are due under `PollingPolicy` and syncs those.
    public func startPolling() {
        guard polling == nil else { return }
        let tick = policy.tick
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard !Task.isCancelled else { return }
                await self?.pollDue()
            }
        }
    }

    /// Syncs every idle account whose poll is due. Accounts already syncing are skipped (not
    /// queued), so a long first sync doesn't pile up follow-up passes.
    public func pollDue() {
        let current = now()
        for account in providers.keys where active[account] == nil && !needsReauthentication.contains(account) {
            if policy.isDue(now: current, lastSync: lastSync[account], appActive: appActive,
                            pushConnected: pushConnected.contains(account), notBefore: notBefore[account]) {
                syncNow(account)
            }
        }
    }

    /// The app became active (sync now) or inactive/backgrounded (poll less often).
    public func setAppActive(_ isActive: Bool) {
        let activated = isActive && !appActive
        appActive = isActive
        if activated { syncAll() }
    }

    /// Whether a push channel (Gmail IMAP IDLE) is live for the account. While it is, polling
    /// relaxes to the policy's safety-net interval.
    public func setPushConnected(_ connected: Bool, for account: AccountID) {
        if connected { pushConnected.insert(account) } else { pushConnected.remove(account) }
    }

    /// A push channel reported a mailbox change: sync now (coalesced), unless the provider
    /// asked us to back off, in which case the next poll after `Retry-After` catches up.
    public func pushHint(_ account: AccountID) {
        if needsReauthentication.contains(account) { return }
        if let until = notBefore[account], until > now() {
            Self.log.info("push hint for \(account.rawValue, privacy: .public) deferred: backing off")
            return
        }
        Self.log.info("push hint for \(account.rawValue, privacy: .public)\(self.active[account] != nil ? " (sync running; queued rerun)" : "", privacy: .public)")
        syncNow(account)
    }

    /// The current schedule inputs for an account (diagnostics, tests).
    public func pollingState(_ account: AccountID) -> (lastSync: Date?, pushConnected: Bool, appActive: Bool, notBefore: Date?) {
        (lastSync[account], pushConnected.contains(account), appActive, notBefore[account])
    }

    public func stop() {
        polling?.cancel()
        polling = nil
        for task in active.values { task.cancel() }
        active.removeAll()
    }

    /// Syncs every account now (launch, wake, reconnect, activation). Accounts backing off
    /// after a provider `Retry-After` wait for it.
    public func syncAll() {
        let current = now()
        for account in providers.keys where !needsReauthentication.contains(account) {
            if let until = notBefore[account], until > current { continue }
            syncNow(account)
        }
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
            let started = ContinuousClock.now
            do {
                try await synchronize(provider)
                Self.log.info("sync pass for \(account.rawValue, privacy: .public) took \(String(describing: ContinuousClock.now - started), privacy: .public)")
                notBefore[account] = nil
            } catch {
                let mapped = MailProviderError.classify(error)
                if !(error is CancellationError) {
                    Self.log.error("sync pass for \(account.rawValue, privacy: .public) failed after \(String(describing: ContinuousClock.now - started), privacy: .public): \(String(describing: error), privacy: .public)")
                }
                if case .transient(_, let retryAfter?) = mapped { notBefore[account] = now().addingTimeInterval(retryAfter) }
                if mapped == .authenticationRequired {
                    needsReauthentication.insert(account)
                    events.yield(.authenticationRequired(account))
                    break
                }
                else if !(error is CancellationError) { events.yield(.failed(account, mapped)) }
            }
        } while rerun.contains(account) && !Task.isCancelled
        lastSync[account] = now()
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
