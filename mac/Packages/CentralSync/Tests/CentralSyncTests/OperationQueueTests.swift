import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Mailbox operation queue")
struct OperationQueueTests {
    let a = key("a")
    let b = key("b")

    // MARK: Optimistic application

    @Test func appliesLocallyBeforeAnyNetworkCall() async throws {
        let h = try await QueueHarness(conversations: [a: .init(), b: .init()])
        let receipt = try await h.queue.enqueue(.archive, on: [a, b])

        #expect(await h.local.state(of: a)?.location == .archive)
        #expect(await h.local.state(of: b)?.location == .archive)
        #expect(h.provider.performCalls.isEmpty)
        #expect(receipt.acknowledgedIn < .milliseconds(50))
        #expect(receipt.appliedKeys == [a, b])
        #expect(await h.queue.allOperations().allSatisfy { $0.status == .pending })
        // Durable before acknowledgement.
        #expect(try h.persistence.loadOperations().count == 2)
    }

    @Test func bulkActionIsBatchedIntoOneRequestAfterGraceWindow() async throws {
        let h = try await QueueHarness(conversations: [a: .init(), b: .init()])
        try await h.queue.enqueue(.archive, on: [a, b])

        #expect(await h.queue.processDue().sent == 0)  // inside grace window
        h.clock.advance(by: 5)
        let report = await h.queue.processDue()

        #expect(report.completed == 2)
        #expect(h.provider.performCalls.count == 1)
        #expect(Set(h.provider.performCalls[0].conversations) == [a.conversation, b.conversation])
        #expect(h.provider.serverState(for: a)?.location == .archive)
        #expect(await h.queue.activeCount == 0)
        #expect(try h.persistence.loadOperations().isEmpty)
    }

    @Test func noOpActionsAreSkipped() async throws {
        let h = try await QueueHarness(conversations: [a: .init(isRead: true)])
        let receipt = try await h.queue.enqueue(.markRead, on: [a])
        #expect(receipt.skippedKeys == [a])
        #expect(receipt.undoRecord == nil)
        #expect(await h.queue.activeCount == 0)
    }

    // MARK: Persistence / crash recovery

