import CentralAuth
import CentralCore
import CentralGmail
import CentralMail
import CentralMailLive
import CentralStore
import CentralSync
import Foundation
import Synchronization
import Testing

// MARK: - PollingPolicy

@Suite struct PollingPolicyTests {
    let policy = PollingPolicy()
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func defaultsAndClamping() {
        #expect(policy.activeInterval == 20)
        #expect(policy.inactiveInterval == 180)
        #expect(policy.pushSafetyNet == 120)
        #expect(PollingPolicy(activeInterval: 5).activeInterval == 15)
        #expect(PollingPolicy(activeInterval: 90).activeInterval == 30)
        #expect(PollingPolicy(inactiveInterval: 10).inactiveInterval == 120)
        #expect(PollingPolicy(inactiveInterval: 3_600).inactiveInterval == 300)
        #expect(PollingPolicy(pushSafetyNet: 1).pushSafetyNet == 20)
        #expect(policy.tick == .seconds(5))
        #expect(PollingPolicy(activeInterval: 15).tick == .seconds(3.75))
    }

    @Test func intervalDependsOnActivityAndPush() {
        #expect(policy.interval(appActive: true, pushConnected: false) == 20)
        #expect(policy.interval(appActive: true, pushConnected: true) == 120)
        #expect(policy.interval(appActive: false, pushConnected: false) == 180)
        #expect(policy.interval(appActive: false, pushConnected: true) == 180)
    }

    @Test func dueTimesRespectLastSyncAndRetryAfter() {
        #expect(policy.isDue(now: t0, lastSync: nil, appActive: true, pushConnected: false))
        #expect(!policy.isDue(now: t0.addingTimeInterval(19), lastSync: t0, appActive: true, pushConnected: false))
        #expect(policy.isDue(now: t0.addingTimeInterval(20), lastSync: t0, appActive: true, pushConnected: false))
        #expect(!policy.isDue(now: t0.addingTimeInterval(60), lastSync: t0, appActive: true, pushConnected: true))
        #expect(policy.isDue(now: t0.addingTimeInterval(120), lastSync: t0, appActive: true, pushConnected: true))
        #expect(!policy.isDue(now: t0.addingTimeInterval(100), lastSync: t0, appActive: false, pushConnected: false))
        // Retry-After wins over an otherwise-due poll, even for a never-synced account.
        let later = t0.addingTimeInterval(300)
        #expect(policy.nextPoll(lastSync: t0, appActive: true, pushConnected: false, notBefore: later) == later)
        #expect(!policy.isDue(now: t0.addingTimeInterval(30), lastSync: nil, appActive: true, pushConnected: false, notBefore: later))
        #expect(policy.nextPoll(lastSync: t0, appActive: true, pushConnected: false, notBefore: t0) == t0.addingTimeInterval(20))
    }

    @Test func loadsActiveIntervalFromDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "central-policy-\(UUID().uuidString)"))
        #expect(PollingPolicy.load(defaults: defaults) == PollingPolicy())
        defaults.set(25.0, forKey: "CentralPollingInterval")
        #expect(PollingPolicy.load(defaults: defaults).activeInterval == 25)
    }

    @Test func idleIsAttemptedOnlyForGrantsThatMayIncludeIMAP() {
        #expect(GmailPushHints.shouldAttemptIdle(grantedScopes: nil))
        #expect(GmailPushHints.shouldAttemptIdle(grantedScopes: []))
        #expect(GmailPushHints.shouldAttemptIdle(grantedScopes: OAuthConfiguration.defaultGoogleScopes))
        #expect(!GmailPushHints.shouldAttemptIdle(grantedScopes: ["https://www.googleapis.com/auth/gmail.modify"]))
    }
}

// MARK: - Coordinator scheduling

/// Counts sync passes; optionally fails with a Retry-After or blocks until released.
final class CountingProvider: MailProvider, @unchecked Sendable {
    let kind = ProviderKind.gmail
    let accountID: AccountID
    private let state = Mutex<(syncs: Int, failure: MailProviderError?)>((0, nil))
    private let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let blocking: Bool

    init(accountID: AccountID, blocking: Bool = false) { self.accountID = accountID; self.blocking = blocking }

    var syncs: Int { state.withLock { $0.syncs } }
    func fail(with error: MailProviderError?) { state.withLock { $0.failure = error } }
    /// Lets the sync that's currently blocked finish (waits for it to block first).
    func release() async {
        while true {
            let waiting = gate.withLock { continuation -> CheckedContinuation<Void, Never>? in
                defer { continuation = nil }
                return continuation
            }
            if let waiting { waiting.resume(); return }
            await Task.yield()
        }
    }

