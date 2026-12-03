import Foundation
import Synchronization
import Testing
@testable import CentralGmail

// MARK: - Scripted IMAP server

/// One scripted connection: client lines go to the server's `respond`, replies are queued
/// for `receive()`, and the test can push unsolicited lines (EXISTS during IDLE).
actor ScriptedTransport: IMAPTransport {
    private let server: FakeIMAPServer
    private var chunks: [Data] = []
    private var waiter: CheckedContinuation<Data, any Error>?
    private(set) var closed = false
    private(set) var sent: [String] = []

    init(server: FakeIMAPServer) { self.server = server }

    func open() async throws {
        if let failure = server.openFailure() { throw failure }
        deliver("* OK Gimap ready for requests")
    }

    func send(_ data: Data) async throws {
        guard !closed else { throw IMAPError.connectionClosed }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\r\n") { text.removeLast() } // "\r\n" is one Character
        for line in text.components(separatedBy: "\r\n") {
            sent.append(line)
            for reply in server.respond(to: line) { deliver(reply) }
        }
    }

    func receive() async throws -> Data {
        if !chunks.isEmpty { return chunks.removeFirst() }
        if closed { throw IMAPError.connectionClosed }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = $0 }
        } onCancel: {
            Task { await self.close() }
        }
    }

    func close() {
        closed = true
        waiter?.resume(throwing: IMAPError.connectionClosed)
        waiter = nil
    }

    func push(_ line: String) { deliver(line) }

    private func deliver(_ line: String) {
        guard !closed else { return }
        let data = Data((line + "\r\n").utf8)
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            chunks.append(data)
        }
    }
}

/// Gmail-like IMAP behavior shared by every connection a test opens.
final class FakeIMAPServer: Sendable {
    struct State {
        var validTokens: Set<String> = ["good"]
        var supportsIdle = true
        var ignoreDone = false
        var failOpens = 0
        var pendingAuthTag: String?
        var idleTag: String?
        var idleCommands = 0
        var authAttempts = 0
        var connections: [ScriptedTransport] = []
    }
    let state = Mutex(State())

    func transport() -> any IMAPTransport {
        let transport = ScriptedTransport(server: self)
        state.withLock { $0.connections.append(transport) }
        return transport
    }

    var latest: ScriptedTransport? { state.withLock { $0.connections.last } }
    var connectionCount: Int { state.withLock { $0.connections.count } }
    var idleCommands: Int { state.withLock { $0.idleCommands } }
    var authAttempts: Int { state.withLock { $0.authAttempts } }

    func openFailure() -> IMAPError? {
        state.withLock { state in
            guard state.failOpens > 0 else { return nil }
            state.failOpens -= 1
            return .connectionFailed("unreachable")
        }
    }

    func respond(to line: String) -> [String] {
        state.withLock { state in
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            if line.isEmpty, let tag = state.pendingAuthTag {
                state.pendingAuthTag = nil
                return ["\(tag) NO [AUTHENTICATIONFAILED] Invalid credentials (Failure)"]
            }
            if line == "DONE" {
                guard let tag = state.idleTag, !state.ignoreDone else { return [] }
                state.idleTag = nil
                return ["\(tag) OK IDLE terminated (Success)"]
            }
            guard parts.count >= 2 else { return [] }
            let tag = parts[0]
            switch parts[1] {
            case "AUTHENTICATE":
                state.authAttempts += 1
                let decoded = String(decoding: Data(base64Encoded: parts[3]) ?? Data(), as: UTF8.self)
                let token = decoded.components(separatedBy: "auth=Bearer ").last?.components(separatedBy: "\u{01}").first ?? ""
                if decoded.hasPrefix("user=me@example.com\u{01}"), state.validTokens.contains(token) {
                    return ["* CAPABILITY IMAP4rev1 IDLE", "\(tag) OK me@example.com authenticated (Success)"]
                }
                state.pendingAuthTag = tag
                let json = #"{"status":"400","schemes":"Bearer","scope":"https://mail.google.com/"}"#
                return ["+ " + Data(json.utf8).base64EncodedString()]
            case "SELECT":
                return ["* FLAGS (\\Answered \\Flagged \\Seen)", "* 3 EXISTS", "* 0 RECENT",
                        "* OK [UIDNEXT 42] Predicted next UID.", "\(tag) OK [READ-WRITE] INBOX selected. (Success)"]
            case "IDLE":
                state.idleCommands += 1
                guard state.supportsIdle else { return ["\(tag) BAD Unknown command"] }
                state.idleTag = tag
                return ["+ idling"]
            default:
                return ["\(tag) BAD Unknown command"]
            }
        }
    }
}

