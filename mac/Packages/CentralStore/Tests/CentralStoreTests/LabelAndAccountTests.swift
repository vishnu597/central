import CentralCore
import Foundation
import GRDB
import Testing
@testable import CentralStore

@Suite struct LabelMembershipTests {
    @Test func membershipDrivesMailboxLists() async throws {
        let f = try await Fixture.make()
        let ids = try await f.store.upsertMessages([
            msg("m1", from: alex, subject: "One", body: "1", date: daysAgo(3), labels: ["INBOX", "Label_1"]),
            msg("m2", from: sam, subject: "Two", body: "2", date: daysAgo(2), labels: ["INBOX"]),
            msg("m3", from: sam, subject: "Three", body: "3", date: daysAgo(1), labels: ["Label_1"]),
        ], accountID: f.me.id)
        let inbox = try #require(try await f.store.folder(role: .inbox, accountID: f.me.id))
        let projects = try #require(try await f.store.folders(accountID: f.me.id).first { $0.providerId == "Label_1" })

        #expect(try await f.store.conversations(in: .folder(inbox.id!)).map(\.subject) == ["Two", "One"])
        #expect(try await f.store.conversations(in: .folder(projects.id!)).map(\.subject) == ["Three", "One"])
        #expect(try await f.store.folders(messageID: ids[0]).map(\.providerId).sorted() == ["INBOX", "Label_1"])

        // Archive (remove INBOX label).
        try await f.store.removeFolders([inbox.id!], fromMessages: [ids[0]])
        #expect(try await f.store.conversations(in: .role(.inbox, account: f.me.id)).map(\.subject) == ["Two"])
        #expect(try await f.store.conversations(in: .allMail(account: nil)).count == 3)

        // Provider delta by provider ids, including a label we have never seen.
        try await f.store.applyLabelChanges(accountID: f.me.id, providerMessageID: "m3", added: ["INBOX", "Label_99"], removed: ["Label_1"])
        #expect(try await f.store.folders(messageID: ids[2]).map(\.providerId).sorted() == ["INBOX", "Label_99"])
        #expect(try await f.store.conversations(in: .folder(projects.id!)).map(\.subject) == ["One"])

        // Trash hides from all mail.
        let trash = try #require(try await f.store.folder(role: .trash, accountID: f.me.id))
        try await f.store.setFolders([trash.id!], forMessages: [ids[1]])
        #expect(try await f.store.conversations(in: .allMail(account: f.me.id)).map(\.subject) == ["Three", "One"])
        #expect(try await f.store.conversations(in: .folder(trash.id!)).map(\.subject) == ["Two"])
    }

    @Test func unreadCountsAndPagination() async throws {
        let f = try await Fixture.make()
        let inputs = (0 ..< 25).map { i in
            msg("m\(i)", from: alex, subject: "S\(i)", body: "b", date: daysAgo(Double(i)), read: i % 2 == 0)
        }
        try await f.store.upsertMessages(inputs, accountID: f.me.id)
        let inbox = try #require(try await f.store.folder(role: .inbox, accountID: f.me.id))
        #expect(try await f.store.unreadConversationCounts()[inbox.id!] == 12)

        let page1 = try await f.store.conversations(in: .folder(inbox.id!), limit: 10)
        let page2 = try await f.store.conversations(in: .folder(inbox.id!), limit: 10, after: ConversationCursor(after: page1.last!))
        let page3 = try await f.store.conversations(in: .folder(inbox.id!), limit: 10, after: ConversationCursor(after: page2.last!))
        #expect(page1.count == 10 && page2.count == 10 && page3.count == 5)
        #expect(Set((page1 + page2 + page3).map(\.id)).count == 25)
        #expect(page1.first?.subject == "S0")
    }

    @Test func unifiedInboxAcrossAccounts() async throws {
        let f = try await Fixture.make()
        let work = try await f.store.addAccount(Account(provider: .outlook, emailAddress: "me@work.com"))
        try await f.store.upsertFolders([RemoteFolder(providerId: "AAMk-inbox", name: "Inbox", kind: .folder, role: .inbox, isSystem: true)], accountID: work.id)
        try await f.store.upsertMessages([msg("g1", from: alex, subject: "Gmail", body: "x", date: daysAgo(2))], accountID: f.me.id)
        try await f.store.upsertMessages([msg("o1", from: sam, to: [EmailAddress(address: "me@work.com")], subject: "Outlook", body: "y", date: daysAgo(1), labels: ["AAMk-inbox"])], accountID: work.id)
        #expect(try await f.store.conversations(in: .role(.inbox, account: nil)).map(\.subject) == ["Outlook", "Gmail"])
        #expect(try await f.store.conversations(in: .role(.inbox, account: work.id)).map(\.subject) == ["Outlook"])
    }

