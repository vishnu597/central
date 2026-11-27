import CentralCore
import Foundation
import Testing
@testable import CentralStore

@Suite struct ReplyStatusTests {
    @Test func derivedFromConversationData() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            // Recruiter wrote, I never answered.
            msg("r1", thread: "unanswered", from: jordan, subject: "Role", body: "Interested?", date: daysAgo(10)),
            // I replied last.
            msg("a1", thread: "replied", from: alex, subject: "Q", body: "?", date: daysAgo(5)),
            msg("a2", thread: "replied", from: meAddr, to: [alex], subject: "Re: Q", body: "!", date: daysAgo(4), labels: ["SENT"]),
            // I replied, then they wrote again.
            msg("s1", thread: "back", from: sam, subject: "Plan", body: "1", date: daysAgo(6)),
            msg("s2", thread: "back", from: EmailAddress(address: "ME.ALIAS@example.com"), to: [sam], subject: "Re: Plan", body: "2", date: daysAgo(5), labels: ["SENT"]),
            msg("s3", thread: "back", from: sam, subject: "Re: Plan", body: "3", date: daysAgo(1)),
            // Only my own message.
            msg("o1", thread: "outbound", from: meAddr, to: [sam], subject: "Ping", body: "ping", date: daysAgo(3), labels: ["SENT"]),
            // A draft reply does not count as replying.
            msg("d0", thread: "drafted", from: alex, subject: "Draft me", body: "x", date: daysAgo(2)),
            msg("d1", thread: "drafted", from: meAddr, subject: "Re: Draft me", body: "draft", date: daysAgo(1), labels: ["DRAFT"], draft: true),
        ], accountID: f.me.id)

        func status(_ thread: String) async throws -> ReplyStatus? {
            try await f.store.conversation(providerThreadID: thread, accountID: f.me.id)?.replyStatus
        }
        #expect(try await status("unanswered") == .needsReply)
        #expect(try await status("replied") == .replied)
        #expect(try await status("back") == .needsReply) // alias counts as me
        #expect(try await status("outbound") == .sentOnly)
        #expect(try await status("drafted") == .needsReply)

        let needsReply = try await f.store.conversations(replyStatus: .needsReply).map(\.providerThreadId)
        #expect(Set(needsReply) == ["unanswered", "back", "drafted"])
        let never = try await f.store.conversations(replyStatus: .neverReplied).map(\.providerThreadId)
        #expect(Set(never) == ["unanswered", "drafted"])
        let awaiting = try await f.store.conversations(replyStatus: .awaitingOthers).map(\.providerThreadId)
        #expect(Set(awaiting) == ["replied", "outbound"])
        let stale = try await f.store.conversations(replyStatus: .needsReply, olderThan: 7 * 86400, now: referenceNow)
        #expect(stale.map(\.providerThreadId) == ["unanswered"])
        let inboxOnly = try await f.store.conversations(replyStatus: .awaitingOthers, role: .inbox)
        #expect(inboxOnly.map(\.providerThreadId) == ["replied"])

        // "recruiters I haven't replied to" = free text + deterministic reply status.
        let hits = try await f.store.searchConversations("is:unreplied role", options: f.searchOptions())
        #expect(hits.map(\.conversation.providerThreadId) == ["unanswered"])
    }

    @Test func aliasChangeRecomputesFromMe() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("x1", thread: "t", from: alex, subject: "Hi", body: "hi", date: daysAgo(2)),
            msg("x2", thread: "t", from: EmailAddress(address: "new.alias@example.com"), to: [alex], subject: "Re: Hi", body: "yo", date: daysAgo(1)),
        ], accountID: f.me.id)
        #expect(try await f.store.conversation(providerThreadID: "t", accountID: f.me.id)?.replyStatus == .needsReply)
        var account = f.me
        account.aliases.append("new.alias@example.com")
        try await f.store.updateAccount(account)
        #expect(try await f.store.conversation(providerThreadID: "t", accountID: f.me.id)?.replyStatus == .replied)
    }
}