    func accountProfile() async throws -> ProviderAccountProfile { throw MailProviderError.notFound }
    func folders() async throws -> [RemoteFolder] { [] }
    func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws {
        let failure = state.withLock { state -> MailProviderError? in state.syncs += 1; return state.failure }
        if blocking { await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } } }
        if let failure { throw failure }
    }
    func message(providerMessageID: String) async throws -> RemoteMessage { throw MailProviderError.notFound }
    func apply(_ action: MailboxAction, to conversations: [ConversationID]) async throws {}
    func send(_ request: SendRequest) async throws -> SentMessageReceipt { throw MailProviderError.notFound }
    func findSentMessage(messageIDHeader: String) async throws -> SentMessageReceipt? { nil }
    func attachment(providerMessageID: String, providerAttachmentID: String) async throws -> Data { Data() }
}

final class TestClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

@Suite struct CoordinatorSchedulingTests {
    let clock = TestClock()
    let account = AccountID("acct")

    private func coordinator() async throws -> MailSyncCoordinator {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-sched-\(UUID().uuidString)")
        let store = try CentralStore(directory: directory)
        _ = try await store.addAccount(Account(id: account, provider: .gmail, emailAddress: "me@example.com",
                                               displayName: "", aliases: [], sortOrder: 0))
        let clock = clock
        return MailSyncCoordinator(store: store, queue: nil, policy: PollingPolicy(), now: { clock.now })
    }

    @Test func pollsAdaptivelyForActivityAndPush() async throws {
        let sync = try await coordinator()
        let provider = CountingProvider(accountID: account)
        await sync.register(provider)
        await sync.pollDue() // never synced → due
        await sync.waitForIdle(account)
        #expect(provider.syncs == 1)

        clock.advance(10); await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 1)
        clock.advance(10); await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 2) // 20 s while active

        // IDLE connected: relax to the 2 min safety net.
        await sync.setPushConnected(true, for: account)
        clock.advance(60); await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 2)
        clock.advance(60); await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 3)

        // Backgrounded: 3 min; becoming active syncs immediately.
        await sync.setPushConnected(false, for: account)
        await sync.setAppActive(false)
        clock.advance(100); await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 3)
        await sync.setAppActive(false) // no change, no sync
        await sync.setAppActive(true)
        await sync.waitForIdle(account)
        #expect(provider.syncs == 4)
        await sync.setAppActive(true) // already active
        await sync.waitForIdle(account)
        #expect(provider.syncs == 4)
    }

    @Test func overlappingTriggersCoalesceIntoOneFollowUp() async throws {
        let sync = try await coordinator()
        let provider = CountingProvider(accountID: account, blocking: true)
        await sync.register(provider)
        await sync.pushHint(account)
        while provider.syncs == 0 { await Task.yield() }
        // While running: hints and recovery coalesce; polling skips the busy account.
        for _ in 0..<5 { await sync.pushHint(account) }
        await sync.syncAll()
        clock.advance(600); await sync.pollDue()
        await provider.release()
        await provider.release()
        await sync.waitForIdle(account)
        #expect(provider.syncs == 2)
    }

    @Test func retryAfterHoldsAutomaticSyncsButNotExplicitOnes() async throws {
        let sync = try await coordinator()
        let provider = CountingProvider(accountID: account)
        await sync.register(provider)
        provider.fail(with: .transient("rate limited", retryAfter: 90))
        await sync.syncNow(account)
        await sync.waitForIdle(account)
        #expect(provider.syncs == 1)
        provider.fail(with: nil)

        clock.advance(30)
        await sync.pushHint(account); await sync.syncAll(); await sync.pollDue()
        await sync.waitForIdle(account)
        #expect(provider.syncs == 1)

        clock.advance(61)
        await sync.pollDue(); await sync.waitForIdle(account)
        #expect(provider.syncs == 2)
        #expect(await sync.pollingState(account).notBefore == nil)

        // An explicit sync (sign-in) isn't held by the backoff.
        provider.fail(with: .transient("rate limited", retryAfter: 90))
        await sync.syncNow(account); await sync.waitForIdle(account)
        provider.fail(with: nil)
        await sync.syncNow(account); await sync.waitForIdle(account)
        #expect(provider.syncs == 4)
    }
}

// MARK: - IDLE → sync, end to end

/// A minimal Gmail-like IMAP server for one connection.
actor FakeIMAPConnection: IMAPTransport {
    private var chunks: [Data] = []
    private var waiter: CheckedContinuation<Data, any Error>?
    private var idleTag: String?
    private var closed = false
    private(set) var authenticatedAs: String?

    func open() { deliver("* OK Gimap ready") }

    func send(_ data: Data) {
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n") where !line.isEmpty {
            let parts = line.split(separator: " ").map(String.init)
            if line == "DONE", let tag = idleTag { idleTag = nil; deliver("\(tag) OK IDLE terminated"); continue }
            guard parts.count >= 2 else { continue }
            switch parts[1] {
            case "AUTHENTICATE":
                authenticatedAs = String(decoding: Data(base64Encoded: parts[3]) ?? Data(), as: UTF8.self)
                deliver("\(parts[0]) OK authenticated (Success)")
            case "SELECT": deliver("* 3 EXISTS"); deliver("\(parts[0]) OK [READ-WRITE] INBOX selected.")
            case "IDLE": idleTag = parts[0]; deliver("+ idling")
            default: deliver("\(parts[0]) BAD")
            }
        }
    }

    func receive() async throws -> Data {
        if !chunks.isEmpty { return chunks.removeFirst() }
        if closed { throw IMAPError.connectionClosed }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = $0 }
        } onCancel: { Task { await self.close() } }
    }

    func close() {
        closed = true
        waiter?.resume(throwing: IMAPError.connectionClosed)
        waiter = nil
    }

    var isIdling: Bool { idleTag != nil }

    func push(_ line: String) { deliver(line) }

    private func deliver(_ line: String) {
        guard !closed else { return }
        let data = Data((line + "\r\n").utf8)
        if let waiter { self.waiter = nil; waiter.resume(returning: data) } else { chunks.append(data) }
    }
}