actor IdleTokens: AccessTokenProvider {
    var current: String
    var refreshed: String
    private(set) var refreshes = 0
    init(current: String = "good", refreshed: String = "good") { self.current = current; self.refreshed = refreshed }
    func accessToken(for accountID: AccountID) -> String { current }
    func refreshAccessToken(for accountID: AccountID, rejectedToken: String) -> String {
        refreshes += 1
        current = refreshed
        return refreshed
    }
}

final class IdleRecorder<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    func append(_ value: Value) { values.withLock { $0.append(value) } }
    var all: [Value] { values.withLock { $0 } }
    var count: Int { all.count }
}

/// Polls `condition` until it holds or `timeout` passes.
func eventually(timeout: Duration = .seconds(3), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private let fast = GmailIdleWatcher.Configuration(
    renewInterval: .seconds(60), debounce: .milliseconds(30), doneTimeout: .milliseconds(200),
    backoff: IdleBackoff(base: .milliseconds(10), maximum: .milliseconds(40), jitter: 0))

private func watcher(_ server: FakeIMAPServer, tokens: IdleTokens = IdleTokens(),
                     configuration: GmailIdleWatcher.Configuration = fast,
                     changes: IdleRecorder<Void>, states: IdleRecorder<GmailIdleWatcher.State>) -> GmailIdleWatcher {
    GmailIdleWatcher(accountID: "acct", emailAddress: "me@example.com", tokens: tokens, configuration: configuration,
                     transport: { server.transport() }, random: { 0.5 },
                     onChange: { changes.append(()) }, onStateChange: { states.append($0) })
}

// MARK: - Parser

@Suite struct IMAPResponseTests {
    @Test func parsesUntaggedMailboxChanges() {
        #expect(IMAPResponse.parse("* 12 EXISTS") == .untagged(.exists(12)))
        #expect(IMAPResponse.parse("* 3 EXPUNGE") == .untagged(.expunge(3)))
        #expect(IMAPResponse.parse("* 0 RECENT") == .untagged(.recent(0)))
        #expect(IMAPResponse.parse("* 7 FETCH (FLAGS (\\Seen) UID 99)") == .untagged(.fetch(7)))
        #expect(IMAPResponse.parse("* 7 fetch (FLAGS ())") == .untagged(.fetch(7)))
        #expect(IMAPResponse.Untagged.exists(1).isMailboxChange)
        #expect(IMAPResponse.Untagged.fetch(1).isMailboxChange)
        #expect(!IMAPResponse.Untagged.condition("OK", text: "Still here").isMailboxChange)
    }

    @Test func parsesStatusContinuationAndTaggedLines() {
        #expect(IMAPResponse.parse("* OK Gimap ready for requests from 1.2.3.4") == .untagged(.condition("OK", text: "Gimap ready for requests from 1.2.3.4")))
        #expect(IMAPResponse.parse("* BYE System error") == .untagged(.bye("System error")))
        #expect(IMAPResponse.parse("* OK") == .untagged(.condition("OK", text: "")))
        #expect(IMAPResponse.parse("* FLAGS (\\Seen)") == .untagged(.other("FLAGS (\\Seen)")))
        #expect(IMAPResponse.parse("+ idling") == .continuation("idling"))
        #expect(IMAPResponse.parse("+") == .continuation(""))
        #expect(IMAPResponse.parse("C4 OK IDLE terminated (Success)") == .tagged(tag: "C4", status: .ok, text: "IDLE terminated (Success)"))
        #expect(IMAPResponse.parse("C1 no [AUTHENTICATIONFAILED] Invalid") == .tagged(tag: "C1", status: .no, text: "[AUTHENTICATIONFAILED] Invalid"))
        #expect(IMAPResponse.parse("C2 BAD") == .tagged(tag: "C2", status: .bad, text: ""))
        #expect(IMAPResponse.parse("C2 WAT x") == .tagged(tag: "C2", status: nil, text: "x"))
    }

    @Test func decodesXOAuth2ChallengeAndBuildsInitialResponse() throws {
        let json = #"{"status":"400","schemes":"Bearer","scope":"https://mail.google.com/"}"#
        let failure = try #require(XOAuth2Failure.decode(challenge: Data(json.utf8).base64EncodedString()))
        #expect(failure == XOAuth2Failure(status: "400", schemes: "Bearer", scope: "https://mail.google.com/"))
        #expect(XOAuth2Failure.decode(challenge: "not base64!") == nil)
        let initial = XOAuth2.initialResponse(email: "me@example.com", accessToken: "tok")
        #expect(String(decoding: try #require(Data(base64Encoded: initial)), as: UTF8.self)
                == "user=me@example.com\u{01}auth=Bearer tok\u{01}\u{01}")
    }
}

