import CentralCore
import Foundation
import GRDB
import Testing
@testable import CentralStore

@Suite struct CRUDTests {
    @Test func accountsRoundTrip() async throws {
        let f = try await Fixture.make()
        var account = try #require(try await f.store.account(id: f.me.id))
        #expect(account.provider == .gmail)
        #expect(account.ownAddresses == ["me@example.com", "me.alias@example.com"])
        account.displayName = "Renamed"
        try await f.store.updateAccount(account)
        #expect(try await f.store.accounts().map(\.displayName) == ["Renamed"])
    }

    @Test func foldersUpsertWithParents() async throws {
        let f = try await Fixture.make()
        let folders = try await f.store.folders(accountID: f.me.id)
        #expect(folders.count == 6)
        let parent = try #require(folders.first { $0.providerId == "Label_1" })
        let child = try #require(folders.first { $0.providerId == "Label_2" })
        #expect(child.parentId == parent.id)
        #expect(try await f.store.folder(role: .inbox, accountID: f.me.id)?.providerId == "INBOX")
        // Renaming via upsert keeps the id.
        let renamed = try await f.store.upsertFolders([RemoteFolder(providerId: "Label_1", name: "Work", kind: .label)], accountID: f.me.id)
        #expect(renamed[0].id == parent.id)
        #expect(renamed[0].name == "Work")
    }

    @Test func upsertBuildsConversationAggregates() async throws {
        let f = try await Fixture.make()
        let ids = try await f.store.upsertMessages([
            msg("m1", thread: "t1", from: alex, subject: "Budget review", body: "Can you look at the budget?", date: daysAgo(3)),
            msg("m2", thread: "t1", from: meAddr, to: [alex], subject: "Re: Budget review", body: "Sure, will do", date: daysAgo(2), read: true, labels: ["SENT"]),
            msg("m3", thread: "t1", from: sam, subject: "Re: Budget review", body: "Adding Sam", date: daysAgo(1),
                attachments: [RemoteAttachment(providerAttachmentId: "a1", filename: "q3.xlsx", sizeBytes: 1200)]),
        ], accountID: f.me.id)
        #expect(ids.count == 3)
        let conv = try #require(try await f.store.conversation(providerThreadID: "t1", accountID: f.me.id))
        #expect(conv.messageCount == 3)
        #expect(conv.unreadCount == 2)
        #expect(conv.subject == "Budget review")
        #expect(conv.snippet == "Adding Sam")
        #expect(conv.hasAttachments)
        #expect(conv.participants.map(\.address) == [alex.address, meAddr.address, sam.address])
        #expect(conv.lastSender?.address == sam.address)
        #expect(conv.lastMessageIsFromMe == false)
        #expect(conv.lastMessageDate == daysAgo(1))
        let messages = try await f.store.messages(conversationID: conv.id!)
        #expect(messages.map(\.providerMessageId) == ["m1", "m2", "m3"])
        #expect(messages[1].isFromMe)
        #expect(messages[2].hasAttachments)
    }

    @Test func reupsertUpdatesInPlaceAndKeepsBodyWhenOmitted() async throws {
        let f = try await Fixture.make()
        let first = try await f.store.upsertMessages([msg("m1", from: alex, subject: "Hello", body: "Original body", date: daysAgo(1))], accountID: f.me.id)
        var update = msg("m1", from: alex, subject: "Hello", body: "", date: daysAgo(1), read: true)
        update.bodyText = nil // metadata-only sync
        let second = try await f.store.upsertMessages([update], accountID: f.me.id)
        #expect(first == second)
        let m = try #require(try await f.store.message(id: first[0]))
        #expect(m.isRead)
        #expect(m.bodyText == "Original body")
        let hits = try await f.store.search("original", options: f.searchOptions())
        #expect(hits.hits.map(\.messageID) == first)
    }

    @Test func flagsAndDeletes() async throws {
        let f = try await Fixture.make()
        let ids = try await f.store.upsertMessages([
            msg("m1", thread: "t1", from: alex, subject: "A", body: "a", date: daysAgo(2)),
            msg("m2", thread: "t1", from: alex, subject: "A", body: "b", date: daysAgo(1)),
        ], accountID: f.me.id)
        let conv = try #require(try await f.store.conversation(providerThreadID: "t1", accountID: f.me.id))
        try await f.store.updateFlags(conversationIDs: [conv.id!], FlagChange(read: true, starred: true))
        var updated = try #require(try await f.store.conversation(id: conv.id!))
        #expect(updated.unreadCount == 0)
        #expect(updated.isStarred)
        try await f.store.updateFlags(messageIDs: [ids[1]], FlagChange(read: false))
        updated = try #require(try await f.store.conversation(id: conv.id!))
        #expect(updated.unreadCount == 1)

        try await f.store.deleteMessages(ids: [ids[1]])
        updated = try #require(try await f.store.conversation(id: conv.id!))
        #expect(updated.messageCount == 1)
        try await f.store.deleteMessages(providerIDs: ["m1"], accountID: f.me.id)
        #expect(try await f.store.conversation(id: conv.id!) == nil)
        let ftsCount = try await f.store.dbPool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts") }
        #expect(ftsCount == 0)
    }