final class FakeIMAP: Sendable {
    private let connections = Mutex<[FakeIMAPConnection]>([])
    func make() -> any IMAPTransport {
        let connection = FakeIMAPConnection()
        connections.withLock { $0.append(connection) }
        return connection
    }
    var latest: FakeIMAPConnection? { connections.withLock { $0.last } }
    var count: Int { connections.withLock { $0.count } }
}

func eventually(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Suite struct IdleDeliveryTests {
    let gmail = FakeGmail()
    let imap = FakeIMAP()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-idle-\(UUID().uuidString)")

    init() {
        gmail.add(.init(id: "m1", threadID: "t1", labels: ["INBOX"], from: "Alice <alice@example.com>",
                        to: "me@example.com", subject: "Existing", body: "Hi", date: Date().addingTimeInterval(-60)))
    }

    @Test func idleExistsTriggersHistorySyncAndNewMailAppears() async throws {
        let imap = imap
        let env = try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil), credentials: MemoryCredentials(),
            reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
            gmailBaseURL: gmail.baseURL, imapTransport: { imap.make() })
        try await env.engine.start(runLoop: false)
        let account = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-1"), tokens: StaticTokens())
        await env.coordinator.waitForIdle(account.id)
        let push = try #require(env.push)
        #expect(await eventually { await push.state(account.id) == .watching })
        #expect(await eventually { await env.coordinator.pollingState(account.id).pushConnected })
        let connection = try #require(imap.latest)
        #expect(await eventually { await connection.isIdling })
        #expect(await connection.authenticatedAs == "user=me@example.com\u{01}auth=Bearer test-token\u{01}\u{01}")
        // Let the on-connect catch-up hint settle.
        #expect(await eventually { gmail.historyCalls >= 1 })
        try await Task.sleep(for: .milliseconds(600))
        await env.coordinator.waitForIdle(account.id)
        let before = gmail.historyCalls

        let started = ContinuousClock.now
        gmail.add(.init(id: "m2", threadID: "t2", labels: ["INBOX", "UNREAD"], from: "Bob <bob@example.com>",
                        to: "me@example.com", subject: "Fresh off the wire", body: "New!", date: Date()))
        await connection.push("* 4 EXISTS")
        await connection.push("* 4 FETCH (FLAGS ())")
        #expect(await eventually {
            await env.data.conversations(in: .unified(.inbox)).map(\.subject).contains("Fresh off the wire")
        })
        // Well inside the 1–5 s target, with one coalesced sync for the burst.
        #expect(ContinuousClock.now - started < .seconds(3))
        await env.coordinator.waitForIdle(account.id)
        #expect(gmail.historyCalls == before + 1)

        // Removing the account stops its watcher and closes the connection.
        try await env.removeAccount(account.id)
        #expect(await push.state(account.id) == nil)
        #expect(await env.coordinator.pollingState(account.id).pushConnected == false)
        await env.stop()
    }

    @Test func grantWithoutIMAPScopeKeepsPollingWithoutConnecting() async throws {
        let imap = imap
        let credentials = MemoryCredentials()
        let google = OAuthConfiguration.google(clientID: "test.apps.googleusercontent.com",
                                               redirectURI: URL(string: "com.googleusercontent.apps.test:/oauth2redirect")!,
                                               scopes: OAuthConfiguration.defaultGoogleScopes)
        await credentials.save(OAuthCredential(accessToken: "t", refreshToken: "r", expiresAt: .distantFuture,
                                               scopes: ["https://www.googleapis.com/auth/gmail.modify"]), accountID: "acct-1")
        let env = try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: google, microsoft: nil), credentials: credentials,
            reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
            gmailBaseURL: gmail.baseURL, imapTransport: { imap.make() })
        try await env.engine.start(runLoop: false)
        let account = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-1"))
        await env.coordinator.waitForIdle(account.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(imap.count == 0)
        #expect(await env.push?.state(account.id) == nil)
        #expect(await env.coordinator.pollingState(account.id).pushConnected == false)
        await env.stop()
    }
}
