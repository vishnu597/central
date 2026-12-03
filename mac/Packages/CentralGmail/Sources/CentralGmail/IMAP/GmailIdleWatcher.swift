// Adapted from Postline's LiveWatcher (MIT, Copyright (c) 2026 Harshit Maurya).
// See mac/THIRD_PARTY_NOTICES.md. Changes: injectable transport and token provider,
// observable state, jittered exponential backoff, debounced change hints, explicit
// reconnect (network change / wake), and a graceful stop when the account's token can't
// use IMAP (the app keeps polling instead).

import CentralAuth
import Foundation
import os

/// Exponential backoff with jitter for IMAP reconnects. Pure, so it's unit-tested directly.
public struct IdleBackoff: Sendable, Equatable {
    public var base: Duration
    public var maximum: Duration
    /// Fraction of each delay that's randomized (0 = none, 1 = "full jitter").
    public var jitter: Double

    public init(base: Duration = .seconds(2), maximum: Duration = .seconds(120), jitter: Double = 0.5) {
        self.base = base
        self.maximum = maximum
        self.jitter = min(max(jitter, 0), 1)
    }

    /// The delay before reconnect attempt `attempt` (0-based). `random` is in `0..<1`.
    /// The result lies in `[d·(1−jitter), d]` where `d = min(maximum, base·2^attempt)`.
    public func delay(attempt: Int, random: Double) -> Duration {
        let ceiling = maximum / base
        let factor = min(pow(2, Double(min(max(attempt, 0), 30))), ceiling)
        let full = base * factor
        return full * (1 - jitter * min(max(random, 0), 1))
    }
}