extension IMAPResponse { typealias Untagged = IMAPUntagged }

// MARK: - Backoff

@Test func backoffGrowsExponentiallyCapsAndJitters() {
    let backoff = IdleBackoff(base: .seconds(2), maximum: .seconds(120), jitter: 0.5)
    #expect(backoff.delay(attempt: 0, random: 0) == .seconds(2))
    #expect(backoff.delay(attempt: 1, random: 0) == .seconds(4))
    #expect(backoff.delay(attempt: 3, random: 0) == .seconds(16))
    #expect(backoff.delay(attempt: 10, random: 0) == .seconds(120))
    #expect(backoff.delay(attempt: 500, random: 0) == .seconds(120))
    #expect(backoff.delay(attempt: 2, random: 1) == .seconds(4))   // 8 s × (1 − 0.5)
    #expect(backoff.delay(attempt: 10, random: 0.5) == .seconds(90))
    for attempt in 0..<12 {
        let ceiling = min(Duration.seconds(2) * Int(pow(2, Double(attempt))), .seconds(120))
        let value = backoff.delay(attempt: attempt, random: Double.random(in: 0..<1))
        #expect(value <= ceiling && value >= ceiling / 2)
    }
    #expect(IdleBackoff(jitter: 7).jitter == 1)
}

// MARK: - Session

@Suite struct IMAPIdleSessionTests {
    @Test func signsInSelectsAndReportsChangesDuringIdleThenRenews() async throws {
        let server = FakeIMAPServer()
        let session = IMAPIdleSession(transport: server.transport())
        try await session.connect()
        try await session.authenticate(email: "me@example.com", accessToken: "good")
        try await session.selectInbox()
        let changes = IdleRecorder<IMAPUntagged>()
        let idle = Task {
            try await session.idle(renewAfter: .milliseconds(150), doneTimeout: .seconds(2)) { changes.append($0) }
        }
        #expect(await eventually { server.idleCommands == 1 })
        let transport = try #require(server.latest)
        await transport.push("* 4 EXISTS")
        await transport.push("* 1 RECENT")
        await transport.push("* OK Still here")
        await transport.push("* 2 EXPUNGE")
        #expect(try await idle.value == .renewed)
        #expect(changes.all == [.exists(4), .recent(1), .expunge(2)])
        #expect(await transport.sent.suffix(2) == ["C3 IDLE", "DONE"])
    }

