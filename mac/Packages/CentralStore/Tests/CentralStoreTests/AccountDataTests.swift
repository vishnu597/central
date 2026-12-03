import CentralCore
import Foundation
import GRDB
import Testing
@testable import CentralStore

@Suite struct ContactSuggestionTests {
    @Test func ranksPeopleByFrequencyAndRecencySendingCountsMore() async throws {
        let f = try await Fixture.make()
        let jo = EmailAddress(name: "Jo Park", address: "jo.park@acme.com")
        let joan = EmailAddress(name: "Joan Smith", address: "joan@globex.io")
        let john = EmailAddress(name: "John Old", address: "john@old.example")
        try await f.store.upsertMessages([
            // Joan wrote twice recently (and was cc'd once); I wrote to Jo twice; John wrote once, years ago.
            msg("r1", from: joan, subject: "a", body: "a", date: daysAgo(1)),
            msg("r2", from: joan, subject: "b", body: "b", date: daysAgo(2)),
            msg("s1", from: meAddr, to: [jo], subject: "c", body: "c", date: daysAgo(3), labels: ["SENT"]),
            msg("s2", from: meAddr, to: [jo], cc: [joan], subject: "d", body: "d", date: daysAgo(4), labels: ["SENT"]),
            msg("o1", from: john, subject: "e", body: "e", date: daysAgo(900)),
            msg("n1", from: EmailAddress(name: "Jobs", address: "noreply@jobs.example"), subject: "f", body: "f", date: daysAgo(1)),
            msg("d1", from: meAddr, to: [EmailAddress(name: "Joker", address: "joker@x.example")], subject: "g", body: "g",
                date: daysAgo(1), labels: ["DRAFT"], draft: true),
        ], accountID: f.me.id)

        let hits = try await f.store.contactSuggestions(matching: "jo", now: referenceNow)
        // Jo: 2 sent (×3) beats Joan's 2 received + 1 cc; John is stale; automated and draft-only addresses never appear.
        #expect(hits.map(\.address) == ["jo.park@acme.com", "joan@globex.io", "john@old.example"])
        #expect(hits[0].name == "Jo Park" && hits[0].sentCount == 2)
        #expect(hits[1].name == "Joan Smith" && hits[1].receivedCount == 2 && hits[1].sentCount == 1)

        // Any word of the name or address, several terms narrow it, case and punctuation don't matter.
        #expect(try await f.store.contactSuggestions(matching: "park", now: referenceNow).map(\.address) == ["jo.park@acme.com"])
        #expect(try await f.store.contactSuggestions(matching: "JO acme", now: referenceNow).map(\.address) == ["jo.park@acme.com"])
        #expect(try await f.store.contactSuggestions(matching: "globex.io", now: referenceNow).map(\.address) == ["joan@globex.io"])
        #expect(try await f.store.contactSuggestions(matching: "  ", now: referenceNow).isEmpty)
        #expect(try await f.store.contactSuggestions(matching: "\"*)(", now: referenceNow).isEmpty)
    }