    @Test func pendingOperationsSurviveRestartWithSQLite() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "sync.sqlite")
        let clock = ManualClock()
        let provider = ScriptedMailProvider(server: [a: .init()])

        do {
            let h = try await QueueHarness(
                conversations: [a: .init()], persistence: try SQLiteOperationPersistence(url: url),
                clock: clock, provider: provider)
            try await h.queue.enqueue(.archive, on: [a])
            try await h.queue.enqueue(.star, on: [a])
        }  // process "dies" here without sending anything

        // Relaunch with a rebuilt (stale) local cache: pending intent is re-applied.
        let freshLocal = InMemoryLocalMailbox([a: .init()])
        let h2 = try await QueueHarness(
            conversations: [:], persistence: try SQLiteOperationPersistence(url: url),
            clock: clock, provider: provider, local: freshLocal)
        #expect(await h2.queue.allOperations().map(\.action) == [.archive, .star])
        #expect(await freshLocal.state(of: a) == ConversationState(isStarred: true, location: .archive))

        clock.advance(by: 5)
        await h2.queue.processDue()
        await h2.queue.processDue()
        #expect(provider.performCalls.map(\.action) == [.archive, .star])
        #expect(provider.serverState(for: a) == ConversationState(isStarred: true, location: .archive))
        #expect(try SQLiteOperationPersistence(url: url).loadOperations().isEmpty)
    }

    @Test func inFlightOperationIsResentAfterCrash() async throws {
        let store = InMemoryOperationPersistence()
        let crashable = CrashablePersistence(store)
        let clock = ManualClock()
        let provider = ScriptedMailProvider(server: [a: .init()])
        let h = try await QueueHarness(
            conversations: [a: .init()], persistence: crashable, clock: clock, provider: provider, grace: 0)
        try await h.queue.enqueue(.markRead, on: [a])

        // Die while the request is outstanding.
        provider.setPerformHook { _ in
            crashable.crash()
            throw MailProviderError.timedOut
        }
        await h.queue.processDue()
        #expect(try store.loadOperations().first?.status == .inFlight)

        provider.setPerformHook(nil)
        let h2 = try await QueueHarness(
            conversations: [a: .init()], persistence: store, clock: clock, provider: provider, grace: 0)
        #expect(await h2.queue.allOperations().first?.status == .pending)
        await h2.queue.processDue()
        #expect(provider.serverState(for: a)?.isRead == true)
        #expect(try store.loadOperations().isEmpty)
    }

    @Test func persistenceFailureRejectsEnqueueWithoutLocalChange() async throws {
        let crashable = CrashablePersistence(InMemoryOperationPersistence())
        let h = try await QueueHarness(conversations: [a: .init()], persistence: crashable)
        crashable.setWritesFail(true)
        await #expect(throws: (any Error).self) { try await h.queue.enqueue(.archive, on: [a]) }
        #expect(await h.local.state(of: a)?.location == .inbox)
        #expect(await h.queue.activeCount == 0)
    }

    // MARK: Retry / backoff

    @Test func transientFailuresBackOffExponentially() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.transient("503"), .transient("503"))
        try await h.queue.enqueue(.markRead, on: [a])

        var report = await h.queue.processDue()
        #expect(report.retried == 1)
        let start = h.clock.now
        #expect(await h.queue.nextEligibleDate() == start.addingTimeInterval(1))

        h.clock.advance(by: 0.9)
        #expect(await h.queue.processDue().sent == 0)
        h.clock.advance(by: 0.1)
        report = await h.queue.processDue()
        #expect(report.retried == 1)
        #expect(await h.queue.nextEligibleDate() == h.clock.now.addingTimeInterval(2))

        h.clock.advance(by: 2)
        report = await h.queue.processDue()
        #expect(report.completed == 1)
        #expect(h.provider.performCalls.count == 3)
    }

    @Test func retryAfterHeaderIsHonoured() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.transient("429", retryAfter: 30))
        try await h.queue.enqueue(.star, on: [a])
        await h.queue.processDue()
        #expect(await h.queue.nextEligibleDate() == h.clock.now.addingTimeInterval(30))
    }

    @Test func exhaustedRetriesFailAndRollBackThenUserCanRetry() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.setError(.transient("500"), for: a)
        try await h.queue.enqueue(.archive, on: [a])

        for _ in 0..<10 {
            await h.queue.processDue()
            h.clock.advance(by: 60)
        }
        let failed = await h.queue.failedOperations()
        #expect(failed.count == 1)
        #expect(failed[0].failureReason?.contains("4 attempts") == true)
        #expect(h.provider.performCalls.count == deterministicRetry.maxAttempts)
        #expect(await h.local.state(of: a)?.location == .inbox)  // rolled back

        h.provider.setError(nil, for: a)
        try await h.queue.retry(failed[0].id)
        #expect(await h.local.state(of: a)?.location == .archive)
        #expect(await h.queue.processDue().completed == 1)
        #expect(h.provider.serverState(for: a)?.location == .archive)
    }

    @Test func permanentErrorFailsImmediately() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.permanent("forbidden"))
        try await h.queue.enqueue(.star, on: [a])
        let report = await h.queue.processDue()
        #expect(report.failed == 1)
        #expect(await h.local.state(of: a)?.isStarred == false)
        let id = try #require(await h.queue.failedOperations().first?.id)
        try await h.queue.discardFailed(id)
        #expect(await h.queue.allOperations().isEmpty)
    }

    @Test func offlineErrorDoesNotConsumeAttempts() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.offline, .offline, .offline, .offline, .offline)
        try await h.queue.enqueue(.markRead, on: [a])
        for _ in 0..<5 {
            #expect(await h.queue.processDue().encounteredOffline)
            h.clock.advance(by: 5)
        }
        #expect(await h.queue.allOperations().first?.attempts == 0)
        #expect(await h.queue.processDue().completed == 1)
    }

    // MARK: Coalescing

    @Test func readUnreadReadCoalescesToOneRequest() async throws {
        let h = try await QueueHarness(conversations: [a: .init(isRead: false)])
        try await h.queue.enqueue(.markRead, on: [a])
        let second = try await h.queue.enqueue(.markUnread, on: [a])
        #expect(second.cancelledOutKeys == [a])
        #expect(await h.queue.activeCount == 0)
        try await h.queue.enqueue(.markRead, on: [a])
        #expect(await h.queue.activeCount == 1)

        h.clock.advance(by: 5)
        await h.queue.processDue()
        #expect(h.provider.performCalls.map(\.action) == [.markRead])
        #expect(await h.local.state(of: a)?.isRead == true)
    }

    @Test func toggleBackToOriginalNeverHitsNetwork() async throws {
        let h = try await QueueHarness(conversations: [a: .init()])
        try await h.queue.enqueue(.star, on: [a])
        try await h.queue.enqueue(.unstar, on: [a])
        h.clock.advance(by: 10)
        await h.queue.processDue()
        #expect(h.provider.performCalls.isEmpty)
        #expect(try h.persistence.loadOperations().isEmpty)
    }

    @Test func successiveMovesCollapseToLatest() async throws {
        let h = try await QueueHarness(conversations: [a: .init()])
        try await h.queue.enqueue(.archive, on: [a])
        try await h.queue.enqueue(.trash, on: [a])
        try await h.queue.enqueue(.move(.folder("Receipts")), on: [a])
        h.clock.advance(by: 5)
        await h.queue.processDue()
        #expect(h.provider.performCalls.map(\.action) == [.move(.folder("Receipts"))])
    }

    @Test func differentDimensionsAreNotCoalesced() async throws {
        let h = try await QueueHarness(conversations: [a: .init()])
        try await h.queue.enqueue(.markRead, on: [a])
        try await h.queue.enqueue(.addLabel("work"), on: [a])
        try await h.queue.enqueue(.archive, on: [a])
        #expect(await h.queue.activeCount == 3)
    }

    // MARK: Per-conversation ordering

    @Test func operationsOnOneConversationRunInOrderOneAtATime() async throws {
        let h = try await QueueHarness(conversations: [a: .init(), b: .init()], grace: 0)
        try await h.queue.enqueue(.markRead, on: [a])
        try await h.queue.enqueue(.addLabel("x"), on: [a])
        try await h.queue.enqueue(.archive, on: [a, b])
        await h.queue.processDue()

        let onA = h.provider.performCalls.filter { $0.conversations.contains(a.conversation) }.map(\.action)
        #expect(onA == [.markRead, .addLabel("x"), .archive])
        // b's archive is independent and goes out in the first pass alongside a's markRead.
        let first = h.provider.performCalls.prefix(2).map(\.action)
        #expect(Set(first) == [.markRead, .archive])
        #expect(h.provider.serverState(for: a) == ConversationState(isRead: true, location: .archive, labels: ["x"]))
    }

    @Test func newIntentWhileInFlightIsQueuedBehindIt() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        let queue = h.queue
        let k = a
        h.provider.setPerformHook { call in
            if call.action == .archive {
                // User moves it back to inbox while the archive request is outstanding.
                try await queue.enqueue(.moveToInbox, on: [k], undoable: false)
            }
        }
        try await h.queue.enqueue(.archive, on: [a])
        await h.queue.processDue()
        #expect(h.provider.performCalls.map(\.action) == [.archive, .moveToInbox])
        #expect(h.provider.serverState(for: a)?.location == .inbox)
        #expect(await h.local.state(of: a)?.location == .inbox)
    }

    // MARK: Conflicts

    @Test func conversationDeletedOnServerIsRemovedLocally() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.notFound)
        try await h.queue.enqueue(.markRead, on: [a])
        let report = await h.queue.processDue()
        #expect(report.conflictsResolved == 1)
        #expect(await h.local.state(of: a) == nil)
        #expect(await h.queue.activeCount == 0)
    }

    @Test func trashingSomethingAlreadyGoneCompletes() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.notFound)
        try await h.queue.enqueue(.trash, on: [a])
        #expect(await h.queue.processDue().completed == 1)
    }

    @Test func moveByAnotherDeviceWinsOverOurArchive() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        let server = ConversationState(isRead: true, location: .folder("Projects"))
        h.provider.failNextPerforms(.conflict(serverState: server))
        try await h.queue.enqueue(.archive, on: [a])
        try await h.queue.enqueue(.star, on: [a], undoable: false)  // still pending behind it
        let report = await h.queue.processDue()
        #expect(report.conflictsResolved == 1)
        // Server wins for location; our unsent star is overlaid, then sent.
        var expected = server
        expected.isStarred = true
        #expect(await h.local.state(of: a) == expected)
        #expect(h.provider.performCalls.last?.action == .star)
    }

    @Test func flagConflictRetriesClientIntent() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.conflict(serverState: ConversationState(isRead: false)))
        try await h.queue.enqueue(.markRead, on: [a])
        #expect(await h.queue.processDue().retried == 1)
        h.clock.advance(by: 1)
        #expect(await h.queue.processDue().completed == 1)
    }

    @Test func conflictWhereServerAlreadyMatchesCompletes() async throws {
        let h = try await QueueHarness(conversations: [a: .init()], grace: 0)
        h.provider.failNextPerforms(.conflict(serverState: ConversationState(isRead: true)))
        try await h.queue.enqueue(.markRead, on: [a])
        #expect(await h.queue.processDue().completed == 1)
    }

    @Test func itemFailureInBatchIsIsolated() async throws {
        let c = key("c")
        let h = try await QueueHarness(conversations: [a: .init(), b: .init(), c: .init()], grace: 0)
        h.provider.setError(.permanent("bad"), for: b)
        try await h.queue.enqueue(.archive, on: [a, b, c])
        let report = await h.queue.processDue()
        #expect(report.completed == 2)
        #expect(report.failed == 1)
        #expect(await h.local.state(of: b)?.location == .inbox)
        #expect(await h.local.state(of: a)?.location == .archive)
    }

    @Test func overlayPendingRebasesIncomingServerState() async throws {
        let h = try await QueueHarness(conversations: [a: .init()])
        try await h.queue.enqueue(.archive, on: [a])
        let incoming = ConversationState(isRead: true, location: .inbox)
        let merged = await h.queue.overlayPending(on: incoming, for: a)
        #expect(merged == ConversationState(isRead: true, location: .archive))
    }

    // MARK: Accounts

    @Test func authFailureSuspendsOnlyThatAccount() async throws {
        let x = key("x", otherAccount)
        let h = try await QueueHarness(conversations: [a: .init(), x: .init()], grace: 0)
        h.provider.setError(.authenticationRequired, for: a)
        try await h.queue.enqueue(.markRead, on: [a, x])
        let report = await h.queue.processDue()
        #expect(report.authenticationRequired == [account])
        #expect(report.completed == 1)
        #expect(await h.queue.suspendedAccounts == [account])

        h.provider.setError(nil, for: a)
        await h.queue.resume(account: account)
        #expect(await h.queue.processDue().completed == 1)
        #expect(await h.queue.allOperations().isEmpty)
    }
}
