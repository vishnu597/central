import CentralAuth
import CentralGmail
import CentralOutlook
import CentralStore
import CentralSync
import Foundation
import Synchronization

/// The app's composition root: owns the store, the sync engine, the provider router,
/// incoming sync and auth, and hands the UI one `MailboxDataSource`.
///
/// ```
///  UI ─▶ LiveMailboxDataSource ─▶ CentralStore (reads, search)
///                │                  ▲          ▲
///                ▼                  │          │ batches + cursors
///           SyncEngine ─ queue/outbox ─▶ MailProviderRouter ─▶ Gmail / Outlook MailProvider
///                                               ▲
///                         MailSyncCoordinator ──┘ (folders, sync(from:), sweep, overlay)
/// ```
public final class MailEnvironment: Sendable {
    public let store: CentralStore
    public let engine: SyncEngine
    public let router: MailProviderRouter
    public let coordinator: MailSyncCoordinator
    public let data: LiveMailboxDataSource
    public let auth: AuthConfiguration
    /// Gmail IMAP IDLE push hints; `nil` when disabled (tests, `CentralDisableIMAPIdle`).
    public let push: GmailPushHints?
    private let credentials: any CredentialStore
    private let session: URLSession?
    private let gmailBaseURL: URL?
    private let graphBaseURL: URL?
    private let tokenClients: Mutex<[ProviderKind: OAuthClient]> = Mutex([:])

    /// Opens (or creates) everything under `directory`. Does file and database I/O, so
    /// call it off the main thread.
    public init(directory: URL, auth: AuthConfiguration, credentials: any CredentialStore,
                reachability: any ReachabilityMonitoring = NetworkPathReachability(),
                lifecycle: (any LifecycleMonitoring)? = nil,
                session: URLSession? = nil, gmailBaseURL: URL? = nil, graphBaseURL: URL? = nil,
                pollingPolicy: PollingPolicy = PollingPolicy(),
                imapTransport: GmailPushHints.TransportFactory? = nil,
                clock: any SyncClock = SystemClock(),
                queueConfiguration: MailboxOperationQueue.Configuration = .init()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try CentralStore(directory: directory.appendingPathComponent("Mail", isDirectory: true))
        let router = MailProviderRouter()
        let persistence = try SQLiteOperationPersistence(url: directory.appendingPathComponent("sync.sqlite"))
        // Recovery (wake, reconnect, credentials restored, conflicts) re-runs incoming sync
        // immediately; wake and reconnect also re-open IDLE connections, which won't have
        // survived sleep or a network change.
        let recoveryTarget = Mutex<(MailSyncCoordinator, GmailPushHints?)?>(nil)
        let engine = SyncEngine.make(
            persistence: persistence, local: StoreLocalMailbox(store: store), provider: router,
            reachability: reachability, lifecycle: lifecycle, clock: clock, queueConfiguration: queueConfiguration,
            recovery: { reason in
                guard let (coordinator, push) = recoveryTarget.withLock({ $0 }) else { return }
                if reason == .didWake || reason == .reconnected { await push?.reconnectAll() }
                await coordinator.syncAll()
            })
        let coordinator = MailSyncCoordinator(store: store, queue: engine.queue, policy: pollingPolicy)
        let push = imapTransport.map { GmailPushHints(coordinator: coordinator, transport: $0) }
        recoveryTarget.withLock { $0 = (coordinator, push) }
        self.push = push
        let outboxFiles = directory.appendingPathComponent("Outbox", isDirectory: true)
        self.store = store
        self.router = router
        self.engine = engine
        self.coordinator = coordinator
        self.data = LiveMailboxDataSource(store: store, engine: engine, router: router, coordinator: coordinator,
                                          outboxDirectory: outboxFiles)
        self.auth = auth
        self.credentials = credentials
        self.session = session
        self.gmailBaseURL = gmailBaseURL
        self.graphBaseURL = graphBaseURL
    }

    /// The standard on-disk location: `~/Library/Application Support/Central`
    /// (overridable with the `CentralDataDirectory` default, for testing).
    public static func defaultDirectory() -> URL {
        if let override = UserDefaults.standard.string(forKey: "CentralDataDirectory"), !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Central", isDirectory: true)
    }

    /// Starts the engine and incoming sync for every account whose provider is configured.
    public func start() async {
        // Register providers before the engine starts: its launch recovery drains the queue
        // and outbox at once, and an account with no provider yet reads as
        // `authenticationRequired`, which suspended that account's sends and mailbox actions
        // for the rest of the session.
        var accounts: [Account] = []
        for account in (try? await store.accounts()) ?? [] {
            guard let provider = try? makeProvider(for: account.provider, accountID: account.id) else { continue }
            await register(provider)
            accounts.append(account)
        }
        try? await engine.start()
        for account in accounts {
            if let tokens = tokenClient(for: account.provider) { await startPush(for: account, tokens: tokens) }
        }
        await coordinator.syncAll()
        await coordinator.startPolling()
    }