    @Test func refusedXOAuth2AnswersChallengeAndSurfacesGmailError() async throws {
        let server = FakeIMAPServer()
        let session = IMAPIdleSession(transport: server.transport())
        try await session.connect()
        await #expect(throws: IMAPError.authenticationFailed(XOAuth2Failure(status: "400", schemes: "Bearer", scope: "https://mail.google.com/"))) {
            try await session.authenticate(email: "me@example.com", accessToken: "stale")
        }
        // The empty line answering the "+ <challenge>" was sent before the tagged NO.
        #expect(await server.latest?.sent.last == "")
    }

    @Test func idleRefusedByServerIsUnsupported() async throws {
        let server = FakeIMAPServer()
        server.state.withLock { $0.supportsIdle = false }
        let session = IMAPIdleSession(transport: server.transport())
        try await session.connect()
        #expect(try await session.idle(renewAfter: .seconds(5), doneTimeout: .seconds(1)) { _ in } == .unsupported)
    }

    @Test func unansweredDoneMeansDeadConnection() async throws {
        let server = FakeIMAPServer()
        server.state.withLock { $0.ignoreDone = true }
        let session = IMAPIdleSession(transport: server.transport())
        try await session.connect()
        await #expect(throws: IMAPError.timedOut) {
            try await session.idle(renewAfter: .milliseconds(20), doneTimeout: .milliseconds(50)) { _ in }
        }
    }

    @Test func badGreetingAndByeAreErrors() async throws {
        let server = FakeIMAPServer()
        let session = IMAPIdleSession(transport: server.transport())
        try await session.connect()
        let idle = Task { try await session.idle(renewAfter: .seconds(5), doneTimeout: .seconds(1)) { _ in } }
        #expect(await eventually { server.idleCommands == 1 })
        await server.latest?.push("* BYE Session expired")
        await #expect(throws: IMAPError.connectionClosed) { try await idle.value }
    }
}

// MARK: - Watcher

@Suite struct GmailIdleWatcherTests {
    @Test func watchesInboxAndDebouncesBurstsIntoOneHint() async throws {
        let server = FakeIMAPServer()
        let changes = IdleRecorder<Void>(), states = IdleRecorder<GmailIdleWatcher.State>()
        let watcher = watcher(server, changes: changes, states: states)
        await watcher.start()
        #expect(await eventually { await watcher.state == .watching && server.idleCommands == 1 })
        // Connecting fires one catch-up hint.
        #expect(await eventually { changes.count == 1 })
        let transport = try #require(server.latest)
        await transport.push("* 4 EXISTS")
        await transport.push("* 4 FETCH (FLAGS ())")
        await transport.push("* 1 RECENT")
        #expect(await eventually { changes.count == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(changes.count == 2)
        await transport.push("* 2 EXPUNGE")
        #expect(await eventually { changes.count == 3 })
        await watcher.stop()
        #expect(await watcher.state == .stopped)
        #expect(states.all.prefix(2) == [.connecting, .watching])
        #expect(await transport.closed)
    }

    @Test func reissuesIdleOnTheRenewInterval() async throws {
        let server = FakeIMAPServer()
        var configuration = fast
        configuration.renewInterval = .milliseconds(40)
        let watcher = watcher(server, configuration: configuration, changes: IdleRecorder(), states: IdleRecorder())
        await watcher.start()
        #expect(await eventually { server.idleCommands >= 3 })
        #expect(server.connectionCount == 1)
        #expect(await watcher.state == .watching)
        await watcher.stop()
    }

    @Test func staleTokenIsRefreshedOnceThenWatches() async throws {
        let server = FakeIMAPServer()
        let tokens = IdleTokens(current: "stale", refreshed: "good")
        let watcher = watcher(server, tokens: tokens, changes: IdleRecorder(), states: IdleRecorder())
        await watcher.start()
        #expect(await eventually { await watcher.state == .watching })
        #expect(await tokens.refreshes == 1)
        #expect(server.authAttempts == 2)
        await watcher.stop()
    }

