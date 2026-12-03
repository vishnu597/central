import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Outbox: scheduled send")
struct ScheduledSendTests {
    let me = EmailAddress("me@example.com", name: "Me")
    let you = EmailAddress("you@example.com")

    func makeOutbox(_ persistence: any OperationPersistence, _ provider: ScriptedMailProvider, _ clock: ManualClock) -> Outbox {
        Outbox(persistence: persistence, provider: provider, clock: clock, configuration: outboxConfiguration(), random: .centered)
    }

    func draft(in outbox: Outbox) async throws -> OutgoingMessage {
        try await outbox.createDraft(account: account, from: me, to: [you], subject: "Later", body: .init(plainText: "Hello"))
    }

    @Test func waitsUntilItsTimeThenSendsExactlyOnce() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let outbox = makeOutbox(InMemoryOperationPersistence(), provider, clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        let at = clock.now.addingTimeInterval(3 * 3_600)
        let scheduled = try await outbox.schedule(message.id, at: at)
        #expect(scheduled.isScheduled)
        #expect(scheduled.scheduledSendAt == at)
        #expect(await outbox.scheduledMessages().map(\.id) == [message.id])
        #expect(await outbox.nextEligibleDate() == at)

        clock.advance(by: 3 * 3_600 - 1)
        #expect(await outbox.processDue().attempted == 0)
        clock.advance(by: 1)
        #expect(await outbox.processDue().sent == 1)
        #expect(await outbox.processDue().attempted == 0)
        #expect(provider.deliveredMessages.count == 1)
        #expect(await outbox.scheduledMessages().isEmpty)
        #expect(await outbox.message(message.id)?.status == .sent)
    }

    @Test func schedulingTwiceNeverQueuesASecondCopy() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let outbox = makeOutbox(InMemoryOperationPersistence(), provider, clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.schedule(message.id, at: clock.now.addingTimeInterval(60))
        await #expect(throws: OutboxError.invalidTransition(message.id, from: .queued)) {
            try await outbox.schedule(message.id, at: clock.now.addingTimeInterval(120))
        }
        await #expect(throws: OutboxError.invalidTransition(message.id, from: .queued)) {
            try await outbox.send(message.id, delay: 0)
        }
        clock.advance(by: 600)
        await outbox.processDue()
        #expect(provider.sendAttempts.count == 1)
    }

    @Test func cancelBeforeItsTimeReturnsToAnEditableDraft() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let outbox = makeOutbox(InMemoryOperationPersistence(), provider, clock)
        try await outbox.start()
        var message = try await draft(in: outbox)
        try await outbox.schedule(message.id, at: clock.now.addingTimeInterval(3_600))
        guard case .cancelled(let back) = try await outbox.cancelSend(message.id) else {
            Issue.record("expected cancellation")
            return
        }
        #expect(back.status == .draft)
        #expect(back.scheduledSendAt == nil)
        #expect(await outbox.scheduledMessages().isEmpty)

        // Edit and reschedule: same Message-ID, one delivery.
        message.subject = "Later (edited)"
        try await outbox.saveDraft(message)
        try await outbox.schedule(message.id, at: clock.now.addingTimeInterval(7_200))
        clock.advance(by: 7_200)
        await outbox.processDue()
        #expect(provider.deliveredMessages.map(\.subject) == ["Later (edited)"])
        #expect(provider.deliveredMessages.first?.messageIDHeader == message.messageIDHeader)
    }

    @Test func dueWhileTheAppWasQuitSendsOnceAtNextLaunch() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "sync.sqlite")
        let clock = ManualClock()
        let provider = ScriptedMailProvider()

        let first = makeOutbox(try SQLiteOperationPersistence(url: url), provider, clock)
        try await first.start()
        let message = try await draft(in: first)
        try await first.schedule(message.id, at: clock.now.addingTimeInterval(3_600))
        // Quit; the scheduled time passes while Central isn't running.
        clock.advance(by: 86_400)

        let relaunched = makeOutbox(try SQLiteOperationPersistence(url: url), provider, clock)
        try await relaunched.start()
        let restored = try #require(await relaunched.message(message.id))
        #expect(restored.isScheduled)
        #expect(await relaunched.processDue().sent == 1)
        #expect(await relaunched.processDue().attempted == 0)
        #expect(provider.deliveredMessages.count == 1)
    }

    @Test func dueWhileAsleepSendsOnWake() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let lifecycle = FakeLifecycleMonitor()
        let engine = SyncEngine.make(
            persistence: InMemoryOperationPersistence(), local: InMemoryLocalMailbox([:]), provider: provider,
            reachability: FakeReachability(isOnline: true), lifecycle: lifecycle, clock: clock,
            queueConfiguration: queueConfiguration(), outboxConfiguration: outboxConfiguration(), random: .centered)
        try await engine.start(runLoop: false)
        let message = try await engine.outbox.createDraft(account: account, from: me, to: [you], subject: "Wake")
        try await engine.outbox.schedule(message.id, at: clock.now.addingTimeInterval(600))

        await engine.handle(.willSleep)
        clock.advance(by: 3_600)
        #expect(await engine.drainNow().outbox.attempted == 0) // asleep: nothing leaves the Mac
        await engine.handle(.didWake)
        #expect(await engine.drainNow().outbox.sent == 1)
        #expect(provider.deliveredMessages.count == 1)
    }

    @Test func messagesSavedBeforeScheduledSendStillDecode() throws {
        var message = OutgoingMessage(accountID: account, from: me, to: [you], createdAt: Date())
        message.scheduledSendAt = Date()
        // Drop the new key, as a message persisted by an older build would lack it.
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        #expect(object.removeValue(forKey: "scheduledSendAt") != nil)
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(OutgoingMessage.self, from: legacy)
        #expect(decoded.scheduledSendAt == nil)
        #expect(decoded.id == message.id)
        #expect(!decoded.isScheduled)
    }
}
