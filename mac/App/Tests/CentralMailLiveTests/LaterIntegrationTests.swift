import CentralCore
import CentralMail
import CentralMailLive
import CentralSync
import CentralSyncTesting
import Foundation
import Synchronization
import Testing

/// A clock whose timers never fire on their own, like a Mac that slept through them.
final class StalledClock: SyncClock {
    private let current: Mutex<Date>
    init(now: Date) { current = Mutex(now) }
    var now: Date { current.withLock { $0 } }
    func set(_ date: Date) { current.withLock { $0 = date } }
    func sleep(until deadline: Date) async throws {
        try await Task.sleep(for: .seconds(365 * 86_400))
    }
}

/// Snooze and Send later through the real store, sync engine and Gmail provider.
@Suite struct LaterIntegrationTests {
    let gmail = FakeGmail()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-later-\(UUID().uuidString)")
    let start = Date()

    init() {
        gmail.add(.init(id: "m1", threadID: "t1", labels: ["INBOX"], from: "Alice <alice@example.com>",
                        to: "me@example.com", subject: "Newest", body: "a", date: start.addingTimeInterval(-60)))
        gmail.add(.init(id: "m2", threadID: "t2", labels: ["INBOX"], from: "Bob <bob@example.com>",
                        to: "me@example.com", subject: "Older", body: "b", date: start.addingTimeInterval(-3_600)))
    }