    public func stop() async {
        await push?.stopAll()
        await coordinator.stop()
        await engine.stop()
    }

    // MARK: - Accounts

    /// The shared token client for a provider (one per provider; credentials are keyed by account).
    public func tokenClient(for provider: ProviderKind) -> OAuthClient? {
        guard let configuration = auth.configuration(for: provider) else { return nil }
        return tokenClients.withLock { clients in
            if let client = clients[provider] { return client }
            let client = OAuthClient(configuration: configuration, store: credentials)
            clients[provider] = client
            return client
        }
    }

    public func makeProvider(for kind: ProviderKind, accountID: AccountID) throws -> any MailProvider {
        guard let tokens = tokenClient(for: kind) else { throw MailProviderError.authenticationRequired }
        return try makeProvider(for: kind, accountID: accountID, tokens: tokens)
    }

    public func makeProvider(for kind: ProviderKind, accountID: AccountID, tokens: any AccessTokenProvider) throws -> any MailProvider {
        switch kind {
        case .gmail:
            let client = if let gmailBaseURL { GmailClient(accountID: accountID, tokenProvider: tokens, session: session, baseURL: gmailBaseURL) }
                         else { GmailClient(accountID: accountID, tokenProvider: tokens, session: session) }
            return GmailMailProvider(client: client)
        case .outlook:
            if let graphBaseURL {
                return try OutlookMailProvider(accountID: accountID, tokens: tokens, session: session ?? .shared, baseURL: graphBaseURL)
            }
            return try OutlookMailProvider(accountID: accountID, tokens: tokens, session: session ?? .shared)
        }
    }

    /// Adds a signed-in account (credentials already saved under `accountID`): reads its
    /// profile, stores it, and starts syncing. Signing in again to an account that's already
    /// connected re-keys the fresh credentials onto the existing account instead of adding
    /// a duplicate.
    public func addAccount(kind: ProviderKind, signedInAs accountID: AccountID,
                           tokens: (any AccessTokenProvider)? = nil) async throws -> Account {
        let provider: any MailProvider = if let tokens { try makeProvider(for: kind, accountID: accountID, tokens: tokens) }
                                         else { try makeProvider(for: kind, accountID: accountID) }
        let profile = try await provider.accountProfile()
        let existing = try await store.accounts()
        if let match = existing.first(where: { $0.provider == kind && $0.emailAddress.caseInsensitiveCompare(profile.emailAddress) == .orderedSame }) {
            if match.id != accountID {
                if let credential = try await credentials.load(accountID: accountID.rawValue) {
                    try await credentials.save(credential, accountID: match.id.rawValue)
                }
                try? await credentials.delete(accountID: accountID.rawValue)
            }
            let restored = tokens.map { try? makeProvider(for: kind, accountID: match.id, tokens: $0) } ?? nil
            if let provider = restored ?? (try? makeProvider(for: kind, accountID: match.id)) { await register(provider) }
            await engine.credentialsRestored(for: match.id)
            await coordinator.syncNow(match.id)
            if let tokens = tokens ?? tokenClient(for: kind) { await startPush(for: match, tokens: tokens) }
            return match
        }
        let account = try await store.addAccount(Account(
            id: accountID, provider: kind, emailAddress: profile.emailAddress, displayName: profile.displayName ?? "",
            aliases: profile.aliases, sortOrder: existing.count))
        await register(provider)
        await coordinator.syncNow(account.id)
        if let tokens = tokens ?? tokenClient(for: kind) { await startPush(for: account, tokens: tokens) }
        return account
    }

    /// The app became active (sync every account now, poll at the active interval) or
    /// resigned active / was hidden (poll at the slower background interval).
    public func setApplicationActive(_ isActive: Bool) async {
        if isActive { await engine.reassertAvailability() }
        await coordinator.setAppActive(isActive)
    }

    public func removeAccount(_ id: AccountID) async throws {
        await push?.stop(id)
        await coordinator.remove(account: id)
        await router.remove(account: id)
        try await store.removeAccount(id: id)
        try? await credentials.delete(accountID: id.rawValue)
    }

    /// Starts Gmail IDLE for the account when enabled. Grants that report scopes without
    /// `https://mail.google.com/` (signed in before Central requested it) skip IDLE and poll.
    private func startPush(for account: Account, tokens: any AccessTokenProvider) async {
        guard let push, account.provider == .gmail else { return }
        let scopes = await (tokens as? OAuthClient)?.grantedScopes(for: account.id)
        await push.start(account: account, tokens: tokens, grantedScopes: scopes)
    }

    private func register(_ provider: any MailProvider) async {
        await router.register(provider)
        await coordinator.register(provider)
    }
}
