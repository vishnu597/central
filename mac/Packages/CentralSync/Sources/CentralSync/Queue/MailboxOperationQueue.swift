import CentralCore
import Foundation

public enum MailboxQueueError: Error, Sendable, Hashable {
    case notStarted
    case operationNotFound(OperationID)
    case operationNotFailed(OperationID)
}

/// Returned from `enqueue`: everything the UI needs to show the change and offer undo.
public struct EnqueueReceipt: Sendable, Hashable {
    public let batchID: BatchID
    public let action: MailboxAction
    /// Operations that will (eventually) reach the provider, keyed by conversation.
    public let operationIDs: [ConversationKey: OperationID]
    /// Conversations whose local state changed.
    public let appliedKeys: [ConversationKey]
    /// Conversations already in the requested state (nothing to do).
    public let skippedKeys: [ConversationKey]
    /// Conversations where this action cancelled an unsent earlier action: no network call.
    public let cancelledOutKeys: [ConversationKey]
    /// Wall time from call to local acknowledgement.
    public let acknowledgedIn: Duration
    /// `nil` if nothing changed.
    public let undoRecord: MailboxUndoRecord?
}

/// What's needed to undo one user gesture.
public struct MailboxUndoRecord: Sendable, Hashable {
    public let batchID: BatchID
    public let action: MailboxAction
    public let keys: [ConversationKey]
    /// Local state of each key before the gesture.
    public let priorStates: [ConversationKey: ConversationState]
    public let operationIDs: [ConversationKey: OperationID]
    public let createdAt: Date

    public var title: String { "Undo \(action.displayName)" }
}

public struct MailboxUndoOutcome: Sendable, Hashable {
    /// Keys whose effect was reverted (locally immediately, remotely via cancellation or inverse op).
    public var revertedKeys: [ConversationKey] = []
    /// Keys reverted without any network call because their operation hadn't been sent.
    public var cancelledBeforeSendKeys: [ConversationKey] = []
    /// Keys that couldn't be reverted (e.g. a permanent delete that already reached the server).
    public var notUndoableKeys: [ConversationKey] = []
}

public struct QueueProcessReport: Sendable, Hashable {
    public var sent = 0
    public var completed = 0
    public var retried = 0
    public var failed = 0
    public var conflictsResolved = 0
    public var encounteredOffline = false
    public var authenticationRequired: Set<AccountID> = []
}