    @Test func observationEmitsOnChange() async throws {
        let f = try await Fixture.make()
        let stream = f.store.observeConversations(in: .role(.inbox, account: nil), limit: 50)
        var iterator = stream.makeAsyncIterator()
        let initial = try await iterator.next()
        #expect(initial?.isEmpty == true)
        try await f.store.upsertMessages([msg("m1", from: alex, subject: "Live", body: "x", date: daysAgo(1))], accountID: f.me.id)
        let next = try await iterator.next()
        #expect(next?.map(\.subject) == ["Live"])
        let conv = try #require(next?.first)
        try await f.store.updateFlags(conversationIDs: [conv.id!], FlagChange(read: true))
        let afterRead = try await iterator.next()
        #expect(afterRead?.first?.unreadCount == 0)
    }

    @Test func movingMessageBetweenThreadsRefreshesBoth() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("m1", thread: "t1", from: alex, subject: "A", body: "a", date: daysAgo(2)),
            msg("m2", thread: "t1", from: alex, subject: "A", body: "b", date: daysAgo(1)),
        ], accountID: f.me.id)
        try await f.store.upsertMessages([msg("m2", thread: "t2", from: alex, subject: "B", body: "b", date: daysAgo(1))], accountID: f.me.id)
        #expect(try await f.store.conversation(providerThreadID: "t1", accountID: f.me.id)?.messageCount == 1)
        #expect(try await f.store.conversation(providerThreadID: "t2", accountID: f.me.id)?.messageCount == 1)
    }
}

@Suite struct AccountRemovalTests {
    @Test func removeAccountDeletesAllLocalDataAndFiles() async throws {
        let f = try await Fixture.make()
        let other = try await f.store.addAccount(Account(provider: .outlook, emailAddress: "other@work.com"))
        try await f.store.upsertFolders([RemoteFolder(providerId: "inbox", name: "Inbox", kind: .folder, role: .inbox)], accountID: other.id)

        let mine = try await f.store.upsertMessages([
            msg("m1", from: alex, subject: "Secret budget", body: "confidential numbers", date: daysAgo(1),
                attachments: [RemoteAttachment(providerAttachmentId: "a", filename: "numbers.xlsx")]),
        ], accountID: f.me.id)
        try await f.store.upsertMessages([msg("o1", from: sam, subject: "Other budget", body: "public numbers", date: daysAgo(1), labels: ["inbox"])], accountID: other.id)
        let att = try #require(try await f.store.attachments(messageID: mine[0]).first)
        let fileURL = try await f.store.storeAttachmentContent(Data([1, 2, 3]), id: att.id!)
        try await f.store.storeSanitizedHTML("<b>secret</b>", messageID: mine[0])
        try await f.store.saveDraft(Draft(accountId: f.me.id, subject: "draft"))
        try await f.store.saveSyncState(SyncState(accountId: f.me.id, kind: .gmailHistoryId, cursor: "1"))

        try await f.store.removeAccount(id: f.me.id)

        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: f.store.accountDirectory(f.me.id).path))
        let counts = try await f.store.dbPool.read { db -> [String: Int] in
            var result: [String: Int] = [:]
            for table in ["folder", "conversation", "message", "attachment", "draft", "syncState", "conversationFolder"] {
                result[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE accountId = ?", arguments: [f.me.id])
            }
            result["messageFolder"] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageFolder mf JOIN message m ON m.id = mf.messageId WHERE m.accountId = ?", arguments: [f.me.id])
            result["fts"] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts")
            return result
        }
        for (table, count) in counts where table != "fts" {
            #expect(count == 0, "\(table) still has rows")
        }
        #expect(counts["fts"] == 1) // only the other account's message remains indexed
        let hits = try await f.store.search("budget", options: f.searchOptions())
        #expect(hits.hits.map(\.accountID) == [other.id])
        #expect(try await f.store.accounts().map(\.id) == [other.id])
    }

    @Test func cascadeDeleteAlsoCleansFTS() async throws {
        // Deleting an account row directly (FK cascade) must not orphan FTS rows.
        let f = try await Fixture.make()
        try await f.store.upsertMessages([msg("m1", from: alex, subject: "x", body: "orphan check", date: daysAgo(1))], accountID: f.me.id)
        try await f.store.dbPool.write { db in try db.execute(sql: "DELETE FROM account") }
        let n = try await f.store.dbPool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts") }
        #expect(n == 0)
    }
}