    @Test func impersonatorsUsingMyNameDoNotCrowdOutMyOwnAddress() async throws {
        // Observed: typing "vishnupb" offered 8 one-off spam senders whose display name was the
        // user's own address local part, and never the user's own address.
        let store = try CentralStore.temporary()
        let me = try await store.addAccount(Account(provider: .gmail, emailAddress: "vishnupb597@gmail.com", displayName: "Vishnu PB"))
        try await store.replaceSendIdentities([
            SendIdentity(accountID: me.id, address: "vishnupb597@gmail.com", displayName: "Vishnu PB", isPrimary: true),
            SendIdentity(accountID: me.id, address: "vishnupb@work.example", displayName: "Vishnu PB"),
        ], accountID: me.id)
        let meAddress = EmailAddress(name: "Vishnu PB", address: "vishnupb597@gmail.com")
        var mail = (0..<10).map { i in
            msg("spam\(i)", from: EmailAddress(name: "vishnupb597", address: "alert-\(i)-1894\(i)@hchfy\(i).zxy"),
                to: [meAddress], subject: "Action required", body: "x", date: daysAgo(Double(i)))
        }
        // A repeat impersonator stays reachable but sinks to the bottom.
        mail += [msg("spamA", from: EmailAddress(name: "VishnuPB", address: "alert-0980@ciben.rbq"), to: [meAddress],
                     subject: "a", body: "x", date: daysAgo(1)),
                 msg("spamB", from: EmailAddress(name: "VishnuPB", address: "alert-0980@ciben.rbq"), to: [meAddress],
                     subject: "b", body: "x", date: daysAgo(2)),
                 // A real person I write to, matching by name only.
                 msg("s1", from: meAddress, to: [EmailAddress(name: "Vishnupb Fan Club", address: "club@fans.example")],
                     subject: "c", body: "x", date: daysAgo(3), labels: ["SENT"]),
                 // A stranger whose address matches, who wrote once without using my name.
                 msg("r1", from: EmailAddress(name: "Newsletter", address: "vishnupb.news@letters.example"), to: [meAddress],
                     subject: "d", body: "x", date: daysAgo(1))]
        try await store.upsertMessages(mail, accountID: me.id)

        let hits = try await store.contactSuggestions(matching: "vishnupb", now: referenceNow)
        #expect(hits.map(\.address) == ["vishnupb597@gmail.com", "vishnupb@work.example", "club@fans.example",
                                        "vishnupb.news@letters.example", "alert-0980@ciben.rbq"])
        #expect(hits[0].name == "Vishnu PB")
        #expect(!hits.contains { $0.address.hasSuffix(".zxy") })
    }

    @Test func addressMatchesOutrankNameOnlyMatchesAmongStrangers() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("r1", from: EmailAddress(name: "Kim Lee", address: "promo@shop.example"), subject: "a", body: "a", date: daysAgo(1)),
            msg("r2", from: EmailAddress(name: "Kim Lee", address: "promo@shop.example"), subject: "b", body: "b", date: daysAgo(1)),
            msg("r3", from: EmailAddress(name: "K", address: "kim@acme.example"), subject: "c", body: "c", date: daysAgo(5)),
        ], accountID: f.me.id)
        #expect(try await f.store.contactSuggestions(matching: "kim", now: referenceNow).map(\.address)
                == ["kim@acme.example", "promo@shop.example"])
        // Own addresses and aliases are offered too.
        #expect(try await f.store.contactSuggestions(matching: "me", now: referenceNow).map(\.address)
                == ["me.alias@example.com", "me@example.com"])
    }

    @Test func resyncingAMessageDoesNotCountItTwice() async throws {
        let f = try await Fixture.make()
        let m = msg("r1", from: sam, subject: "a", body: "a", date: daysAgo(1))
        try await f.store.upsertMessages([m], accountID: f.me.id)
        try await f.store.upsertMessages([m], accountID: f.me.id)
        #expect(try await f.store.contactSuggestions(matching: "sam", now: referenceNow).first?.receivedCount == 1)
    }

    @Test func mergesAcrossAccountsAndFiltersByAccount() async throws {
        let f = try await Fixture.make()
        let work = try await f.store.addAccount(Account(provider: .outlook, emailAddress: "me@work.com"))
        try await f.store.upsertMessages([msg("a", from: sam, subject: "a", body: "a", date: daysAgo(1))], accountID: f.me.id)
        try await f.store.upsertMessages([msg("b", from: sam, subject: "b", body: "b", date: daysAgo(1), labels: [])], accountID: work.id)
        #expect(try await f.store.contactSuggestions(matching: "sam", now: referenceNow).map(\.receivedCount) == [2])
        #expect(try await f.store.contactSuggestions(matching: "sam", accountID: work.id, now: referenceNow).map(\.receivedCount) == [1])
    }

    @Test func migrationBackfillsContactsFromExistingMail() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CentralStore-mig4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let pool = try DatabasePool(path: dir.appendingPathComponent("central.sqlite").path)
            try CentralSchema.migrator.migrate(pool, upTo: "v3_listIndexes")
            try await pool.write { db in
                try db.execute(sql: """
                    INSERT INTO account (id, provider, emailAddress, createdAt) VALUES ('a1', 'gmail', 'me@y.z', 0);
                    INSERT INTO conversation (id, accountId, providerThreadId, firstMessageDate, lastMessageDate) VALUES (1, 'a1', 't1', 0, 10);
                    INSERT INTO message (accountId, conversationId, providerMessageId, providerThreadId, fromName, fromAddress,
                                         toRecipients, internalDate, isFromMe)
                    VALUES ('a1', 1, 'm1', 't1', 'Ann Lee', 'Ann@Example.com', '[{"address":"me@y.z"}]', 10, 0),
                           ('a1', 1, 'm2', 't1', NULL, 'me@y.z', '[{"address":"ann@example.com","name":"Ann"},{"address":"bo@example.com"}]', 20, 1),
                           ('a1', 1, 'm3', 't1', NULL, 'no-reply@example.com', '[]', 30, 0);
                    """)
            }
            try pool.close()
        }
        let store = try CentralStore(directory: dir)
        let ann = try #require(try await store.contactSuggestions(matching: "ann").first)
        #expect(ann.address == "ann@example.com" && ann.sentCount == 1 && ann.receivedCount == 1)
        #expect(try await store.contactSuggestions(matching: "bo").map(\.address) == ["bo@example.com"])
        #expect(try await store.contactSuggestions(matching: "reply").isEmpty)
    }
}