/// Keeps one IMAP connection per Gmail account in IDLE on the Inbox, so Gmail tells Central
/// about new mail within a second or two. It never downloads anything over IMAP: each change
/// (`EXISTS`/`EXPUNGE`/`FETCH`) becomes a debounced `onChange` hint, and the app runs its
/// normal Gmail API history sync.
///
/// - Re-issues IDLE every `renewInterval` (default 9 min; Gmail drops idle connections at ~29).
/// - Reconnects with jittered exponential backoff after a drop; `reconnectNow()` skips the wait
///   (call it on network change and wake).
/// - Stops (state `.unavailable`) when the token can't sign in to IMAP even after one refresh,
///   typically because the grant predates the `https://mail.google.com/` scope. Polling covers it.
public actor GmailIdleWatcher {
    public enum State: Sendable, Equatable {
        case stopped
        case connecting
        /// IDLE is active: changes arrive as push hints.
        case watching
        /// Disconnected, retrying after a backoff delay.
        case waiting(retryIn: Duration)
        /// Gave up until `start()` is called again; rely on polling.
        case unavailable(Unavailable)

        public var isWatching: Bool { self == .watching }
    }

    public enum Unavailable: Sendable, Equatable {
        /// XOAUTH2 was refused even with a fresh token (missing scope, IMAP disabled, revoked).
        case authenticationFailed
        /// The server doesn't support IDLE.
        case idleUnsupported
    }

    public struct Configuration: Sendable {
        public var renewInterval: Duration
        public var debounce: Duration
        public var doneTimeout: Duration
        public var backoff: IdleBackoff

        public init(renewInterval: Duration = .seconds(9 * 60), debounce: Duration = .milliseconds(400),
                    doneTimeout: Duration = .seconds(30), backoff: IdleBackoff = IdleBackoff()) {
            self.renewInterval = renewInterval
            self.debounce = debounce
            self.doneTimeout = doneTimeout
            self.backoff = backoff
        }
    }

    public nonisolated let accountID: AccountID
    private let emailAddress: String
    private let tokens: any AccessTokenProvider
    private let configuration: Configuration
    private let makeTransport: @Sendable () -> any IMAPTransport
    private let random: @Sendable () -> Double
    private let onChange: @Sendable () async -> Void
    private let onStateChange: @Sendable (State) async -> Void
    private let log = Logger(subsystem: "studio.central.mac", category: "gmail-idle")

    private var loop: Task<Void, Never>?
    private var pendingChange: Task<Void, Never>?
    private var generation = 0
    public private(set) var state: State = .stopped

    public init(accountID: AccountID, emailAddress: String, tokens: any AccessTokenProvider,
                configuration: Configuration = Configuration(),
                transport: @escaping @Sendable () -> any IMAPTransport = { NetworkIMAPTransport() },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
                onChange: @escaping @Sendable () async -> Void,
                onStateChange: @escaping @Sendable (State) async -> Void = { _ in }) {
        self.accountID = accountID
        self.emailAddress = emailAddress
        self.tokens = tokens
        self.configuration = configuration
        self.makeTransport = transport
        self.random = random
        self.onChange = onChange
        self.onStateChange = onStateChange
    }

    /// Starts (or restarts, e.g. after re-authentication) watching.
    public func start() {
        restart()
    }

    /// Drops the current connection and reconnects immediately, resetting backoff. A watcher
    /// that's stopped or unavailable stays that way (the network can't fix a refused token).
    public func reconnectNow() {
        switch state {
        case .stopped, .unavailable: return
        case .connecting, .watching, .waiting: restart()
        }
    }

    public func stop() async {
        generation += 1
        loop?.cancel()
        loop = nil
        pendingChange?.cancel()
        pendingChange = nil
        await setState(.stopped, generation: generation)
    }

    private func restart() {
        generation += 1
        loop?.cancel()
        let generation = generation
        loop = Task { [weak self] in await self?.run(generation: generation) }
    }

    // MARK: - Loop

    private func run(generation: Int) async {
        var attempt = 0
        while !Task.isCancelled {
            await setState(.connecting, generation: generation)
            let session = IMAPIdleSession(transport: makeTransport())
            do {
                try await session.connect()
                try await signIn(session)
                try await session.selectInbox()
                attempt = 0
                await setState(.watching, generation: generation)
                log.info("account \(self.accountID.rawValue, privacy: .public): IDLE on Inbox")
                scheduleChange() // catch up on anything that arrived while disconnected
                while !Task.isCancelled {
                    let outcome = try await session.idle(
                        renewAfter: configuration.renewInterval, doneTimeout: configuration.doneTimeout,
                        onChange: { [weak self] _ in await self?.scheduleChange() })
                    if outcome == .unsupported {
                        await session.close()
                        log.notice("account \(self.accountID.rawValue, privacy: .public): server refused IDLE; polling only")
                        await setState(.unavailable(.idleUnsupported), generation: generation)
                        return
                    }
                }
            } catch IMAPError.authenticationFailed(let failure) {
                await session.close()
                log.notice("""
                    account \(self.accountID.rawValue, privacy: .public): IMAP sign-in refused \
                    (status \(failure?.status ?? "?", privacy: .public), scope \(failure?.scope ?? "?", privacy: .public)); polling only
                    """)
                await setState(.unavailable(.authenticationFailed), generation: generation)
                return
            } catch {
                if !Task.isCancelled {
                    log.info("account \(self.accountID.rawValue, privacy: .public): IDLE dropped: \(String(describing: error), privacy: .public)")
                }
            }
            await session.close()
            if Task.isCancelled { return }
            let delay = configuration.backoff.delay(attempt: attempt, random: random())
            attempt += 1
            await setState(.waiting(retryIn: delay), generation: generation)
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    /// XOAUTH2 with the current token; on refusal, one forced refresh and retry (a token that
    /// expired between refresh and use). A second refusal is reported as `authenticationFailed`.
    private func signIn(_ session: IMAPIdleSession) async throws {
        let token: String
        do { token = try await tokens.accessToken(for: accountID) }
        catch let error as OAuthError { throw IMAPError.authenticationFailed(XOAuth2Failure(status: "\(error)")) }
        do {
            try await session.authenticate(email: emailAddress, accessToken: token)
        } catch IMAPError.authenticationFailed(let first) {
            let fresh: String
            do { fresh = try await tokens.refreshAccessToken(for: accountID, rejectedToken: token) }
            catch is OAuthError { throw IMAPError.authenticationFailed(first) }
            // The server closes the connection after a failed AUTHENTICATE on some paths;
            // a refused retry on the same session is still a refusal.
            try await session.authenticate(email: emailAddress, accessToken: fresh)
        }
    }

    /// Coalesces bursts of untagged responses (EXISTS + FETCH for one message) into one hint.
    private func scheduleChange() {
        guard pendingChange == nil else { return }
        let debounce = configuration.debounce
        pendingChange = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.fireChange()
        }
    }

    private func fireChange() async {
        pendingChange = nil
        log.info("account \(self.accountID.rawValue, privacy: .public): IDLE change -> sync hint")
        await onChange()
    }

    private func setState(_ new: State, generation: Int) async {
        guard generation == self.generation, new != state else { return }
        state = new
        await onStateChange(new)
    }
}
