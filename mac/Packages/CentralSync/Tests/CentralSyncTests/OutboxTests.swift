import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Outbox")
struct OutboxTests {
    let me = EmailAddress("me@example.com", name: "Me")
    let you = EmailAddress("you@example.com")

    func makeOutbox(
        persistence: any OperationPersistence, provider: ScriptedMailProvider, clock: ManualClock
    ) throws -> Outbox {
        let outbox = Outbox(
            persistence: persistence, provider: provider, clock: clock,
            configuration: outboxConfiguration(), random: .centered)
        return outbox
    }

    func draft(in outbox: Outbox) async throws -> OutgoingMessage {
        try await outbox.createDraft(account: account, from: me, to: [you], subject: "Hi", body: .init(plainText: "Hello"))
    }

    @Test func draftsArePersistedAndSurviveRestart() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "sync.sqlite")
        let clock = ManualClock()
        let provider = ScriptedMailProvider()

        let first = try makeOutbox(persistence: try SQLiteOperationPersistence(url: url), provider: provider, clock: clock)
        try await first.start()
        var message = try await draft(in: first)
        message.body = MessageBody(plainText: "Edited body")
        let saved = try await first.saveDraft(message)
        #expect(saved.revision == 1)
        #expect(message.messageIDHeader.hasSuffix("@example.com>"))

        let second = try makeOutbox(persistence: try SQLiteOperationPersistence(url: url), provider: provider, clock: clock)
        try await second.start()
        let restored = try #require(await second.message(message.id))
        #expect(restored.body.plainText == "Edited body")
        #expect(restored.status == .draft)
        #expect(restored.messageIDHeader == message.messageIDHeader)
    }

    @Test func undoSendWithinDelayReturnsToDraft() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id)

        clock.advance(by: 9)
        #expect(await outbox.processDue().attempted == 0)
        guard case .cancelled(let back) = try await outbox.cancelSend(message.id) else {
            Issue.record("expected cancellation")
            return
        }
        #expect(back.status == .draft)
        clock.advance(by: 60)
        await outbox.processDue()
        #expect(provider.sendAttempts.isEmpty)
    }

    @Test func sendsAfterDelayExactlyOnce() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id)
        clock.advance(by: 10)
        #expect(await outbox.processDue().sent == 1)
        #expect(await outbox.processDue().attempted == 0)
        #expect(provider.deliveredMessages.count == 1)
        #expect(await outbox.message(message.id)?.status == .sent)
        guard case .tooLate(.sent) = try await outbox.cancelSend(message.id) else {
            Issue.record("expected tooLate")
            return
        }
    }

    @Test func sendRequiresRecipients() async throws {
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: ScriptedMailProvider(), clock: ManualClock())
        try await outbox.start()
        let empty = try await outbox.createDraft(account: account, from: me)
        await #expect(throws: OutboxError.noRecipients) { try await outbox.send(empty.id) }
    }

    @Test(arguments: [MailProviderError.timedOut, .transient("502 Bad Gateway")])
    func ambiguousFailureIsVerifiedNotResent(_ error: MailProviderError) async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        provider.scriptSends(.deliverThenFail(error))
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id, delay: 0)

        #expect(await outbox.processDue().retried == 1)
        #expect(await outbox.message(message.id)?.requiresVerification == true)
        clock.advance(by: 2)
        let report = await outbox.processDue()
        #expect(report.verifiedAlreadySent == 1)
        #expect(provider.deliveredMessages.count == 1)
        #expect(provider.sendAttempts.count == 1)
        #expect(await outbox.message(message.id)?.status == .sent)
    }

    @Test func rejectedSendIsRetriedWithSameMessageID() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        provider.scriptSends(.fail(.transient("503")), .fail(.transient("503")))
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id, delay: 0)
        await outbox.processDue()
        clock.advance(by: 2)
        await outbox.processDue()
        clock.advance(by: 4)
        await outbox.processDue()
        #expect(provider.deliveredMessages.count == 1)
        #expect(Set(provider.sendAttempts.map(\.messageIDHeader)) == [message.messageIDHeader])
    }

    @Test func crashMidSendNeverDuplicates() async throws {
        let store = InMemoryOperationPersistence()
        let crashable = CrashablePersistence(store)
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        provider.scriptSends(.deliverThenHang)

        let doomed = try makeOutbox(persistence: crashable, provider: provider, clock: clock)
        try await doomed.start()
        let message = try await draft(in: doomed)
        try await doomed.send(message.id, delay: 0)
        let task = Task { await doomed.processDue() }
        #expect(await eventually { provider.deliveredMessages.count == 1 })
        crashable.crash()  // power cut: the response is never recorded
        task.cancel()
        _ = await task.value
        #expect(try store.loadOutgoingMessages().first?.status == .sending)

        let relaunched = try makeOutbox(persistence: store, provider: provider, clock: clock)
        try await relaunched.start()
        let recovered = try #require(await relaunched.message(message.id))
        #expect(recovered.status == .queued)
        #expect(recovered.requiresVerification)
        // Can't undo something that may already be out.
        guard case .tooLate = try await relaunched.cancelSend(message.id) else {
            Issue.record("expected tooLate")
            return
        }

        let report = await relaunched.processDue()
        #expect(report.verifiedAlreadySent == 1)
        #expect(provider.deliveredMessages.count == 1)
        #expect(await relaunched.message(message.id)?.status == .sent)
    }

    @Test func crashBeforeDeliveryResendsOnce() async throws {
        let store = InMemoryOperationPersistence()
        let crashable = CrashablePersistence(store)
        let clock = ManualClock()
        let provider = ScriptedMailProvider()

        let doomed = try makeOutbox(persistence: crashable, provider: provider, clock: clock)
        try await doomed.start()
        let message = try await draft(in: doomed)
        try await doomed.send(message.id, delay: 0)
        // Simulate dying right after the write-ahead `sending` marker.
        var sending = try #require(await doomed.message(message.id))
        sending.status = .sending
        try store.saveOutgoingMessage(sending)
        crashable.crash()

        let relaunched = try makeOutbox(persistence: store, provider: provider, clock: clock)
        try await relaunched.start()
        let report = await relaunched.processDue()
        #expect(provider.lookupCount == 1)
        #expect(report.sent == 1)
        #expect(provider.deliveredMessages.count == 1)
    }

    @Test func offlineQueuesAndDrainsLater() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        provider.scriptSends(.fail(.offline), .fail(.offline))
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id, delay: 0)
        #expect(await outbox.processDue().encounteredOffline)
        clock.advance(by: 5)
        #expect(await outbox.processDue().encounteredOffline)
        #expect(await outbox.message(message.id)?.attempts == 0)
        clock.advance(by: 5)
        #expect(await outbox.processDue().sent == 1)
        #expect(provider.deliveredMessages.count == 1)
    }

    @Test func permanentFailureKeepsContentAndCanBeEditedAndRetried() async throws {
        let clock = ManualClock()
        let provider = ScriptedMailProvider()
        provider.scriptSends(.fail(.permanent("Message too large")))
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock)
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id, delay: 0)
        #expect(await outbox.processDue().failed == 1)
        let failed = try #require(await outbox.message(message.id))
        #expect(failed.status == .failed)
        #expect(failed.body.plainText == "Hello")

        try await outbox.retry(message.id)
        #expect(await outbox.processDue().sent == 1)
        #expect(await outbox.message(message.id)?.messageIDHeader == message.messageIDHeader)
    }

    @Test func queuedMessagesCannotBeEdited() async throws {
        let outbox = try makeOutbox(persistence: InMemoryOperationPersistence(), provider: ScriptedMailProvider(), clock: ManualClock())
        try await outbox.start()
        let message = try await draft(in: outbox)
        try await outbox.send(message.id)
        await #expect(throws: OutboxError.notEditable(message.id, .queued)) { try await outbox.saveDraft(message) }
    }
}