    @Test func refusedGrantFallsBackToPollingWithoutRetrying() async throws {
        // A token without https://mail.google.com/ is refused even after refresh.
        let server = FakeIMAPServer()
        server.state.withLock { $0.validTokens = [] }
        let tokens = IdleTokens(current: "modify-only", refreshed: "still-modify-only")
        let changes = IdleRecorder<Void>(), states = IdleRecorder<GmailIdleWatcher.State>()
        let watcher = watcher(server, tokens: tokens, changes: changes, states: states)
        await watcher.start()
        #expect(await eventually { await watcher.state == .unavailable(.authenticationFailed) })
        await watcher.reconnectNow() // network changes don't retry a refused grant
        try await Task.sleep(for: .milliseconds(80))
        #expect(server.connectionCount == 1)
        #expect(server.authAttempts == 2)
        #expect(await tokens.refreshes == 1)
        #expect(changes.count == 0)
        #expect(await server.latest?.closed == true)
        // Re-authentication restarts it explicitly.
        server.state.withLock { $0.validTokens = ["still-modify-only"] }
        await watcher.start()
        #expect(await eventually { await watcher.state == .watching })
        await watcher.stop()
    }

    @Test func unsupportedIdleStopsWatching() async throws {
        let server = FakeIMAPServer()
        server.state.withLock { $0.supportsIdle = false }
        let watcher = watcher(server, changes: IdleRecorder(), states: IdleRecorder())
        await watcher.start()
        #expect(await eventually { await watcher.state == .unavailable(.idleUnsupported) })
        #expect(server.connectionCount == 1)
    }

    @Test func droppedConnectionReconnectsWithBackoffAndCatchesUp() async throws {
        let server = FakeIMAPServer()
        server.state.withLock { $0.failOpens = 2 }
        let changes = IdleRecorder<Void>(), states = IdleRecorder<GmailIdleWatcher.State>()
        let watcher = watcher(server, changes: changes, states: states)
        await watcher.start()
        #expect(await eventually { await watcher.state == .watching })
        #expect(server.connectionCount == 3)
        // Attempts 0 and 1 (jitter is off in `fast`): 10 ms, then 20 ms.
        let waits = states.all.compactMap { state -> Duration? in if case .waiting(let d) = state { return d }; return nil }
        #expect(waits == [.milliseconds(10), .milliseconds(20)])
        #expect(await eventually { changes.count == 1 })

        // Server drops the connection: reconnect (backoff reset after the good session) and catch up.
        await server.latest?.close()
        #expect(await eventually { server.connectionCount == 4 })
        #expect(await eventually { await watcher.state == .watching })
        #expect(await eventually { changes.count == 2 })
        await watcher.stop()
    }

    @Test func reconnectNowReplacesTheConnectionImmediately() async throws {
        let server = FakeIMAPServer()
        var configuration = fast
        configuration.backoff = IdleBackoff(base: .seconds(60), maximum: .seconds(60), jitter: 0)
        let watcher = watcher(server, configuration: configuration, changes: IdleRecorder(), states: IdleRecorder())
        await watcher.start()
        #expect(await eventually { await watcher.state == .watching })
        let first = try #require(server.latest)
        await watcher.reconnectNow()
        #expect(await eventually { server.connectionCount == 2 })
        #expect(await eventually { await watcher.state == .watching })
        #expect(await first.closed)
        // A drop now would wait 60 s; reconnectNow skips that wait.
        await server.latest?.close()
        #expect(await eventually {
            if case .waiting = await watcher.state { return true }
            return false
        })
        await watcher.reconnectNow()
        #expect(await eventually { server.connectionCount == 3 })
        #expect(await eventually { await watcher.state == .watching })
        await watcher.stop()
    }
}