@Suite struct SendIdentityTests {
    @Test func replacingKeepsUserSignaturesAndUpdatesAliases() async throws {
        let f = try await Fixture.make()
        try await f.store.replaceSendIdentities([
            SendIdentity(accountID: f.me.id, address: "me@example.com", displayName: "Me", isPrimary: true, providerSignature: "Me"),
            SendIdentity(accountID: f.me.id, address: "team@example.com", displayName: "Team", isDefault: true),
        ], accountID: f.me.id)
        try await f.store.setSignature("Cheers, Team", accountID: f.me.id, address: "TEAM@example.com")

        // A later refresh from the provider doesn't clobber the edit; a removed alias goes away.
        try await f.store.replaceSendIdentities([
            SendIdentity(accountID: f.me.id, address: "me@example.com", displayName: "Me", isPrimary: true, providerSignature: "Me 2"),
            SendIdentity(accountID: f.me.id, address: "team@example.com", displayName: "Team", isDefault: true, providerSignature: "T"),
        ], accountID: f.me.id)
        let identities = try await f.store.sendIdentities(accountID: f.me.id)
        #expect(identities.map(\.address) == ["me@example.com", "team@example.com"])
        #expect(identities[0].signature == "Me 2")
        #expect(identities[1].signature == "Cheers, Team")
        #expect(try await f.store.account(id: f.me.id)?.aliases == ["team@example.com"])

        // Mail sent from the alias now counts as mine.
        try await f.store.upsertMessages([msg("m1", from: EmailAddress(address: "team@example.com"), subject: "x", body: "x", date: daysAgo(1))],
                                         accountID: f.me.id)
        let mine = try await f.store.dbPool.read { db in try Bool.fetchOne(db, sql: "SELECT isFromMe FROM message WHERE providerMessageId = 'm1'") }
        #expect(mine == true)

        try await f.store.replaceSendIdentities([
            SendIdentity(accountID: f.me.id, address: "me@example.com", isPrimary: true),
        ], accountID: f.me.id)
        #expect(try await f.store.sendIdentities(accountID: f.me.id).map(\.address) == ["me@example.com"])
        #expect(try await f.store.account(id: f.me.id)?.aliases.isEmpty == true)
    }

    @Test func signatureForAnAccountWithoutStoredIdentitiesCreatesThePrimary() async throws {
        let f = try await Fixture.make(provider: .outlook, email: "me@work.com")
        try await f.store.setSignature("— Me", accountID: f.me.id, address: "me@work.com")
        let identity = try #require(try await f.store.sendIdentities().first)
        #expect(identity.isPrimary && identity.signature == "— Me")
        try await f.store.setSignature(nil, accountID: f.me.id, address: "me@work.com")
        #expect(try await f.store.sendIdentities().first?.customSignature == nil)
    }
}

