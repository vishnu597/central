import CentralCore
import Foundation
import Testing
@testable import CentralStore

@Suite struct MailboxStateTests {
    @Test func gmailStateRoundTripsThroughActions() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("m1", thread: "t1", from: alex, subject: "Plan", body: "a", date: daysAgo(2), labels: ["INBOX", "Label_1"]),
            msg("m2", thread: "t1", from: sam, subject: "Re: Plan", body: "b", date: daysAgo(1), read: true, labels: ["INBOX"]),
        ], accountID: f.me.id)
        let key = ConversationKey(account: f.me.id, conversation: "t1")
        let initial = try #require(try await f.store.conversationStates([key])[key])
        #expect(initial == ConversationState(isRead: false, isStarred: false, location: .inbox, labels: ["Label_1"]))

        try await f.store.applyMailboxAction(.archive, to: [key])
        try await f.store.applyMailboxAction(.markRead, to: [key])
        try await f.store.applyMailboxAction(.star, to: [key])
        try await f.store.applyMailboxAction(.removeLabel("Label_1"), to: [key])
        let changed = try #require(try await f.store.conversationStates([key])[key])
        #expect(changed == ConversationState(isRead: true, isStarred: true, location: .archive, labels: []))
        #expect(try await f.store.conversations(in: .role(.inbox, account: f.me.id)).isEmpty)
        #expect(try await f.store.conversations(in: .archived(account: nil)).map(\.providerThreadId) == ["t1"])

        try await f.store.replaceConversationState(initial, for: key)
        #expect(try await f.store.conversationStates([key])[key] == initial)
        try await f.store.applyMailboxAction(.trash, to: [key])
        #expect(try await f.store.conversationStates([key])[key]?.location == .trash)
        #expect(try await f.store.conversations(in: .role(.trash, account: f.me.id)).count == 1)

        try await f.store.replaceConversationState(nil, for: key)
        #expect(try await f.store.conversationStates([key]).isEmpty)
    }

    @Test func outlookMovesKeepSentItemsInPlace() async throws {
        let store = try CentralStore.temporary()
        let me = try await store.addAccount(Account(provider: .outlook, emailAddress: "me@example.com"))
        try await store.upsertFolders([
            RemoteFolder(providerId: "IN", name: "Inbox", kind: .folder, role: .inbox, isSystem: true),
            RemoteFolder(providerId: "SENT", name: "Sent Items", kind: .folder, role: .sent, isSystem: true),
            RemoteFolder(providerId: "PROJ", name: "Projects", kind: .folder),
        ], accountID: me.id)
        try await store.upsertMessages([
            msg("m1", thread: "c1", from: alex, subject: "Plan", body: "a", date: daysAgo(2), labels: ["IN"]),
            msg("m2", thread: "c1", from: meAddr, subject: "Re: Plan", body: "b", date: daysAgo(1), read: true, labels: ["SENT"]),
        ], accountID: me.id)
        let key = ConversationKey(account: me.id, conversation: "c1")
        try await store.applyMailboxAction(.move(.folder("PROJ")), to: [key])
        #expect(try await store.conversationStates([key])[key]?.location == .folder("PROJ"))
        try await store.applyMailboxAction(.archive, to: [key])
        #expect(try await store.conversationStates([key])[key]?.location == .archive)
        let sent = try #require(try await store.messageIDs(providerIDs: ["m2"], accountID: me.id)["m2"])
        #expect(try await store.folders(messageID: sent).map(\.providerId) == ["SENT"])
        // The placeholder archive folder uses Graph's well-known name until folders sync.
        #expect(try await store.folder(role: .archive, accountID: me.id)?.providerId == "archive")
        try await store.applyMailboxAction(.star, to: [key])
        #expect(try await store.conversation(key: key)?.isFlagged == true)
    }

    @Test func syncBatchesAreAtomicWithCursorsAndSweep() async throws {
        let f = try await Fixture.make()
        let cursor = SyncCursor(kind: .gmailHistoryId, value: "42")
        let result = try await f.store.applySyncBatch(SyncBatch(
            phase: .initial,
            upserts: [
                { var m = msg("m1", thread: "t1", from: alex, subject: "Hi", body: "x", date: daysAgo(1)); m.bodyHTML = "<p>Hi</p>"; return m }(),
                msg("m2", thread: "t2", from: sam, subject: "Yo", body: "y", date: daysAgo(2)),
            ],
            cursor: cursor), accountID: f.me.id, sanitizeHTML: { $0.uppercased() })
        #expect(result.touchedConversations == [ConversationKey(account: f.me.id, conversation: "t1"), ConversationKey(account: f.me.id, conversation: "t2")])
        #expect(try await f.store.syncCursors(accountID: f.me.id) == [cursor])
        #expect(try await f.store.sanitizedHTML(messageID: result.upsertedMessageIDs[0]) == "<P>HI</P>")

        // Deletion and sweep.
        try await f.store.applySyncBatch(SyncBatch(phase: .incremental, deletedMessageIDs: ["m2"]), accountID: f.me.id)
        #expect(try await f.store.conversations(in: .allMail(account: nil)).map(\.providerThreadId) == ["t1"])
        let swept = try await f.store.sweepSnapshot(accountID: f.me.id, scope: "", seenProviderIDs: [])
        #expect(swept == [ConversationKey(account: f.me.id, conversation: "t1")])
        #expect(try await f.store.conversations(in: .allMail(account: nil)).isEmpty)
    }

    @Test func folderScopedRemovalsOnlyDeleteOrphans() async throws {
        let store = try CentralStore.temporary()
        let me = try await store.addAccount(Account(provider: .outlook, emailAddress: "me@example.com"))
        try await store.upsertMessages([
            msg("m1", thread: "c1", from: alex, subject: "Moved", body: "a", date: daysAgo(2), labels: ["IN"]),
            msg("m2", thread: "c2", from: alex, subject: "Deleted", body: "b", date: daysAgo(1), labels: ["IN"]),
        ], accountID: me.id)
        // m1 moved IN → ARCHIVE (archive delta first), m2 disappeared.
        try await store.applySyncBatch(SyncBatch(phase: .incremental, scope: "ARCH",
            upserts: [msg("m1", thread: "c1", from: alex, subject: "Moved", body: "a", date: daysAgo(2), labels: ["ARCH"])]), accountID: me.id)
        try await store.applySyncBatch(SyncBatch(phase: .incremental, scope: "IN", removedFromScope: ["m1", "m2"]), accountID: me.id)
        #expect(try await store.conversations(in: .allMail(account: me.id)).map(\.providerThreadId) == ["c1"])
    }
}
