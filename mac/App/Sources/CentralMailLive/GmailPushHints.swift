import CentralAuth
import CentralGmail
import Foundation
import os

/// Runs one `GmailIdleWatcher` per Gmail account and turns its change hints into
/// `MailSyncCoordinator.pushHint` calls (the coordinator's normal history sync; IMAP never
/// fetches mail). While a watcher is in IDLE, the coordinator relaxes polling for that account.
///
/// Optional by design: accounts whose grant lacks `https://mail.google.com/`, whose IMAP
/// sign-in is refused, or whose server refuses IDLE just keep polling. Nothing here surfaces
/// an error to the UI; it only logs.
public actor GmailPushHints {
    public typealias TransportFactory = @Sendable () -> any IMAPTransport

    private let coordinator: MailSyncCoordinator
    private let makeTransport: TransportFactory
    private let configuration: GmailIdleWatcher.Configuration
    private var watchers: [AccountID: GmailIdleWatcher] = [:]
    private let log = Logger(subsystem: "studio.central.mac", category: "gmail-idle")

    public init(coordinator: MailSyncCoordinator, configuration: GmailIdleWatcher.Configuration = .init(),
                transport: @escaping TransportFactory = { NetworkIMAPTransport() }) {
        self.coordinator = coordinator
        self.configuration = configuration
        self.makeTransport = transport
    }

    /// Whether IDLE is worth trying for a grant. Unknown scopes (`nil` or empty) are tried:
    /// a refused sign-in then falls back to polling.
    public static func shouldAttemptIdle(grantedScopes: [String]?) -> Bool {
        guard let grantedScopes, !grantedScopes.isEmpty else { return true }
        return grantedScopes.contains(OAuthConfiguration.gmailIMAPScope)
    }

    /// Starts (or restarts, after re-authentication) the watcher for a Gmail account.
    public func start(account: Account, tokens: any AccessTokenProvider, grantedScopes: [String]?) async {
        guard account.provider == .gmail else { return }
        guard Self.shouldAttemptIdle(grantedScopes: grantedScopes) else {
            log.notice("account \(account.id.rawValue, privacy: .public): grant lacks \(OAuthConfiguration.gmailIMAPScope, privacy: .public); polling only until the account signs in again")
            await stop(account.id)
            return
        }
        if let existing = watchers[account.id] { await existing.start(); return }
        let coordinator = coordinator
        let id = account.id
        let watcher = GmailIdleWatcher(
            accountID: id, emailAddress: account.emailAddress, tokens: tokens, configuration: configuration,
            transport: makeTransport,
            onChange: { await coordinator.pushHint(id) },
            onStateChange: { state in await coordinator.setPushConnected(state.isWatching, for: id) })
        watchers[id] = watcher
        await watcher.start()
    }

    public func stop(_ account: AccountID) async {
        await watchers.removeValue(forKey: account)?.stop()
        await coordinator.setPushConnected(false, for: account)
    }

    public func stopAll() async {
        for id in Array(watchers.keys) { await stop(id) }
    }

    /// Network path changed or the Mac woke: drop stale connections and reconnect now.
    public func reconnectAll() async {
        for watcher in watchers.values { await watcher.reconnectNow() }
    }

    public func state(_ account: AccountID) async -> GmailIdleWatcher.State? {
        await watchers[account]?.state
    }
}