@Suite struct MultiAccountListingTests {
    /// Unified lists merge both accounts newest-first and page without repeats; per-account
    /// scopes only ever return that account's rows.
    @Test func unifiedAndPerAccountScopesAcrossTwoAccounts() async throws {
        let f = try await Fixture.make()
        let work = try await f.store.addAccount(Account(provider: .outlook, emailAddress: "me@work.com", sortOrder: 1))
        try await f.store.upsertFolders([
            RemoteFolder(providerId: "in", name: "Inbox", kind: .folder, role: .inbox, isSystem: true),
            RemoteFolder(providerId: "arch", name: "Archive", kind: .folder, role: .archive, isSystem: true),
            RemoteFolder(providerId: "trash", name: "Deleted Items", kind: .folder, role: .trash, isSystem: true),
        ], accountID: work.id)
        var gmail: [RemoteMessage] = [], outlook: [RemoteMessage] = []
        for i in 0 ..< 6 {
            gmail.append(msg("g\(i)", from: alex, subject: "G\(i)", body: "x", date: daysAgo(Double(i * 2)), starred: i == 0))
            outlook.append(msg("o\(i)", from: sam, subject: "O\(i)", body: "y", date: daysAgo(Double(i * 2 + 1)), labels: ["in"]))
        }
        gmail.append(msg("g-arch", from: alex, subject: "G-archived", body: "x", date: daysAgo(0.5), labels: []))
        outlook.append(msg("o-arch", from: sam, subject: "O-archived", body: "y", date: daysAgo(0.6), labels: ["arch"]))
        outlook.append(msg("o-trash", from: sam, subject: "O-trash", body: "y", date: daysAgo(0.7), starred: true, labels: ["trash"]))
        try await f.store.upsertMessages(gmail, accountID: f.me.id)
        try await f.store.upsertMessages(outlook, accountID: work.id)

        // Unified inbox: interleaved by date, paged 5 at a time without gaps or repeats.
        var all: [Conversation] = []
        var cursor: ConversationCursor?
        repeat {
            let page = try await f.store.conversations(in: .role(.inbox, account: nil), limit: 5, after: cursor)
            all += page
            cursor = page.count == 5 ? ConversationCursor(after: page.last!) : nil
        } while cursor != nil
        #expect(all.map(\.subject) == ["G0", "O0", "G1", "O1", "G2", "O2", "G3", "O3", "G4", "O4", "G5", "O5"])

        // Per-account filtering.
        #expect(try await f.store.conversations(in: .role(.inbox, account: work.id), limit: 50).allSatisfy { $0.accountId == work.id })
        #expect(try await f.store.conversations(in: .role(.inbox, account: f.me.id), limit: 50).count == 6)
        #expect(try await f.store.conversations(in: .archived(account: nil), limit: 50).map(\.subject) == ["G-archived", "O-archived"])
        #expect(try await f.store.conversations(in: .archived(account: work.id), limit: 50).map(\.subject) == ["O-archived"])
        // Starred excludes trash; per account only that account's.
        #expect(try await f.store.conversations(in: .starredOrFlagged(account: nil), limit: 50).map(\.subject) == ["G0"])
        #expect(try await f.store.conversations(in: .starredOrFlagged(account: work.id), limit: 50).isEmpty)
        #expect(try await f.store.conversations(in: .role(.trash, account: nil), limit: 50).map(\.subject) == ["O-trash"])

        // Unread counts are per folder, so each account's inbox count stands alone.
        let counts = try await f.store.unreadConversationCounts()
        let gInbox = try #require(try await f.store.folder(role: .inbox, accountID: f.me.id))
        let oInbox = try #require(try await f.store.folder(role: .inbox, accountID: work.id))
        #expect(counts[gInbox.id!] == 6 && counts[oInbox.id!] == 6)

        // Search can be restricted to one account.
        let hits = try await f.store.searchConversations("O1", options: f.searchOptions { $0.accountIDs = [work.id] })
        #expect(hits.map(\.conversation.accountId) == [work.id])
        let none = try await f.store.searchConversations("O1", options: f.searchOptions { $0.accountIDs = [f.me.id] })
        #expect(none.isEmpty)
    }
}

@Suite struct AccountRemovalCompletenessTests {
    @Test func removingAnAccountLeavesNoIdentitiesOrContactsBehind() async throws {
        let f = try await Fixture.make()
        let other = try await f.store.addAccount(Account(provider: .outlook, emailAddress: "other@work.com"))
        try await f.store.upsertMessages([msg("m1", from: sam, subject: "x", body: "x", date: daysAgo(1))], accountID: f.me.id)
        try await f.store.upsertMessages([msg("o1", from: jordan, subject: "y", body: "y", date: daysAgo(1), labels: [])], accountID: other.id)
        try await f.store.replaceSendIdentities([SendIdentity(accountID: f.me.id, address: "me@example.com", isPrimary: true)], accountID: f.me.id)
        try await f.store.setSignature("sig", accountID: other.id, address: "other@work.com")

        try await f.store.removeAccount(id: f.me.id)

        let leftovers = try await f.store.dbPool.read { db -> [String: Int] in
            [
                "sendIdentity": try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sendIdentity WHERE accountId = ?", arguments: [f.me.id]) ?? -1,
                "contact": try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact WHERE accountId = ?", arguments: [f.me.id]) ?? -1,
                "contact_fts": try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact_fts WHERE contact_fts MATCH 'sam'") ?? -1,
            ]
        }
        #expect(leftovers == ["sendIdentity": 0, "contact": 0, "contact_fts": 0])
        #expect(try await f.store.contactSuggestions(matching: "sam").isEmpty)
        // The other account is intact.
        #expect(try await f.store.contactSuggestions(matching: "jordan").map(\.address) == ["jordan@recruit.co"])
        #expect(try await f.store.sendIdentities().map(\.accountID) == [other.id])
    }
}
