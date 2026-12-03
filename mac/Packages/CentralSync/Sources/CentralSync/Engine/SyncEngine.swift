import CentralCore
import Foundation

/// Facade the app talks to: owns the operation queue, the outbox and the undo stack,
/// and drives them from connectivity, sleep/wake and a timer-based run loop.
///
/// ```swift
/// let engine = SyncEngine.make(
///     persistence: try SQLiteOperationPersistence(url: supportDir.appending(path: "sync.sqlite")),
///     local: store,                 // LocalMailboxApplying
///     provider: providerRouter,     // MailProviderClient (routes by account)
///     reachability: NetworkPathReachability(),
///     lifecycle: WorkspaceLifecycleMonitor(),
///     recovery: { reason in await syncCoordinator.catchUp(reason) })
/// try await engine.start()
/// let receipt = try await engine.perform(.archive, on: selection)   // < 50 ms, offline-safe
/// ```
public actor SyncEngine {
    public nonisolated let queue: MailboxOperationQueue
    public nonisolated let outbox: Outbox
    public nonisolated let events: Broadcaster<SyncEvent>

    public typealias RecoveryHandler = @Sendable (RecoveryReason) async -> Void

    private let reachability: any ReachabilityMonitoring
    private let lifecycle: (any LifecycleMonitoring)?
    private let clock: any SyncClock
    private let recovery: RecoveryHandler
    private var undoStack: UndoStack
    public private(set) var suspensions: Set<SuspensionReason> = []
    private var tasks: [Task<Void, Never>] = []
    private let wake = WakeSignal()
    private var isStarted = false
    /// Minimum spacing of timer wake-ups, so a misbehaving due date can't spin the loop.
    private let minimumWakeInterval: TimeInterval

    public init(
        queue: MailboxOperationQueue,
        outbox: Outbox,
        reachability: any ReachabilityMonitoring,
        lifecycle: (any LifecycleMonitoring)? = nil,
        clock: any SyncClock = SystemClock(),
        events: Broadcaster<SyncEvent>? = nil,
        undoDepth: Int = 50,
        minimumWakeInterval: TimeInterval = 0.25,
        recovery: @escaping RecoveryHandler = { _ in }
    ) {
        self.queue = queue
        self.outbox = outbox
        self.events = events ?? queue.events
        self.reachability = reachability
        self.lifecycle = lifecycle
        self.clock = clock
        self.recovery = recovery
        self.undoStack = UndoStack(maxDepth: undoDepth)
        self.minimumWakeInterval = minimumWakeInterval
    }

    /// Builds a queue and outbox sharing one persistence, clock and event stream.
    public static func make(
        persistence: any OperationPersistence,
        local: any LocalMailboxApplying,
        provider: any MailProviderClient,
        reachability: any ReachabilityMonitoring,
        lifecycle: (any LifecycleMonitoring)? = nil,
        clock: any SyncClock = SystemClock(),
        queueConfiguration: MailboxOperationQueue.Configuration = .init(),
        outboxConfiguration: Outbox.Configuration = .init(),
        resolver: any ConflictResolving = DefaultConflictResolver(),
        random: RandomSource = .system,
        recovery: @escaping RecoveryHandler = { _ in }
    ) -> SyncEngine {
        let events = Broadcaster<SyncEvent>()
        let queue = MailboxOperationQueue(
            persistence: persistence, local: local, provider: provider, clock: clock,
            configuration: queueConfiguration, resolver: resolver, random: random, events: events)
        let outbox = Outbox(
            persistence: persistence, provider: provider, clock: clock,
            configuration: outboxConfiguration, random: random, events: events)
        return SyncEngine(
            queue: queue, outbox: outbox, reachability: reachability, lifecycle: lifecycle,
            clock: clock, events: events, recovery: recovery)
    }

    // MARK: - Lifecycle

    /// Loads durable state, subscribes to connectivity/lifecycle, and (optionally) starts
    /// the run loop. Pass `runLoop: false` to drive draining manually with `drainNow()`.
    public func start(runLoop: Bool = true) async throws {
        guard !isStarted else { return }
        try await queue.start()
        try await outbox.start()
        isStarted = true

        let signal = wake
        await queue.setWorkAvailableHandler { signal.signal() }
        await outbox.setWorkAvailableHandler { signal.signal() }

        if !reachability.isOnline { suspensions.insert(.offline) }
        await applySuspensions()

        let connectivity = reachability.updates()
        tasks.append(
            Task { [weak self] in
                for await online in connectivity {
                    await self?.handleConnectivityChange(isOnline: online)
                }
            })
        if let lifecycle {
            let lifecycleEvents = lifecycle.events()
            tasks.append(
                Task { [weak self] in
                    for await event in lifecycleEvents {
                        await self?.handle(event)
                    }
                })
        }
        if runLoop {
            tasks.append(Task { [weak self] in await self?.runLoop() })
        }

        events.yield(.recoveryRequested(.launch))
        await recovery(.launch)
        wake.signal()
    }

    public func stop() {
        for task in tasks { task.cancel() }
        tasks.removeAll()
        wake.signal()
    }

    private func runLoop() async {
        while !Task.isCancelled {
            await drainNow()
            guard !Task.isCancelled else { return }
            var timer: Task<Void, Never>?
            if let next = await nextWakeDate() {
                let deadline = max(next, clock.now.addingTimeInterval(minimumWakeInterval))
                let clock = self.clock
                let signal = wake
                timer = Task {
                    do {
                        try await clock.sleep(until: deadline)
                        signal.signal()
                    } catch {}
                }
            }
            await wake.wait()
            timer?.cancel()
        }
    }

    /// Process everything currently eligible in the queue and outbox (no-op while suspended).
    @discardableResult
    public func drainNow() async -> (queue: QueueProcessReport, outbox: OutboxProcessReport) {
        guard isStarted, suspensions.isEmpty else { return (.init(), .init()) }
        let queueReport = await queue.processDue()
        let outboxReport = await outbox.processDue()
        return (queueReport, outboxReport)
    }

    /// Earliest time queued work becomes eligible, or nil when idle/suspended.
    public func nextWakeDate() async -> Date? {
        guard suspensions.isEmpty else { return nil }
        let dates = [await queue.nextEligibleDate(), await outbox.nextEligibleDate()].compactMap { $0 }
        return dates.min()
    }

    // MARK: - Connectivity & lifecycle hooks

    public var isOnline: Bool { !suspensions.contains(.offline) }

    public func handleConnectivityChange(isOnline online: Bool) async {
        let wasOffline = suspensions.contains(.offline)
        events.yield(.connectivityChanged(isOnline: online))
        if online {
            guard wasOffline else { return }
            suspensions.remove(.offline)
            await applySuspensions()
            await requestRecovery(.reconnected)
        } else {
            guard !wasOffline else { return }
            suspensions.insert(.offline)
            await applySuspensions()
        }
    }

    public func handle(_ event: LifecycleEvent) async {
        switch event {
        case .willSleep:
            suspensions.insert(.asleep)
            await applySuspensions()
        case .didWake:
            suspensions.remove(.asleep)
            await applySuspensions()
            await requestRecovery(.didWake)
        case .sessionDidResignActive, .sessionDidBecomeActive:
            break
        }
    }

    /// Self-healing for missed lifecycle or reachability events. Call when there is direct
    /// evidence the Mac is awake (the app became active): clears a stale `.asleep` left by a
    /// `didWake` that never arrived (seen after days of sleep/dark-wake cycles) and re-reads
    /// reachability in case a path update was lost. Without this the queue and outbox stay
    /// paused, so sends and mailbox actions never go out while incoming sync keeps working.
    public func reassertAvailability() async {
        let before = suspensions
        suspensions.remove(.asleep)
        if reachability.isOnline { suspensions.remove(.offline) } else { suspensions.insert(.offline) }
        guard suspensions != before else { return }
        await applySuspensions()
        if suspensions.isEmpty {
            await requestRecovery(before.contains(.offline) ? .reconnected : .didWake)
        }
    }

    /// Call after the user re-authenticates an account whose requests were suspended.
    public func credentialsRestored(for account: AccountID) async {
        await queue.resume(account: account)
        await outbox.resume(account: account)
        await requestRecovery(.credentialsRestored)
    }

    /// Drops everything queued for a removed account: mailbox operations, outgoing
    /// messages and undo entries. Returns the outgoing messages so staged files can go too.
    @discardableResult
    public func removeAccount(_ account: AccountID) async throws -> [OutgoingMessage] {
        try await queue.removeOperations(for: account)
        let outgoing = try await outbox.removeMessages(for: account)
        let sent = Set(outgoing.map(\.id))
        for entry in undoStack.entries {
            let belongs: Bool = switch entry.kind {
            case .mailbox(let record): record.keys.contains { $0.account == account }
            case .send(let id): sent.contains(id)
            }
            if belongs { _ = undoStack.remove(id: entry.id) }
        }
        return outgoing
    }

    /// Call before adding an account again whose ID was removed in this session.
    public func allowAccount(_ account: AccountID) async {
        await queue.allowAccount(account)
        await outbox.allowAccount(account)
    }

    /// Explicit user/app pause (e.g. "Work offline").
    public func setPaused(_ paused: Bool) async {
        if paused { suspensions.insert(.manual) } else { suspensions.remove(.manual) }
        await applySuspensions()
    }

    private func requestRecovery(_ reason: RecoveryReason) async {
        events.yield(.recoveryRequested(reason))
        // Queue already resumed: local intent keeps flowing while catch-up sync runs;
        // incoming server state is rebased with `queue.overlayPending(on:for:)`.
        wake.signal()
        await recovery(reason)
        wake.signal()
    }

    private func applySuspensions() async {
        if suspensions.isEmpty {
            await queue.resume()
            await outbox.resume()
            events.yield(.resumed)
        } else {
            await queue.pause()
            await outbox.pause()
            events.yield(.suspended(suspensions))
        }
    }

    // MARK: - User actions

    /// Optimistically apply a mailbox action and queue it. Never waits on the network.
    @discardableResult
    public func perform(
        _ action: MailboxAction, on keys: [ConversationKey], undoable: Bool = true
    ) async throws -> EnqueueReceipt {
        let receipt = try await queue.enqueue(action, on: keys, undoable: undoable)
        if undoable, let record = receipt.undoRecord {
            undoStack.push(UndoEntry(kind: .mailbox(record), title: record.title, createdAt: clock.now))
        }
        return receipt
    }

    /// Queue a draft for sending with an undo-send window.
    @discardableResult
    public func send(_ id: OutgoingMessageID, undoDelay: TimeInterval? = nil) async throws -> OutgoingMessage {
        let message = try await outbox.send(id, delay: undoDelay)
        if (message.sendAt ?? .distantPast) > clock.now {
            undoStack.push(UndoEntry(kind: .send(id), title: "Undo Send", createdAt: clock.now))
        }
        return message
    }

    public var canUndo: Bool { !undoStack.isEmpty }

    /// Title for the Edit menu / toast ("Undo Archive").
    public var undoTitle: String? { undoStack.last?.title }

    public var undoEntries: [UndoEntry] { undoStack.entries }

    @discardableResult
    public func undoLast() async throws -> UndoResult? {
        guard let entry = undoStack.popLast() else { return nil }
        return try await perform(entry)
    }

    @discardableResult
    public func undo(entryID: UUID) async throws -> UndoResult? {
        guard let entry = undoStack.remove(id: entryID) else { return nil }
        return try await perform(entry)
    }

    private func perform(_ entry: UndoEntry) async throws -> UndoResult {
        switch entry.kind {
        case .mailbox(let record):
            return .mailbox(try await queue.undo(record))
        case .send(let id):
            switch try await outbox.cancelSend(id) {
            case .cancelled(let message): return .sendCancelled(message)
            case .tooLate(let status): return .sendTooLate(status)
            }
        }
    }
}
