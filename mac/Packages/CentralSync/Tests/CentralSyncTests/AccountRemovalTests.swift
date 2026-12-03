import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Removing an account drops its queued work only")
struct AccountRemovalTests {
    let me = EmailAddress("me@example.com")

    @Test func removeAccountPurgesQueueOutboxAndUndoForThatAccountOnly() async throws {
        let a = key("a"), b = key("b", otherAccount)
        let persistence = InMemoryOperationPersistence()
        let local = InMemoryLocalMailbox([a: .init(), b: .init()])
        let provider = ScriptedMailProvider(server: [a: .init(), b: .init()])
        let engine = SyncEngine.make(
            persistence: persistence, local: local, provider: provider,
            reachability: FakeReachability(isOnline: false), lifecycle: nil, clock: ManualClock(),
            queueConfiguration: queueConfiguration(), outboxConfiguration: outboxConfiguration(),
            random: .centered, recovery: { _ in })
        try await engine.start(runLoop: false)

        try await engine.perform(.archive, on: [a])
        try await engine.perform(.archive, on: [b])
        let mine = try await engine.outbox.createDraft(account: account, from: me, to: [me], subject: "mine")
        _ = try await engine.send(mine.id, undoDelay: 0)
        let theirs = try await engine.outbox.createDraft(account: otherAccount, from: me, to: [me], subject: "theirs")

        let removed = try await engine.removeAccount(account)
        #expect(removed.map(\.id) == [mine.id])
        #expect(await engine.queue.allOperations().map(\.key) == [b])
        #expect(await engine.outbox.allMessages().map(\.id) == [theirs.id])
        #expect(try persistence.loadOperations().map(\.key) == [b])
        #expect(try persistence.loadOutgoingMessages().map(\.id) == [theirs.id])
        #expect(await engine.undoEntries.allSatisfy { entry in
            if case .mailbox(let record) = entry.kind { return record.keys == [b] } else { return false }
        })

        // Going online only sends the remaining account's work.
        await engine.handleConnectivityChange(isOnline: true)
        _ = await engine.drainNow()
        #expect(provider.performCalls.allSatisfy { $0.account == otherAccount })
        #expect(provider.sendAttempts.isEmpty)
        #expect(try persistence.loadOperations().allSatisfy { $0.key.account == otherAccount })
    }
}
