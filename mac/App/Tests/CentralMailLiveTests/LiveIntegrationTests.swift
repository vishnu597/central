import CentralAuth
import CentralCore
import CentralMail
import CentralMailLive
import CentralSync
import Foundation
import Testing

/// End to end with no mocks above HTTP: fake Gmail → GmailMailProvider → MailSyncCoordinator
/// → CentralStore → LiveMailboxDataSource, and mailbox actions back through SyncEngine.
@Suite struct LiveIntegrationTests {
    let gmail = FakeGmail()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-live-\(UUID().uuidString)")

    init() {
        let now = Date()
        gmail.add(.init(id: "m1", threadID: "t1", labels: ["INBOX", "UNREAD"], from: "Alice Liddell <alice@example.com>",
                        to: "me@example.com", subject: "Quarterly report", body: "The numbers are attached.",
                        date: now.addingTimeInterval(-60)))
        gmail.add(.init(id: "m2", threadID: "t2", labels: ["INBOX"], from: "Bob <bob@example.com>",
                        to: "me@example.com", subject: "Lunch tomorrow?", body: "Noon at the usual place.",
                        date: now.addingTimeInterval(-3_600)))
        gmail.add(.init(id: "m3", threadID: "t3", labels: ["Label_1"], from: "Shop <orders@shop.example>",
                        to: "me@example.com", subject: "Your receipt", body: "Order 1234 shipped.",
                        date: now.addingTimeInterval(-86_400)))
    }

