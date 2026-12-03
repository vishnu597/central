import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Sync engine: connectivity, lifecycle, undo")
struct SyncEngineTests {
    let a = key("a")
    let me = EmailAddress("me@example.com")

    struct Fixture {
        let clock = ManualClock()
        let local: InMemoryLocalMailbox
        let provider: ScriptedMailProvider
        let reachability: FakeReachability
        let lifecycle = FakeLifecycleMonitor()
        let recoveries = Recorder<RecoveryReason>()
        let engine: SyncEngine

        init(online: Bool, conversations: [ConversationKey: ConversationState]) {
            local = InMemoryLocalMailbox(conversations)
            provider = ScriptedMailProvider(server: conversations)
            reachability = FakeReachability(isOnline: online)
            let recoveries = self.recoveries
            engine = SyncEngine.make(
                persistence: InMemoryOperationPersistence(), local: local, provider: provider,
                reachability: reachability, lifecycle: lifecycle, clock: clock,
                queueConfiguration: queueConfiguration(), outboxConfiguration: outboxConfiguration(),
                random: .centered, recovery: { recoveries.append($0) })
        }
    }

    @Test func offlineWorkDrainsOnReconnect() async throws {
        let f = Fixture(online: false, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        #expect(await f.engine.isOnline == false)

        try await f.engine.perform(.archive, on: [a], undoable: false)
        let draft = try await f.engine.outbox.createDraft(account: account, from: me, to: [me], subject: "offline")
        try await f.engine.send(draft.id, undoDelay: 0)
        #expect(await f.local.state(of: a)?.location == .archive)  // optimistic even offline

        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.isEmpty)
        #expect(f.provider.sendAttempts.isEmpty)

        await f.engine.handleConnectivityChange(isOnline: true)
        #expect(f.recoveries.values == [.launch, .reconnected])
        let (queue, outbox) = await f.engine.drainNow()
        #expect(queue.completed == 1)
        #expect(outbox.sent == 1)
        #expect(f.provider.serverState(for: a)?.location == .archive)
    }

    @Test func reachabilityStreamDrivesSuspension() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        let engine = f.engine
        f.reachability.setOnline(false)
        #expect(await eventually { await engine.suspensions.contains(.offline) })
        f.reachability.setOnline(true)
        #expect(await eventually { await engine.suspensions.isEmpty })
        #expect(f.recoveries.values.contains(.reconnected))
    }

    @Test func sleepPausesAndWakeResumesWithRecovery() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        await f.engine.handle(.willSleep)
        try await f.engine.perform(.markRead, on: [a], undoable: false)
        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.isEmpty)
        #expect(await f.engine.queue.isPaused)

        await f.engine.handle(.didWake)
        #expect(f.recoveries.values.last == .didWake)
        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.count == 1)
    }

    @Test func reassertAvailabilityClearsMissedWake() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        await f.engine.handle(.willSleep)  // the matching didWake is never delivered
        try await f.engine.perform(.markRead, on: [a], undoable: false)
        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.isEmpty)

        await f.engine.reassertAvailability()
        #expect(await f.engine.suspensions.isEmpty)
        #expect(f.recoveries.values.last == .didWake)
        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.count == 1)
    }

    @Test func reassertAvailabilityRereadsReachability() async throws {
        let f = Fixture(online: false, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        #expect(await f.engine.suspensions == [.offline])
        await f.engine.reassertAvailability()  // still offline: stays suspended, no recovery
        #expect(await f.engine.suspensions == [.offline])
        let recoveriesBefore = f.recoveries.values.count

        // The path came back but the update was lost: only the current state is visible.
        f.reachability.setOnlineSilently(true)
        await f.engine.reassertAvailability()
        #expect(await f.engine.suspensions.isEmpty)
        #expect(f.recoveries.values.count == recoveriesBefore + 1)
        #expect(f.recoveries.values.last == .reconnected)
    }

    @Test func lifecycleMonitorEventsAreObserved() async throws {
        let f = Fixture(online: true, conversations: [:])
        try await f.engine.start(runLoop: false)
        let engine = f.engine
        f.lifecycle.send(.willSleep)
        #expect(await eventually { await engine.suspensions.contains(.asleep) })
        f.lifecycle.send(.didWake)
        #expect(await eventually { await engine.suspensions.isEmpty })
        #expect(await eventually { f.recoveries.values.contains(.didWake) })
    }

    @Test func runLoopSendsWhenGraceWindowElapses() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: true)
        defer { Task { await f.engine.stop() } }
        try await f.engine.perform(.archive, on: [a])
        #expect(await eventually { f.clock.sleeperCount > 0 })
        #expect(f.provider.performCalls.isEmpty)
        f.clock.advance(by: 5)
        #expect(await eventually { f.provider.serverState(for: a)?.location == .archive })
    }

    @Test func undoLastCoversMailboxAndSend() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)

        try await f.engine.perform(.archive, on: [a])
        #expect(await f.engine.undoTitle == "Undo Archive")
        guard case .mailbox(let outcome) = try await f.engine.undoLast() else {
            Issue.record("expected mailbox undo")
            return
        }
        #expect(outcome.cancelledBeforeSendKeys == [a])

        let draft = try await f.engine.outbox.createDraft(account: account, from: me, to: [me])
        try await f.engine.send(draft.id)
        #expect(await f.engine.undoTitle == "Undo Send")
        guard case .sendCancelled(let message) = try await f.engine.undoLast() else {
            Issue.record("expected send cancellation")
            return
        }
        #expect(message.status == .draft)
        f.clock.advance(by: 60)
        _ = await f.engine.drainNow()
        #expect(f.provider.performCalls.isEmpty)
        #expect(f.provider.sendAttempts.isEmpty)
        #expect(await f.engine.canUndo == false)
    }

    @Test func credentialsRestoredResumesAccount() async throws {
        let f = Fixture(online: true, conversations: [a: .init()])
        try await f.engine.start(runLoop: false)
        f.provider.failNextPerforms(.authenticationRequired)
        try await f.engine.perform(.star, on: [a], undoable: false)
        _ = await f.engine.drainNow()
        #expect(await f.engine.queue.suspendedAccounts == [account])
        await f.engine.credentialsRestored(for: account)
        #expect(f.recoveries.values.last == .credentialsRestored)
        #expect(await f.engine.drainNow().queue.completed == 1)
    }

    @Test func retryPolicyDelays() {
        let policy = RetryPolicy(baseDelay: 1, multiplier: 2, maxDelay: 10, maxAttempts: 5, jitter: 0.5)
        #expect(policy.delay(afterAttempt: 1, unitRandom: 0.5) == 1)
        #expect(policy.delay(afterAttempt: 3, unitRandom: 0.5) == 4)
        #expect(policy.delay(afterAttempt: 10, unitRandom: 0.5) == 10)
        #expect(policy.delay(afterAttempt: 2, unitRandom: 0) == 1)
        #expect(policy.delay(afterAttempt: 2, unitRandom: 0.999) < 3.01)
    }

    @Test func providerErrorClassification() {
        #expect(MailProviderError.classify(URLError(.notConnectedToInternet)) == .offline)
        #expect(MailProviderError.classify(URLError(.timedOut)) == .timedOut)
        #expect(MailProviderError.classify(MailProviderError.notFound) == .notFound)
    }
}