    private func environment(clock: any SyncClock, lifecycle: (any LifecycleMonitoring)? = nil) throws -> MailEnvironment {
        var queue = MailboxOperationQueue.Configuration()
        queue.undoGraceWindow = 0
        return try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil), credentials: MemoryCredentials(),
            reachability: FakeReachability(isOnline: true), lifecycle: lifecycle, session: gmail.session,
            gmailBaseURL: gmail.baseURL, clock: clock, queueConfiguration: queue)
    }

    private func connect(_ env: MailEnvironment) async throws -> Account {
        try await env.engine.start(runLoop: false)
        let account = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-1"), tokens: StaticTokens())
        await env.coordinator.waitForIdle(account.id)
        return account
    }

    private func subjects(_ env: MailEnvironment, _ scope: MailboxScope) async -> [String] {
        await env.data.conversations(in: scope).map(\.subject)
    }

    @Test func snoozeArchivesThenReturnsToTopUnreadWhenTheTimerFires() async throws {
        let clock = ManualClock(now: start)
        let env = try environment(clock: clock)
        let account = try await connect(env)
        await env.data.startScheduling()
        let t2 = ConversationKey(account: account.id, conversation: ConversationID("t2"))
        let until = clock.now.addingTimeInterval(3_600)

        await env.data.enqueue(MailOperation(action: .snooze(until: until), conversationIDs: [t2]))
        #expect(await subjects(env, .unified(.inbox)) == ["Newest"])
        let snoozed = await env.data.conversations(in: .unified(.snoozed))
        #expect(snoozed.map(\.subject) == ["Older"])
        #expect(abs((snoozed.first?.snoozedUntil ?? .distantPast).timeIntervalSince(until)) < 0.001)
        #expect(await subjects(env, .mailbox(account.id, "SNOOZED")) == ["Older"])
        _ = await env.engine.drainNow()
        #expect(!gmail.labels(ofThread: "t2").contains("INBOX"))

        clock.advance(by: 3_599)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await subjects(env, .unified(.inbox)) == ["Newest"])
        clock.advance(by: 1)
        #expect(await eventually { await subjects(env, .unified(.inbox)) == ["Older", "Newest"] })
        let inbox = await env.data.conversations(in: .unified(.inbox))
        #expect(inbox.first?.isUnread == true)
        #expect(inbox.first?.snoozedUntil == nil)
        #expect(await env.data.conversations(in: .unified(.snoozed)).isEmpty)

        _ = await env.engine.drainNow()
        #expect(gmail.labels(ofThread: "t2").contains("INBOX"))
        // Incoming sync doesn't drop it back to its old position.
        await env.coordinator.syncNow(account.id)
        await env.coordinator.waitForIdle(account.id)
        #expect(await subjects(env, .unified(.inbox)) == ["Older", "Newest"])
        await env.stop()
    }

    @Test func undoingASnoozeForgetsIt() async throws {
        let clock = ManualClock(now: start)
        let env = try environment(clock: clock)
        let account = try await connect(env)
        await env.data.startScheduling()
        let t1 = ConversationKey(account: account.id, conversation: ConversationID("t1"))
        let op = MailOperation(action: .snooze(until: clock.now.addingTimeInterval(600)), conversationIDs: [t1])
        await env.data.enqueue(op)
        #expect(await env.data.undo(op.id))
        #expect(await subjects(env, .unified(.inbox)) == ["Newest", "Older"])
        #expect(await env.data.conversations(in: .unified(.snoozed)).isEmpty)
        #expect(try await env.store.nextSnoozeDate() == nil)
        await env.stop()
    }

    @Test func snoozeDueWhileQuitReturnsAtLaunch() async throws {
        let clock = ManualClock(now: start)
        do {
            let env = try environment(clock: clock)
            let account = try await connect(env)
            await env.data.startScheduling()
            let t2 = ConversationKey(account: account.id, conversation: ConversationID("t2"))
            await env.data.enqueue(MailOperation(action: .snooze(until: clock.now.addingTimeInterval(600)), conversationIDs: [t2]))
            _ = await env.engine.drainNow()
            await env.stop()
        }
        // Central is quit while the snooze time passes; nobody is sleeping on the clock.
        clock.advance(by: 86_400)
        let relaunched = try environment(clock: clock)
        _ = try await connect(relaunched)
        await relaunched.data.startScheduling()
        #expect(await eventually { await subjects(relaunched, .unified(.inbox)) == ["Older", "Newest"] })
        await relaunched.stop()
    }

    @Test func snoozeDueWhileAsleepReturnsOnWake() async throws {
        let clock = StalledClock(now: start)
        let lifecycle = FakeLifecycleMonitor()
        let env = try environment(clock: clock, lifecycle: lifecycle)
        let account = try await connect(env)
        await env.data.startScheduling()
        let t2 = ConversationKey(account: account.id, conversation: ConversationID("t2"))
        await env.data.enqueue(MailOperation(action: .snooze(until: start.addingTimeInterval(600)), conversationIDs: [t2]))
        clock.set(start.addingTimeInterval(7_200))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await subjects(env, .unified(.inbox)) == ["Newest"]) // the timer slept through it
        lifecycle.send(.willSleep)
        lifecycle.send(.didWake)
        #expect(await eventually { await subjects(env, .unified(.inbox)) == ["Older", "Newest"] })
        await env.stop()
    }

    @Test func scheduledSendIsIdempotentCancellableAndSurvivesRelaunch() async throws {
        let clock = ManualClock(now: start)
        let at = start.addingTimeInterval(86_400)
        let draft = ComposeDraft(mode: .new, fromAccountID: AccountID("acct-1"), to: ["you@example.com"], subject: "Later", body: "Hi")
        do {
            let env = try environment(clock: clock)
            _ = try await connect(env)
            try await env.data.scheduleSend(draft, at: at)
            try await env.data.scheduleSend(draft, at: at.addingTimeInterval(60)) // retry: no second copy
            await env.data.send(draft)                                              // nor via Send
            let items = await env.data.scheduledSends()
            #expect(items.count == 1)
            #expect(items.first.map { if case .scheduledLater = $0.state { true } else { false } } == true)
            #expect(await env.engine.outbox.allMessages().count == 1)

            let back = try #require(await env.data.cancelScheduledSend(draft.id))
            #expect(back.subject == "Later")
            #expect(await env.data.scheduledSends().isEmpty)
            try await env.data.scheduleSend(back, at: at)
            #expect(await env.engine.outbox.allMessages().count == 1)
            await env.stop()
        }
        let relaunched = try environment(clock: clock)
        _ = try await connect(relaunched)
        let items = await relaunched.data.scheduledSends()
        #expect(items.map(\.draft.subject) == ["Later"])
        #expect(items.map(\.draft.to) == [["you@example.com"]])
        let item = try #require(items.first)
        let edited = try #require(await relaunched.data.cancelScheduledSend(item.id))
        #expect(edited.body == "Hi")
        await relaunched.stop()
    }
}

func eventually(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
