import CentralCore
import Foundation
import Testing
@testable import CentralStore

@Suite struct SnoozeTests {
    private func seeded() async throws -> (Fixture, ConversationKey, ConversationKey) {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("m1", thread: "t1", from: alex, subject: "Newest", body: "a", date: daysAgo(1)),
            msg("m2", thread: "t2", from: sam, subject: "Older", body: "b", date: daysAgo(3)),
        ], accountID: f.me.id)
        return (f, ConversationKey(account: f.me.id, conversation: "t1"), ConversationKey(account: f.me.id, conversation: "t2"))
    }

    @Test func pendingSnoozesAreListedSoonestFirstAndReportedDue() async throws {
        let (f, t1, t2) = try await seeded()
        try await f.store.snooze([t1], until: referenceNow.addingTimeInterval(7_200), at: referenceNow)
        try await f.store.snooze([t2], until: referenceNow.addingTimeInterval(3_600), at: referenceNow)

        #expect(try await f.store.nextSnoozeDate() == referenceNow.addingTimeInterval(3_600))
        let listed = try await f.store.snoozedConversations(account: nil, limit: 10)
        #expect(listed.map(\.conversation.providerThreadId) == ["t2", "t1"])
        #expect(try await f.store.snoozedConversations(account: AccountID("other"), limit: 10).isEmpty)
        // Keyset paging.
        let first = try await f.store.snoozedConversations(account: f.me.id, limit: 1)
        let cursor = SnoozeCursor(until: first[0].until, conversationId: first[0].conversation.id!)
        #expect(try await f.store.snoozedConversations(account: f.me.id, limit: 1, after: cursor).map(\.conversation.providerThreadId) == ["t1"])

        #expect(try await f.store.dueSnoozes(at: referenceNow).isEmpty)
        #expect(try await f.store.dueSnoozes(at: referenceNow.addingTimeInterval(3_600)).map(\.key) == [t2])
        #expect(try await f.store.dueSnoozes(at: referenceNow.addingTimeInterval(9_000)).map(\.key) == [t2, t1])
        #expect(try await f.store.pendingSnoozes([t1, t2]) == [t1: referenceNow.addingTimeInterval(7_200), t2: referenceNow.addingTimeInterval(3_600)])
    }

    @Test func resnoozingReplacesTheTimeAndCancelForgetsIt() async throws {
        let (f, t1, _) = try await seeded()
        try await f.store.snooze([t1], until: referenceNow.addingTimeInterval(60), at: referenceNow)
        try await f.store.snooze([t1], until: referenceNow.addingTimeInterval(600), at: referenceNow)
        #expect(try await f.store.nextSnoozeDate() == referenceNow.addingTimeInterval(600))
        try await f.store.cancelSnooze([t1])
        #expect(try await f.store.nextSnoozeDate() == nil)
        #expect(try await f.store.snoozedConversations(account: nil, limit: 10).isEmpty)
    }

    @Test func returnedConversationSortsAtTheTopUntilNewerMailArrives() async throws {
        let (f, t1, t2) = try await seeded()
        try await f.store.applyMailboxAction(.archive, to: [t2])
        try await f.store.snooze([t2], until: referenceNow, at: daysAgo(0.5))

        try await f.store.markSnoozesReturned([t2], at: referenceNow)
        try await f.store.applyMailboxAction(.move(.inbox), to: [t2])
        try await f.store.applyMailboxAction(.markUnread, to: [t2])
        #expect(try await f.store.dueSnoozes(at: referenceNow.addingTimeInterval(1)).isEmpty)
        #expect(try await f.store.nextSnoozeDate() == nil)
        var inbox = try await f.store.conversations(in: .role(.inbox, account: nil))
        #expect(inbox.map(\.providerThreadId) == ["t2", "t1"])
        #expect(inbox.first?.lastMessageDate == referenceNow)
        #expect(inbox.first?.isUnread == true)

        // Sync re-deriving the aggregates keeps the return position…
        try await f.store.upsertMessages([msg("m2", thread: "t2", from: sam, subject: "Older", body: "b", date: daysAgo(3))], accountID: f.me.id)
        inbox = try await f.store.conversations(in: .role(.inbox, account: nil))
        #expect(inbox.map(\.providerThreadId) == ["t2", "t1"])
        // …until a newer message lands somewhere else.
        try await f.store.upsertMessages([msg("m3", thread: "t1", from: alex, subject: "Newest", body: "c", date: referenceNow.addingTimeInterval(60))],
                                         accountID: f.me.id)
        inbox = try await f.store.conversations(in: .role(.inbox, account: nil))
        #expect(inbox.map(\.providerThreadId) == ["t1", "t2"])
        _ = t1
    }

    @Test func removingTheAccountRemovesItsSnoozes() async throws {
        let (f, t1, _) = try await seeded()
        try await f.store.snooze([t1], until: referenceNow, at: referenceNow)
        try await f.store.removeAccount(id: f.me.id)
        #expect(try await f.store.nextSnoozeDate() == nil)
    }
}