    private func environment(graceWindow: TimeInterval, embedder: PurchaseEmbedder? = nil) throws -> MailEnvironment {
        var queue = MailboxOperationQueue.Configuration()
        queue.undoGraceWindow = graceWindow
        return try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil), credentials: MemoryCredentials(),
            reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
            gmailBaseURL: gmail.baseURL, queueConfiguration: queue, semanticEmbedder: embedder)
    }

    /// Signs in (with injected tokens) and waits for the first full sync.
    private func connect(_ env: MailEnvironment) async throws -> Account {
        try await env.engine.start(runLoop: false)
        let account = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-1"), tokens: StaticTokens())
        await env.coordinator.waitForIdle(account.id)
        return account
    }

    private func subjects(_ env: MailEnvironment, _ scope: MailboxScope) async -> [String] {
        await env.data.conversations(in: scope).map(\.subject)
    }

    @Test func syncFillsStoreAndDataSourceServesIt() async throws {
        let env = try environment(graceWindow: 0)
        let account = try await connect(env)
        #expect(account.emailAddress == "me@example.com")
        #expect(await env.data.accounts().map(\.id) == [account.id])

        let inbox = await env.data.conversations(in: .unified(.inbox))
        #expect(inbox.map(\.subject) == ["Quarterly report", "Lunch tomorrow?"])
        #expect(inbox.first?.isUnread == true)
        #expect(inbox.first?.sender.email == "alice@example.com")
        #expect(await subjects(env, .unified(.archive)) == ["Your receipt"])
        #expect(await subjects(env, .mailbox(account.id, "Label_1")) == ["Your receipt"])

        let mailboxes = await env.data.mailboxes()
        #expect(mailboxes.contains { $0.role == .inbox && $0.unreadCount == 1 })
        #expect(mailboxes.contains { $0.role == .label && $0.name == "Receipts" })

        // Keyset paging walks the whole list without repeats.
        let first = await env.data.conversations(in: .unified(.inbox), after: nil, limit: 1)
        let second = await env.data.conversations(in: .unified(.inbox), after: first.next, limit: 1)
        #expect(first.items.map(\.subject) == ["Quarterly report"])
        #expect(second.items.map(\.subject) == ["Lunch tomorrow?"])

        let detail = try await env.data.conversation(try #require(inbox.first).id)
        #expect(detail.messages.count == 1)
        #expect(detail.messages.first?.html.contains("numbers are attached") == true)

        let hits = await env.data.search(SearchQuery(tokens: [], text: "receipt"), in: nil)
        #expect(hits.map(\.subject) == ["Your receipt"])
        await env.stop()
    }

    @Test func semanticMatchesAppendBelowKeywordResults() async throws {
        let env = try environment(graceWindow: 0, embedder: PurchaseEmbedder())
        _ = try await connect(env)
        let indexer = try #require(env.indexer)
        await indexer.runUntilIdle()
        let progress = try #require(await indexer.latestProgress)
        #expect(progress.indexed == 3 && progress.total == 3)

        // "purchase" shares no word with "Your receipt / Order 1234 shipped".
        var updates: [[String]] = []
        for await results in env.data.searchUpdates(SearchQuery(tokens: [], text: "purchase"), in: nil) {
            updates.append(results.map(\.subject))
        }
        #expect(updates == [[], ["Your receipt"]])

        // Filters still apply: the receipt isn't in the inbox.
        updates = []
        for await results in env.data.searchUpdates(SearchQuery(tokens: [SearchToken(key: .in, value: "inbox")], text: "purchase"), in: nil) {
            updates.append(results.map(\.subject))
        }
        #expect(updates == [[]])
        await env.stop()
    }

    /// Regression: `start()` used to start the engine before registering providers, so the
    /// launch drain saw no provider, read it as `authenticationRequired`, and suspended the
    /// account's queued work for the whole session.
    @Test func workQueuedBeforeRelaunchIsSentAtLaunch() async throws {
        let credentials = MemoryCredentials()
        await credentials.save(OAuthCredential(accessToken: "t", refreshToken: "r", expiresAt: .distantFuture),
                               accountID: "acct-1")
        let auth = AuthConfiguration(
            google: .google(clientID: "test", redirectURI: URL(string: "com.test:/cb")!, scopes: []), microsoft: nil)
        func make() throws -> MailEnvironment {
            var queue = MailboxOperationQueue.Configuration()
            queue.undoGraceWindow = 0
            return try MailEnvironment(
                directory: directory, auth: auth, credentials: credentials,
                reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
                gmailBaseURL: gmail.baseURL, queueConfiguration: queue)
        }

        let first = try make()
        let account = try await connect(first)
        let key = ConversationKey(account: account.id, conversation: ConversationID("t1"))
        await first.data.enqueue(MailOperation(action: .archive, conversationIDs: [key]))
        await first.stop()  // quit before the queue drained
        #expect(!gmail.mutationPaths.contains { $0.hasSuffix("/threads/t1/modify") })

        let second = try make()
        await second.start()
        #expect(await eventually(timeout: .seconds(5)) { gmail.mutationPaths.contains { $0.hasSuffix("/threads/t1/modify") } })
        #expect(!gmail.labels(ofThread: "t1").contains("INBOX"))
        await second.stop()
    }

    @Test func archiveThenUndoRoundTripsThroughProvider() async throws {
        let env = try environment(graceWindow: 0)
        let account = try await connect(env)
        let key = ConversationKey(account: account.id, conversation: ConversationID("t1"))
        let archive = MailOperation(action: .archive, conversationIDs: [key])

        await env.data.enqueue(archive)
        // Optimistic: the store reflects it before the provider hears about it.
        #expect(await subjects(env, .unified(.inbox)) == ["Lunch tomorrow?"])
        #expect(await subjects(env, .unified(.archive)).contains("Quarterly report"))

        _ = await env.engine.drainNow()
        #expect(gmail.mutationPaths.contains { $0.hasSuffix("/threads/t1/modify") })
        #expect(!gmail.labels(ofThread: "t1").contains("INBOX"))

        // A fresh incremental sync agrees with the local state.
        await env.coordinator.syncNow(account.id)
        await env.coordinator.waitForIdle(account.id)
        #expect(await subjects(env, .unified(.inbox)) == ["Lunch tomorrow?"])

        #expect(await env.data.undo(archive.id))
        #expect(await subjects(env, .unified(.inbox)) == ["Quarterly report", "Lunch tomorrow?"])
        _ = await env.engine.drainNow()
        #expect(gmail.labels(ofThread: "t1").contains("INBOX"))
        await env.stop()
    }

    @Test func undoInsideGraceWindowNeverReachesProvider() async throws {
        let env = try environment(graceWindow: 600)
        let account = try await connect(env)
        let key = ConversationKey(account: account.id, conversation: ConversationID("t2"))
        let trash = MailOperation(action: .trash, conversationIDs: [key])

        await env.data.enqueue(trash)
        #expect(await subjects(env, .unified(.trash)) == ["Lunch tomorrow?"])
        #expect(await env.data.undo(trash.id))
        _ = await env.engine.drainNow()
        #expect(gmail.mutationPaths.isEmpty)
        #expect(await subjects(env, .unified(.inbox)) == ["Quarterly report", "Lunch tomorrow?"])
        #expect(await subjects(env, .unified(.trash)).isEmpty)
        await env.stop()
    }
}

