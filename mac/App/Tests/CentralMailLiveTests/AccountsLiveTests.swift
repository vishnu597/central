import CentralAuth
import CentralCore
import CentralMail
import CentralMailLive
import CentralStore
import CentralSync
import Foundation
import Testing

/// Accounts end to end: removal wipes one account and nothing else, unified vs per-account
/// lists, reconnect after revoked credentials, send-as aliases and signatures, contacts.
@Suite struct AccountsLiveTests {
    let gmail = FakeGmail()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-accounts-\(UUID().uuidString)")
    let credentials = MemoryCredentials()

    init() {
        let now = Date()
        gmail.add(.init(id: "m1", threadID: "t1", labels: ["INBOX", "UNREAD"], from: "Alice Liddell <alice@example.com>",
                        to: "me@example.com", subject: "Quarterly report", body: "The numbers are attached.",
                        date: now.addingTimeInterval(-60)))
        gmail.add(.init(id: "m2", threadID: "t2", labels: ["INBOX"], from: "Bob <bob@example.com>",
                        to: "team@example.com", subject: "Lunch tomorrow?", body: "Noon at the usual place.",
                        date: now.addingTimeInterval(-3_600)))
    }

    private func environment(grace: TimeInterval = 600) throws -> MailEnvironment {
        var queue = MailboxOperationQueue.Configuration()
        queue.undoGraceWindow = grace
        return try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil), credentials: credentials,
            reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
            gmailBaseURL: gmail.baseURL, queueConfiguration: queue)
    }

    private func credential(_ token: String) -> OAuthCredential {
        OAuthCredential(accessToken: token, refreshToken: "refresh-\(token)", expiresAt: Date().addingTimeInterval(3_600), scopes: [])
    }

    /// A signed-in Gmail account (fake server) and a second, Outlook-shaped account whose mail
    /// is written straight to the store.
    private func twoAccounts(_ env: MailEnvironment) async throws -> (gmail: Account, outlook: Account) {
        try await env.engine.start(runLoop: false)
        await credentials.save(credential("g"), accountID: "acct-gmail")
        let gmailAccount = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-gmail"), tokens: StaticTokens())
        await env.coordinator.waitForIdle(gmailAccount.id)

        let outlook = try await env.store.addAccount(Account(id: "acct-outlook", provider: .outlook, emailAddress: "me@work.example",
                                                             displayName: "Work", sortOrder: 1))
        await credentials.save(credential("o"), accountID: "acct-outlook")
        try await env.store.upsertFolders([
            RemoteFolder(providerId: "inbox-id", name: "Inbox", kind: .folder, role: .inbox, isSystem: true),
        ], accountID: outlook.id)
        try await env.store.upsertMessages([
            RemoteMessage(providerMessageId: "o1", providerThreadId: "c1", from: EmailAddress(name: "Carol", address: "carol@work.example"),
                          to: [EmailAddress(address: "me@work.example")], subject: "Budget review", snippet: "Numbers for Q3",
                          bodyText: "Numbers for Q3", internalDate: Date().addingTimeInterval(-120), isRead: false,
                          folderProviderIds: ["inbox-id"]),
        ], accountID: outlook.id)
        return (gmailAccount, outlook)
    }

    // MARK: Unified & per-account

    @Test func unifiedInboxMergesAccountsAndPerAccountScopesFilter() async throws {
        let env = try environment()
        let (g, o) = try await twoAccounts(env)

        let unified = await env.data.conversations(in: .unified(.inbox))
        #expect(unified.map(\.subject) == ["Quarterly report", "Budget review", "Lunch tomorrow?"])
        #expect(Set(unified.map(\.accountID)) == [g.id, o.id])

        #expect(await env.data.conversations(in: .mailbox(g.id, "INBOX")).map(\.subject) == ["Quarterly report", "Lunch tomorrow?"])
        #expect(await env.data.conversations(in: .mailbox(o.id, "inbox-id")).map(\.subject) == ["Budget review"])
        // A mailbox id from another account resolves to nothing rather than leaking rows.
        #expect(await env.data.conversations(in: .mailbox(o.id, "INBOX")).isEmpty)

        let mailboxes = await env.data.mailboxes()
        #expect(mailboxes.filter { $0.role == .inbox }.map(\.accountID).sorted { $0.rawValue < $1.rawValue } == [g.id, o.id])
        #expect(mailboxes.first { $0.accountID == o.id && $0.role == .inbox }?.unreadCount == 1)

        // Search is global from unified scopes and restricted inside an account's mailbox.
        let query = SearchQuery(tokens: [], text: "numbers")
        #expect(Set(await env.data.search(query, in: nil).map(\.accountID)) == [g.id, o.id])
        #expect(await env.data.search(query, in: .mailbox(o.id, "inbox-id")).map(\.accountID) == [o.id])
        await env.stop()
    }

    // MARK: Removal

    @Test func removingAnAccountLeavesNothingBehindAndKeepsTheOther() async throws {
        let env = try environment()
        let (g, o) = try await twoAccounts(env)

        // Local state worth deleting: a cached attachment, a cached body, a queued change, an outbox draft with a staged file.
        let rowID = try #require(try await env.store.conversation(key: ConversationKey(account: g.id, conversation: "t1"))?.id)
        let messageID = try #require(try await env.store.messages(conversationID: rowID).first?.id)
        try await env.store.upsertMessages([
            RemoteMessage(providerMessageId: "m1", providerThreadId: "t1", from: EmailAddress(address: "alice@example.com"),
                          subject: "Quarterly report", internalDate: Date().addingTimeInterval(-60), folderProviderIds: ["INBOX"],
                          attachments: [RemoteAttachment(providerAttachmentId: "att", filename: "q.xlsx")]),
        ], accountID: g.id)
        let attachment = try #require(try await env.store.attachments(messageID: messageID).first?.id)
        let cached = try await env.store.storeAttachmentContent(Data([1, 2, 3]), id: attachment)
        await env.data.enqueue(MailOperation(action: .archive, conversationIDs: [ConversationKey(account: g.id, conversation: "t2")]))
        let file = directory.appendingPathComponent("note.txt")
        try Data("hi".utf8).write(to: file)
        _ = try await env.data.saveDraft(ComposeDraft(mode: .new, fromAccountID: g.id, to: ["x@example.com"], subject: "Draft",
                                                      attachments: [ComposeAttachment(filename: "note.txt", byteCount: 2, fileURL: file)]))
        let staged = try #require(await env.engine.outbox.allMessages().first?.attachments.first?.fileURL)
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(await env.engine.queue.allOperations().count == 1)

        try await env.removeAccount(g.id)

        // Store rows, FTS rows and sync cursors.
        let counts = try await env.store.localRowCounts(accountID: g.id)
        #expect(counts.count == CentralStore.accountScopedTables.count + 3)
        for (table, count) in counts { #expect(count == 0, "\(table) still has \(count) rows") }
        #expect(try await env.store.localRowCounts(accountID: o.id)["message"] == 1)
        #expect(try await env.store.searchConversations("quarterly").isEmpty)
        #expect(try await env.store.syncCursors(accountID: g.id).isEmpty)
        // Files: attachment cache, account directory, staged outbox attachments.
        #expect(!FileManager.default.fileExists(atPath: cached.path))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        // Queue, outbox and credentials.
        #expect(await env.engine.queue.allOperations().isEmpty)
        #expect(await env.engine.outbox.allMessages().isEmpty)
        let reopened = try SQLiteOperationPersistence(url: directory.appendingPathComponent("sync.sqlite"))
        #expect(try reopened.loadOperations().isEmpty && reopened.loadOutgoingMessages().isEmpty)
        #expect(await credentials.load(accountID: g.id.rawValue) == nil)
        #expect(await env.router.provider(for: g.id) == nil)

        // The other account is untouched.
        #expect(await env.data.accounts().map(\.id) == [o.id])
        #expect(await env.data.conversations(in: .unified(.inbox)).map(\.subject) == ["Budget review"])
        #expect(try await env.store.searchConversations("budget").map(\.conversation.accountId) == [o.id])
        #expect(await credentials.load(accountID: o.id.rawValue) != nil)
        #expect(await env.data.contactSuggestions("carol", limit: 5).map(\.email) == ["carol@work.example"])
        #expect(await env.data.contactSuggestions("alice", limit: 5).isEmpty)
        await env.stop()
    }

    // MARK: Reconnect

    @Test func revokedCredentialsAreFlaggedAndReconnectResumesSync() async throws {
        let env = try environment(grace: 0)
        let (g, _) = try await twoAccounts(env)
        let incoming = env.coordinator.updates.stream()

        gmail.setRejectsTokens(true)
        await env.coordinator.syncNow(g.id)
        await env.coordinator.waitForIdle(g.id)
        #expect(await env.coordinator.needsReauthentication == [g.id])
        var sawAuth = false
        for await event in incoming { if case .authenticationRequired(g.id) = event { sawAuth = true; break } }
        #expect(sawAuth)
        // Polling and recovery leave it alone instead of failing every minute.
        await env.coordinator.syncAll()
        await env.coordinator.waitForIdle(g.id)
        // A change made while signed out waits in the queue.
        await env.data.enqueue(MailOperation(action: .archive, conversationIDs: [ConversationKey(account: g.id, conversation: "t1")]))
        _ = await env.engine.drainNow()
        #expect(gmail.mutationPaths.isEmpty)
        #expect(await env.engine.queue.allOperations().count == 1)

        // The user signs in again; the fresh credential lands under a temporary id and is re-keyed.
        gmail.setRejectsTokens(false)
        await credentials.save(credential("fresh"), accountID: "temporary")
        let account = try await env.reconnectAccount(g.id, signedInAs: "temporary", tokens: StaticTokens())
        #expect(account.id == g.id)
        await env.coordinator.waitForIdle(g.id)
        #expect(await env.coordinator.needsReauthentication.isEmpty)
        #expect(await credentials.load(accountID: g.id.rawValue)?.accessToken == "fresh")
        #expect(await credentials.load(accountID: "temporary") == nil)
        // …and goes out once the account is reconnected.
        _ = await env.engine.drainNow()
        #expect(gmail.mutationPaths.contains { $0.hasSuffix("/threads/t1/modify") })
        #expect(await env.data.accounts().count == 2)
        await env.stop()
    }

    @Test func reconnectingAsSomeoneElseChangesNothing() async throws {
        let env = try environment()
        let (g, _) = try await twoAccounts(env)
        gmail.setEmail("intruder@example.com")
        await credentials.save(credential("other"), accountID: "temporary")
        await #expect(throws: MailEnvironmentError.differentAccount(expected: "me@example.com", signedIn: "intruder@example.com")) {
            _ = try await env.reconnectAccount(g.id, signedInAs: "temporary", tokens: StaticTokens())
        }
        #expect(await credentials.load(accountID: "temporary") == nil)
        #expect(await credentials.load(accountID: g.id.rawValue)?.accessToken == "g")
        #expect(await env.data.accounts().count == 2)
        await env.stop()
    }

    // MARK: Send-as & signatures

    @Test func sendAsAliasesAreStoredAndUsedAsFrom() async throws {
        gmail.setSendAs([["sendAsEmail": "team@example.com", "displayName": "The Team", "verificationStatus": "accepted",
                          "isDefault": true, "signature": "<div>— The Team</div>"]])
        let env = try environment(grace: 0)
        let (g, o) = try await twoAccounts(env)

        let identities = await env.data.sendIdentities()
        #expect(identities.filter { $0.accountID == g.id }.map(\.address) == ["me@example.com", "team@example.com"])
        let team = try #require(identities.first { $0.address == "team@example.com" })
        #expect(team.isDefault && team.signature == "— The Team")
        // Outlook (no aliases fetched): its primary address.
        #expect(identities.filter { $0.accountID == o.id }.map(\.address) == ["me@work.example"])
        // Mail to the alias counts as mine, so it's not suggested back as a contact… but its senders are.
        #expect(try await env.store.account(id: g.id)?.aliases == ["team@example.com"])

        await env.data.setSignature("Cheers,\nTeam", account: g.id, address: "team@example.com")
        #expect(await env.data.sendIdentities().first { $0.address == "team@example.com" }?.signature == "Cheers,\nTeam")

        // Sending with the alias puts it in From.
        let draft = ComposeDraft(mode: .new, fromAccountID: g.id, to: ["bob@example.com"], cc: [], subject: "From the team",
                                 body: "Hi\n\n-- \nCheers,\nTeam", fromAddress: "team@example.com", bcc: ["boss@example.com"])
        await env.data.send(draft)
        _ = await env.engine.drainNow()
        let raw = try #require(gmail.sent.last)
        let encodedName = "=?UTF-8?B?" + Data("The Team".utf8).base64EncodedString() + "?="
        #expect(raw.contains("From: \(encodedName) <team@example.com>"))
        #expect(raw.contains("Bcc: boss@example.com"))

        // An address that isn't one of the account's aliases is refused, not sent.
        let spoof = ComposeDraft(mode: .new, fromAccountID: g.id, to: ["bob@example.com"], subject: "x", fromAddress: "ceo@example.com")
        await #expect(throws: MailDataError.self) { _ = try await env.data.saveDraft(spoof) }
        await env.stop()
    }

    @Test func contactSuggestionsComeFromSyncedMail() async throws {
        let env = try environment()
        _ = try await twoAccounts(env)
        #expect(await env.data.contactSuggestions("ali", limit: 5) == [Person(name: "Alice Liddell", email: "alice@example.com")])
        let all = await env.data.contactSuggestions("example", limit: 10).map(\.email)
        // Correspondents, plus the user's own addresses (self-send is legitimate).
        #expect(Set(["alice@example.com", "bob@example.com", "carol@work.example", "me@work.example"]).isSubset(of: Set(all)))
        #expect(all.allSatisfy { $0.hasSuffix("example.com") || $0.hasSuffix("work.example") })
        await env.stop()
    }
}