    @Test func attachmentsLazyCache() async throws {
        let f = try await Fixture.make()
        let ids = try await f.store.upsertMessages([
            msg("m1", from: alex, subject: "Files", body: "see attached", date: daysAgo(1),
                attachments: [RemoteAttachment(providerAttachmentId: "att-1", filename: "../../evil/report.pdf", mimeType: "application/pdf", sizeBytes: 3)]),
        ], accountID: f.me.id)
        var attachment = try #require(try await f.store.attachments(messageID: ids[0]).first)
        #expect(attachment.downloadState == .notDownloaded)
        #expect(try await f.store.cachedAttachmentURL(id: attachment.id!) == nil)

        try await f.store.markAttachmentDownloading(id: attachment.id!)
        #expect(try await f.store.attachment(id: attachment.id!)?.downloadState == .downloading)
        let url = try await f.store.storeAttachmentContent(Data("PDF".utf8), id: attachment.id!)
        #expect(url.path.hasPrefix(f.store.rootURL.appendingPathComponent("accounts/\(f.me.id)/attachments").path))
        #expect(!url.path.contains(".."))
        #expect(try Data(contentsOf: url) == Data("PDF".utf8))
        attachment = try #require(try await f.store.attachment(id: attachment.id!))
        #expect(attachment.downloadState == .downloaded)
        #expect(try await f.store.cachedAttachmentURL(id: attachment.id!) == url)

        // Re-sync of the same message preserves the cached download.
        _ = try await f.store.upsertMessages([
            msg("m1", from: alex, subject: "Files", body: "see attached", date: daysAgo(1), read: true,
                attachments: [RemoteAttachment(providerAttachmentId: "att-1", filename: "../../evil/report.pdf", mimeType: "application/pdf", sizeBytes: 3)]),
        ], accountID: f.me.id)
        #expect(try await f.store.attachment(id: attachment.id!)?.downloadState == .downloaded)

        // A purged file resets the state.
        try FileManager.default.removeItem(at: url)
        #expect(try await f.store.cachedAttachmentURL(id: attachment.id!) == nil)
        #expect(try await f.store.attachment(id: attachment.id!)?.downloadState == .notDownloaded)

        try await f.store.storeAttachmentContent(Data("again".utf8), id: attachment.id!)
        try await f.store.evictAttachmentCache(accountID: f.me.id)
        #expect(try await f.store.attachment(id: attachment.id!)?.localPath == nil)
    }

    @Test func sanitizedHTMLReference() async throws {
        let f = try await Fixture.make()
        let ids = try await f.store.upsertMessages([msg("m1", from: alex, subject: "Hi", body: "hi", date: daysAgo(1))], accountID: f.me.id)
        #expect(try await f.store.sanitizedHTML(messageID: ids[0]) == nil)
        try await f.store.storeSanitizedHTML("<p>hi</p>", messageID: ids[0])
        #expect(try await f.store.sanitizedHTML(messageID: ids[0]) == "<p>hi</p>")
        #expect(try await f.store.message(id: ids[0])?.sanitizedHTMLPath == "accounts/\(f.me.id)/bodies/\(ids[0]).html")
    }

    @Test func draftsLifecycle() async throws {
        let f = try await Fixture.make()
        var draft = try await f.store.saveDraft(Draft(accountId: f.me.id, toRecipients: [alex], subject: "Plan", bodyText: "Draft body"))
        let id = try #require(draft.id)
        draft.bodyText = "Edited"
        draft = try await f.store.saveDraft(draft)
        #expect(draft.id == id)
        #expect(try await f.store.draft(id: id)?.bodyText == "Edited")
        try await f.store.updateDraftSendState(id: id, .queued)
        #expect(try await f.store.drafts(accountID: f.me.id, states: [.queued]).map(\.id) == [id])
        #expect(try await f.store.drafts(states: [.failed]).isEmpty)
        try await f.store.updateDraftSendState(id: id, .failed, error: "offline")
        #expect(try await f.store.draft(id: id)?.lastError == "offline")
        try await f.store.deleteDraft(id: id)
        #expect(try await f.store.draft(id: id) == nil)
    }

    @Test func syncCursors() async throws {
        let f = try await Fixture.make()
        try await f.store.saveSyncState(SyncState(accountId: f.me.id, kind: .gmailHistoryId, cursor: "1001"))
        try await f.store.saveSyncState(SyncState(accountId: f.me.id, kind: .gmailHistoryId, cursor: "1002"))
        try await f.store.saveSyncState(SyncState(accountId: f.me.id, scope: "folder-inbox", kind: .graphDeltaLink, cursor: "https://graph/delta?token=x"))
        #expect(try await f.store.syncState(accountID: f.me.id)?.cursor == "1002")
        #expect(try await f.store.syncState(accountID: f.me.id, scope: "folder-inbox")?.kind == .graphDeltaLink)
        #expect(try await f.store.syncStates(accountID: f.me.id).count == 2)
        try await f.store.resetSyncState(accountID: f.me.id)
        #expect(try await f.store.syncState(accountID: f.me.id) == nil)
    }

    @Test func unknownAccountThrows() async throws {
        let store = try CentralStore.temporary()
        await #expect(throws: CentralStoreError.accountNotFound("nope")) {
            try await store.upsertMessages([msg("m", from: alex, subject: "x", body: "y", date: referenceNow)], accountID: "nope")
        }
    }
}