/// Durable, optimistic mailbox operation queue.
///
/// - `enqueue` reads prior local state, coalesces against unsent operations, persists
///   (durable before acknowledging), applies locally, and returns — never touching the
///   network.
/// - `processDue` sends eligible operations: at most one in flight per conversation, in
///   enqueue order; independent conversations are batched by (account, action) and run
///   concurrently.
public actor MailboxOperationQueue {
    public struct Configuration: Sendable {
        /// How long undoable operations wait before being sent (cancellable for free).
        public var undoGraceWindow: TimeInterval = 5
        public var retryPolicy = RetryPolicy()
        public var maxBatchSize = 50
        public var maxConcurrentRequests = 4
        /// Retry delay after an `.offline` provider error (no attempt consumed).
        public var offlineRetryDelay: TimeInterval = 5
        /// Re-apply pending operations to the local store on launch, in case the app died
        /// between persisting an operation and applying it (or the store was rebuilt).
        public var reapplyPendingOnStart = true
        public var recentlyCompletedLimit = 200

        public init() {}
    }

    public nonisolated let configuration: Configuration
    public nonisolated let events: Broadcaster<SyncEvent>

    private let persistence: any OperationPersistence
    private let local: any LocalMailboxApplying
    private let provider: any MailProviderClient
    private let clock: any SyncClock
    private let resolver: any ConflictResolving
    private let random: RandomSource

    private var operations: [OperationID: MailboxOperation] = [:]
    private var nextSequence: Int64 = 1
    private var isStarted = false
    public private(set) var isPaused = false
    public private(set) var suspendedAccounts: Set<AccountID> = []
    /// Accounts removed while this queue runs; late writes for them are discarded.
    private var removedAccounts: Set<AccountID> = []
    private var isProcessing = false
    private var recentlyCompleted: [MailboxOperation] = []
    private var workAvailable: (@Sendable () -> Void)?
    /// Serializes local read-modify-write sequences (enqueue, undo, result handling).
    private let mutationLock = AsyncLock()

    public init(
        persistence: any OperationPersistence,
        local: any LocalMailboxApplying,
        provider: any MailProviderClient,
        clock: any SyncClock = SystemClock(),
        configuration: Configuration = Configuration(),
        resolver: any ConflictResolving = DefaultConflictResolver(),
        random: RandomSource = .system,
        events: Broadcaster<SyncEvent> = Broadcaster()
    ) {
        self.persistence = persistence
        self.local = local
        self.provider = provider
        self.clock = clock
        self.configuration = configuration
        self.resolver = resolver
        self.random = random
        self.events = events
    }

    /// Called whenever new work may be eligible (enqueue, resume, retry). The engine
    /// uses it to wake its run loop.
    public func setWorkAvailableHandler(_ handler: (@Sendable () -> Void)?) {
        workAvailable = handler
    }

    // MARK: - Lifecycle

    /// Loads persisted operations. Anything `inFlight` at the time of a crash is reset to
    /// `pending`; mailbox actions are absolute, so re-sending is safe.
    public func start() async throws {
        guard !isStarted else { return }
        await mutationLock.lock()
        defer { mutationLock.unlock() }

        let loaded = try persistence.loadOperations()
        var resets: [MailboxOperation] = []
        var stale: [OperationID] = []
        for var operation in loaded {
            switch operation.status {
            case .completed:
                stale.append(operation.id)
                continue
            case .inFlight:
                operation.status = .pending
                resets.append(operation)
            case .pending, .failed:
                break
            }
            operations[operation.id] = operation
        }
        try persistence.saveOperations(resets, deleting: stale)
        nextSequence = (loaded.map(\.sequence).max() ?? 0) + 1
        isStarted = true

        if configuration.reapplyPendingOnStart {
            for operation in orderedOperations() where operation.isActive {
                try? await local.apply(operation.action, to: [operation.key])
            }
        }
        signalWork()
    }

    public func pause() { isPaused = true }

    public func resume() {
        isPaused = false
        signalWork()
    }

    /// Stop sending for one account (e.g. its token expired) without blocking others.
    public func suspend(account: AccountID) { suspendedAccounts.insert(account) }

    public func resume(account: AccountID) {
        suspendedAccounts.remove(account)
        signalWork()
    }

    // MARK: - Enqueue

    @discardableResult
    public func enqueue(
        _ action: MailboxAction,
        on keys: [ConversationKey],
        undoable: Bool = true
    ) async throws -> EnqueueReceipt {
        guard isStarted else { throw MailboxQueueError.notStarted }
        await mutationLock.lock()
        defer { mutationLock.unlock() }
        let grace = undoable ? configuration.undoGraceWindow : 0
        return try await enqueueLocked(action, on: keys, graceWindow: grace, origin: .user)
    }

    private func enqueueLocked(
        _ action: MailboxAction,
        on keys: [ConversationKey],
        graceWindow: TimeInterval,
        origin: OperationOrigin
    ) async throws -> EnqueueReceipt {
        let started = ContinuousClock.now
        let uniqueKeys = keys.uniqued()
        let batchID = BatchID()
        let priors = uniqueKeys.isEmpty ? [:] : try await local.states(for: uniqueKeys)
        let now = clock.now

        var working = operations
        var upserts: [MailboxOperation] = []
        var removed: [MailboxOperation] = []
        var created: [ConversationKey: OperationID] = [:]
        var applied: [ConversationKey] = []
        var skipped: [ConversationKey] = []
        var cancelledOut: [ConversationKey] = []
        var coalescedInto: [(OperationID, ConversationKey)] = []
        var sequence = nextSequence

        for key in uniqueKeys {
            let prior = priors[key]
            if let prior, action.applied(to: prior) == prior {
                skipped.append(key)
                continue
            }
            applied.append(key)
            var operationPrior = prior

            if action.dimension.isCoalescable {
                let sameDimension = working.values
                    .filter { $0.key == key && $0.action.dimension == action.dimension && $0.status != .completed }
                    .sorted { $0.sequence < $1.sequence }
                // Failed operations in this dimension are obsolete once the user acts again.
                for obsolete in sameDimension where obsolete.status == .failed {
                    working[obsolete.id] = nil
                    removed.append(obsolete)
                }
                if let latest = sameDimension.last, latest.status == .pending {
                    // Supersede the unsent operation; inherit its prior state so the net
                    // effect is computed against what the server last saw.
                    working[latest.id] = nil
                    removed.append(latest)
                    operationPrior = latest.priorState
                    if latest.attempts == 0, let basePrior = latest.priorState,
                        action.applied(to: basePrior) == basePrior
                    {
                        // read → unread with nothing sent: the two cancel out entirely.
                        cancelledOut.append(key)
                        coalescedInto.append((latest.id, key))
                        continue
                    }
                    coalescedInto.append((latest.id, key))
                }
            }

            let operation = MailboxOperation(
                batchID: batchID,
                sequence: sequence,
                key: key,
                action: action,
                priorState: operationPrior,
                origin: origin,
                createdAt: now,
                notBefore: now.addingTimeInterval(graceWindow),
                nextAttemptAt: now
            )
            sequence += 1
            working[operation.id] = operation
            upserts.append(operation)
            created[key] = operation.id
        }

        // Durable before acknowledging.
        try persistence.saveOperations(upserts, deleting: removed.map(\.id))
        nextSequence = sequence
        operations = working

        if !applied.isEmpty {
            do {
                try await local.apply(action, to: applied)
            } catch {
                // Roll back the queue so local and queued state stay consistent.
                for id in created.values { operations[id] = nil }
                for operation in removed { operations[operation.id] = operation }
                try? persistence.saveOperations(removed, deleting: Array(created.values))
                throw error
            }
        }

        for (oldID, key) in coalescedInto {
            events.yield(.operationCoalesced(oldID, into: created[key]))
        }
        for operation in upserts { events.yield(.operationEnqueued(operation)) }
        if !upserts.isEmpty { signalWork() }

        let record: MailboxUndoRecord? =
            applied.isEmpty
            ? nil
            : MailboxUndoRecord(
                batchID: batchID,
                action: action,
                keys: applied,
                priorStates: priors.filter { applied.contains($0.key) },
                operationIDs: created,
                createdAt: now
            )
        return EnqueueReceipt(
            batchID: batchID,
            action: action,
            operationIDs: created,
            appliedKeys: applied,
            skippedKeys: skipped,
            cancelledOutKeys: cancelledOut,
            acknowledgedIn: ContinuousClock.now - started,
            undoRecord: record
        )
    }

    // MARK: - Undo

    /// Reverts a gesture. Inverse actions go through normal enqueue + coalescing, so an
    /// operation still inside its grace window is cancelled with no network call, and one
    /// already sent gets an inverse operation. Permanent deletes are only revertible
    /// before they're sent.
    public func undo(_ record: MailboxUndoRecord) async throws -> MailboxUndoOutcome {
        guard isStarted else { throw MailboxQueueError.notStarted }
        await mutationLock.lock()
        defer { mutationLock.unlock() }

        var outcome = MailboxUndoOutcome()
        var inverseGroups: [MailboxAction: [ConversationKey]] = [:]
        var inverseOrder: [MailboxAction] = []

        for key in record.keys {
            let prior = record.priorStates[key]
            if let inverse = record.action.inverse(restoring: prior) {
                if inverseGroups[inverse] == nil { inverseOrder.append(inverse) }
                inverseGroups[inverse, default: []].append(key)
                continue
            }
            // No inverse: only cancellable while unsent.
            if let id = record.operationIDs[key], let operation = operations[id],
                operation.status == .pending, operation.attempts == 0, let prior
            {
                operations[id] = nil
                try persistence.saveOperations([], deleting: [id])
                try await local.replaceState(overlayPending(on: prior, for: key), for: key)
                events.yield(.operationCoalesced(id, into: nil))
                outcome.revertedKeys.append(key)
                outcome.cancelledBeforeSendKeys.append(key)
            } else {
                outcome.notUndoableKeys.append(key)
            }
        }

        for inverse in inverseOrder {
            let keys = inverseGroups[inverse] ?? []
            let receipt = try await enqueueLocked(inverse, on: keys, graceWindow: 0, origin: .undo)
            outcome.revertedKeys += keys
            outcome.cancelledBeforeSendKeys += receipt.cancelledOutKeys
        }
        return outcome
    }

    // MARK: - Processing

    /// Sends every eligible operation, handling results, until nothing more is eligible
    /// right now. Safe to call repeatedly; concurrent calls coalesce.
    @discardableResult
    public func processDue() async -> QueueProcessReport {
        var report = QueueProcessReport()
        guard isStarted, !isPaused, !isProcessing else { return report }
        isProcessing = true
        defer { isProcessing = false }

        var passes = 0
        while !isPaused, passes < 1_000 {
            passes += 1
            let ready = readyOperations(at: clock.now)
            if ready.isEmpty { break }

            var inFlight: [MailboxOperation] = []
            for var operation in ready {
                operation.status = .inFlight
                operations[operation.id] = operation
                inFlight.append(operation)
            }
            persist(inFlight)

            let batches = makeBatches(ready)
            report.sent += ready.count
            let outcomes = await Self.execute(
                batches, provider: provider, maxConcurrent: max(1, configuration.maxConcurrentRequests))

            await mutationLock.lock()
            for (id, result) in outcomes {
                await handle(id, result, report: &report)
            }
            mutationLock.unlock()
            if report.encounteredOffline { break }
        }
        return report
    }

    /// The earliest instant a pending operation becomes eligible (for scheduling a wake-up).
    public func nextEligibleDate() -> Date? {
        operations.values
            .filter { $0.status == .pending && !suspendedAccounts.contains($0.key.account) }
            .map(\.eligibleAt)
            .min()
    }

    private func readyOperations(at now: Date) -> [MailboxOperation] {
        var blocked = Set<ConversationKey>()
        var ready: [MailboxOperation] = []
        for operation in orderedOperations() where operation.isActive {
            // Only the oldest active operation per conversation may run.
            guard blocked.insert(operation.key).inserted else { continue }
            guard operation.status == .pending,
                !suspendedAccounts.contains(operation.key.account),
                operation.eligibleAt <= now
            else { continue }
            ready.append(operation)
        }
        return ready
    }

    struct RemoteBatch: Sendable {
        struct Item: Sendable {
            let operation: OperationID
            let conversation: ConversationID
        }

        let account: AccountID
        let action: MailboxAction
        var items: [Item]
    }

    private func makeBatches(_ ready: [MailboxOperation]) -> [RemoteBatch] {
        struct GroupKey: Hashable {
            let account: AccountID
            let action: MailboxAction
        }
        var order: [GroupKey] = []
        var groups: [GroupKey: [RemoteBatch.Item]] = [:]
        for operation in ready {
            let key = GroupKey(account: operation.key.account, action: operation.action)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(.init(operation: operation.id, conversation: operation.key.conversation))
        }
        let size = max(1, configuration.maxBatchSize)
        return order.flatMap { key in
            let items = groups[key] ?? []
            return stride(from: 0, to: items.count, by: size).map { start in
                RemoteBatch(
                    account: key.account, action: key.action,
                    items: Array(items[start..<min(start + size, items.count)]))
            }
        }
    }

    typealias Outcome = (OperationID, Result<Void, MailProviderError>)

    private static func execute(
        _ batches: [RemoteBatch], provider: any MailProviderClient, maxConcurrent: Int
    ) async -> [Outcome] {
        await withTaskGroup(of: [Outcome].self) { group in
            var results: [Outcome] = []
            var index = 0
            while index < batches.count, index < maxConcurrent {
                let batch = batches[index]
                group.addTask { await run(batch, provider: provider) }
                index += 1
            }
            while let finished = await group.next() {
                results += finished
                if index < batches.count {
                    let batch = batches[index]
                    group.addTask { await run(batch, provider: provider) }
                    index += 1
                }
            }
            return results
        }
    }

    private static func run(_ batch: RemoteBatch, provider: any MailProviderClient) async -> [Outcome] {
        do {
            try await provider.perform(batch.action, on: batch.items.map(\.conversation), account: batch.account)
            return batch.items.map { ($0.operation, .success(())) }
        } catch {
            let classified = MailProviderError.classify(error)
            if batch.items.count == 1 || classified.affectsWholeBatch {
                return batch.items.map { ($0.operation, .failure(classified)) }
            }
            // Item-specific failure inside a batch: isolate it.
            var results: [Outcome] = []
            for item in batch.items {
                do {
                    try await provider.perform(batch.action, on: [item.conversation], account: batch.account)
                    results.append((item.operation, .success(())))
                } catch {
                    results.append((item.operation, .failure(MailProviderError.classify(error))))
                }
            }
            return results
        }
    }

    private func handle(
        _ id: OperationID, _ result: Result<Void, MailProviderError>, report: inout QueueProcessReport
    ) async {
        guard var operation = operations[id] else { return }
        switch result {
        case .success:
            complete(operation)
            report.completed += 1
        case .failure(let error):
            operation.lastError = error.description
            switch error {
            case .offline:
                operation.status = .pending
                operation.nextAttemptAt = clock.now.addingTimeInterval(configuration.offlineRetryDelay)
                store(operation)
                report.encounteredOffline = true
            case .timedOut:
                await scheduleRetry(operation, retryAfter: nil, report: &report)
            case .transient(_, let retryAfter):
                await scheduleRetry(operation, retryAfter: retryAfter, report: &report)
            case .authenticationRequired:
                operation.status = .pending
                store(operation)
                if suspendedAccounts.insert(operation.key.account).inserted {
                    events.yield(.authenticationRequired(operation.key.account))
                }
                report.authenticationRequired.insert(operation.key.account)
            case .notFound:
                await apply(resolver.resolve(operation, conflict: .notFound), to: operation, report: &report)
            case .conflict(let serverState):
                await apply(
                    resolver.resolve(operation, conflict: .stateMismatch(serverState: serverState)),
                    to: operation, report: &report)
            case .permanent(let reason):
                await fail(operation, reason: reason, report: &report)
            }
        }
    }

    private func apply(
        _ resolution: ConflictResolution, to operation: MailboxOperation, report: inout QueueProcessReport
    ) async {
        switch resolution {
        case .retry:
            await scheduleRetry(operation, retryAfter: nil, report: &report)
        case .treatAsCompleted:
            complete(operation)
            report.completed += 1
        case .fail(let reason):
            await fail(operation, reason: reason, report: &report)
        case .acceptServer(let serverState):
            operations[operation.id] = nil
            persist([], deleting: [operation.id])
            let merged = overlayPending(on: serverState, for: operation.key)
            do {
                try await local.replaceState(merged, for: operation.key)
            } catch {
                events.yield(.persistenceError("reconcile \(operation.key): \(error)"))
            }
            events.yield(.conflictResolved(operation.key, serverState: serverState))
            report.conflictsResolved += 1
        }
    }

    private func scheduleRetry(
        _ operation: MailboxOperation, retryAfter: TimeInterval?, report: inout QueueProcessReport
    ) async {
        var operation = operation
        operation.attempts += 1
        let policy = configuration.retryPolicy
        if operation.attempts >= policy.maxAttempts {
            await fail(
                operation,
                reason: "Gave up after \(operation.attempts) attempts: \(operation.lastError ?? "unknown error")",
                report: &report)
            return
        }
        let backoff = policy.delay(afterAttempt: operation.attempts, unitRandom: random.next())
        operation.status = .pending
        operation.nextAttemptAt = clock.now.addingTimeInterval(max(retryAfter ?? 0, backoff))
        store(operation)
        events.yield(.operationRetryScheduled(operation))
        report.retried += 1
    }

    private func fail(_ operation: MailboxOperation, reason: String, report: inout QueueProcessReport) async {
        var operation = operation
        operation.status = .failed
        operation.failureReason = reason
        store(operation)

        // Roll back the optimistic change unless a newer action already superseded it.
        let superseded = operations.values.contains {
            $0.key == operation.key && $0.isActive && $0.sequence > operation.sequence
                && $0.action.dimension == operation.action.dimension
        }
        if !superseded {
            do {
                if operation.action == .deletePermanently {
                    if let prior = operation.priorState {
                        try await local.replaceState(overlayPending(on: prior, for: operation.key), for: operation.key)
                    }
                } else if let inverse = operation.action.inverse(restoring: operation.priorState) {
                    try await local.apply(inverse, to: [operation.key])
                }
            } catch {
                events.yield(.persistenceError("rollback \(operation.key): \(error)"))
            }
        }
        events.yield(.operationFailed(operation))
        report.failed += 1
    }

    private func complete(_ operation: MailboxOperation) {
        operations[operation.id] = nil
        persist([], deleting: [operation.id])
        var done = operation
        done.status = .completed
        recentlyCompleted.append(done)
        if recentlyCompleted.count > configuration.recentlyCompletedLimit {
            recentlyCompleted.removeFirst(recentlyCompleted.count - configuration.recentlyCompletedLimit)
        }
        events.yield(.operationCompleted(done))
    }

    // MARK: - Failed operation management

    /// Re-queue a failed operation (re-applies it locally).
    public func retry(_ id: OperationID) async throws {
        guard isStarted else { throw MailboxQueueError.notStarted }
        await mutationLock.lock()
        defer { mutationLock.unlock() }
        guard var operation = operations[id] else { throw MailboxQueueError.operationNotFound(id) }
        guard operation.status == .failed else { throw MailboxQueueError.operationNotFailed(id) }
        let now = clock.now
        operation.status = .pending
        operation.attempts = 0
        operation.failureReason = nil
        operation.lastError = nil
        operation.origin = .retry
        operation.notBefore = now
        operation.nextAttemptAt = now
        operation.sequence = nextSequence
        nextSequence += 1
        try persistence.saveOperations([operation], deleting: [])
        operations[id] = operation
        try await local.apply(operation.action, to: [operation.key])
        events.yield(.operationEnqueued(operation))
        signalWork()
    }

    /// Forget a failed operation (its local effect was already rolled back).
    public func discardFailed(_ id: OperationID) throws {
        guard let operation = operations[id] else { throw MailboxQueueError.operationNotFound(id) }
        guard operation.status == .failed else { throw MailboxQueueError.operationNotFailed(id) }
        try persistence.saveOperations([], deleting: [id])
        operations[id] = nil
        events.yield(.operationDiscarded(id))
    }

    // MARK: - Reconciliation helpers

    /// Applies this conversation's pending/in-flight operations on top of `serverState`.
    /// The store calls this when incoming sync (history/delta) delivers a server state,
    /// so unsent local intent isn't visually reverted while the queue drains.
    public func overlayPending(on serverState: ConversationState?, for key: ConversationKey) -> ConversationState? {
        orderedOperations()
            .filter { $0.key == key && $0.isActive }
            .reduce(serverState) { state, operation in operation.action.applied(to: state) }
    }

    // MARK: - Queries

    public func operation(_ id: OperationID) -> MailboxOperation? { operations[id] }

    public func allOperations() -> [MailboxOperation] { orderedOperations() }

    public func operations(for key: ConversationKey) -> [MailboxOperation] {
        orderedOperations().filter { $0.key == key }
    }

    public func failedOperations() -> [MailboxOperation] {
        orderedOperations().filter { $0.status == .failed }
    }

    public var activeCount: Int { operations.values.filter(\.isActive).count }

    public func recentlyCompletedOperations() -> [MailboxOperation] { recentlyCompleted }

    // MARK: - Account removal

    /// Forgets every operation for `account` (pending, in flight, failed) and its
    /// persisted rows. In-flight results that land afterwards are dropped, not re-saved.
    /// Local effects are not rolled back: the account's local data is being deleted.
    @discardableResult
    public func removeOperations(for account: AccountID) async throws -> [OperationID] {
        await mutationLock.lock()
        defer { mutationLock.unlock() }
        removedAccounts.insert(account)
        let ids = operations.values.filter { $0.key.account == account }.map(\.id)
        try persistence.saveOperations([], deleting: ids)
        for id in ids { operations[id] = nil }
        recentlyCompleted.removeAll { $0.key.account == account }
        suspendedAccounts.remove(account)
        return ids
    }

    /// Lets a removed account's address be added again later.
    public func allowAccount(_ account: AccountID) { removedAccounts.remove(account) }

    // MARK: - Internals

    private func orderedOperations() -> [MailboxOperation] {
        operations.values.sorted { $0.sequence < $1.sequence }
    }

    private func store(_ operation: MailboxOperation) {
        guard !removedAccounts.contains(operation.key.account) else { return }
        operations[operation.id] = operation
        persist([operation])
    }

    private func persist(_ upserts: [MailboxOperation], deleting deletions: [OperationID] = []) {
        let upserts = upserts.filter { !removedAccounts.contains($0.key.account) }
        do {
            try persistence.saveOperations(upserts, deleting: deletions)
        } catch {
            events.yield(.persistenceError("operations: \(error)"))
        }
    }

    private func signalWork() {
        workAvailable?()
    }
}
