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
public enum MailEnvironmentError: Error, Sendable, LocalizedError, Equatable {
    case accountNotFound
    case differentAccount(expected: String, signedIn: String)

    public var errorDescription: String? {
        switch self {
        case .accountNotFound: "That account is no longer connected."
        case .differentAccount(let expected, let signedIn):
            "You signed in as \(signedIn). To reconnect, sign in as \(expected)."
        }
    }
}

public final class MailEnvironment: Sendable {
    public let store: CentralStore
    public let engine: SyncEngine
    public let router: MailProviderRouter
    public let coordinator: MailSyncCoordinator
    public let data: LiveMailboxDataSource
    /// Background on-device embedding of messages for semantic search. nil when this Mac has
    /// no usable NaturalLanguage model; keyword search works either way.
    public let indexer: SemanticIndexer?
    public let auth: AuthConfiguration
    /// Gmail IMAP IDLE push hints; `nil` when disabled (tests, `CentralDisableIMAPIdle`).
    public let push: GmailPushHints?
    private let credentials: any CredentialStore
    private let session: URLSession?
    private let gmailBaseURL: URL?
    private let graphBaseURL: URL?
    private let tokenClients: Mutex<[ProviderKind: OAuthClient]> = Mutex([:])
    private let outboxDirectory: URL

    /// Opens (or creates) everything under `directory`. Does file and database I/O, so
    /// call it off the main thread.
    public init(directory: URL, auth: AuthConfiguration, credentials: any CredentialStore,
                reachability: any ReachabilityMonitoring = NetworkPathReachability(),
                lifecycle: (any LifecycleMonitoring)? = nil,
                session: URLSession? = nil, gmailBaseURL: URL? = nil, graphBaseURL: URL? = nil,
                pollingPolicy: PollingPolicy = PollingPolicy(),
                imapTransport: GmailPushHints.TransportFactory? = nil,
                clock: any SyncClock = SystemClock(),
                queueConfiguration: MailboxOperationQueue.Configuration = .init(),
                outboxConfiguration: Outbox.Configuration = .init(),
                draftReconcileDelay: Duration = .seconds(3),
                semanticEmbedder: (any TextEmbedder)? = NLTextEmbedder.automatic()) throws {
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
            outboxConfiguration: outboxConfiguration,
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
        let indexer = semanticEmbedder.map { SemanticIndexer(index: SemanticIndex(store: store, embedder: $0)) }
        self.indexer = indexer
        self.store = store
        self.router = router
        self.engine = engine
        self.coordinator = coordinator
        self.data = LiveMailboxDataSource(store: store, engine: engine, router: router, coordinator: coordinator,
                                          outboxDirectory: outboxFiles, indexer: indexer,
                                          draftReconcileDelay: draftReconcileDelay, clock: clock)
        self.outboxDirectory = outboxFiles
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
        var registered: [any MailProvider] = []
        for account in (try? await store.accounts()) ?? [] {
            guard let provider = try? makeProvider(for: account.provider, accountID: account.id) else { continue }
            await register(provider)
            registered.append(provider)
            accounts.append(account)
        }
        try? await engine.start()
        for account in accounts {
            if let tokens = tokenClient(for: account.provider) { await startPush(for: account, tokens: tokens) }
        }
        await indexer?.schedule()
        await data.startScheduling()
        await coordinator.syncAll()
        await coordinator.startPolling()
        // Aliases and signatures change rarely; refresh them once per launch, off the sync path.
        Task.detached(priority: .utility) { [self] in
            for provider in registered { await refreshIdentities(provider) }
        }
    }

    public func stop() async {
        await indexer?.stop()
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
            let client = if let gmailBaseURL { GmailClient(accountID: accountID, tokenProvider: tokens, session: session, baseURL: gmailBaseURL, pacer: .unpaced) }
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
            let rekeyed = restored ?? (try? makeProvider(for: kind, accountID: match.id))
            if let rekeyed { await register(rekeyed) }
            await engine.credentialsRestored(for: match.id)
            await coordinator.syncNow(match.id)
            if let tokens = tokens ?? tokenClient(for: kind) { await startPush(for: match, tokens: tokens) }
            if let rekeyed { await refreshIdentities(rekeyed) }
            return match
        }
        await engine.allowAccount(accountID)
        let account = try await store.addAccount(Account(
            id: accountID, provider: kind, emailAddress: profile.emailAddress, displayName: profile.displayName ?? "",
            aliases: profile.aliases, sortOrder: (existing.map(\.sortOrder).max() ?? -1) + 1))
        await register(provider)
        await coordinator.syncNow(account.id)
        if let tokens = tokens ?? tokenClient(for: kind) { await startPush(for: account, tokens: tokens) }
        await refreshIdentities(provider)
        return account
    }

    /// The app became active (sync every account now, poll at the active interval) or
    /// resigned active / was hidden (poll at the slower background interval).
    public func setApplicationActive(_ isActive: Bool) async {
        if isActive { await engine.reassertAvailability() }
        await coordinator.setAppActive(isActive)
    }

    /// Reconnects an account whose credentials expired or were revoked. `signedInAs` holds the
    /// fresh credentials from the browser sign-in; they must belong to the same address, or
    /// they're discarded and nothing changes.
    public func reconnectAccount(_ id: AccountID, signedInAs temporary: AccountID,
                                 tokens: (any AccessTokenProvider)? = nil) async throws -> Account {
        guard let account = try await store.account(id: id) else { throw MailEnvironmentError.accountNotFound }
        do {
            let probe: any MailProvider = if let tokens { try makeProvider(for: account.provider, accountID: temporary, tokens: tokens) }
                                          else { try makeProvider(for: account.provider, accountID: temporary) }
            let profile = try await probe.accountProfile()
            guard profile.emailAddress.caseInsensitiveCompare(account.emailAddress) == .orderedSame else {
                throw MailEnvironmentError.differentAccount(expected: account.emailAddress, signedIn: profile.emailAddress)
            }
        } catch {
            try? await credentials.delete(accountID: temporary.rawValue)
            throw error
        }
        return try await addAccount(kind: account.provider, signedInAs: temporary, tokens: tokens)
    }

    /// Removes an account and everything Central kept for it: store rows (mail, folders,
    /// FTS rows, attachments, sync cursors, identities, contacts), cached files, queued
    /// mailbox changes, outbox messages and their staged attachments, and its Keychain
    /// credentials (revoking the grant with the provider when possible). Other accounts
    /// are untouched.
    public func removeAccount(_ id: AccountID) async throws {
        await push?.stop(id)
        await coordinator.remove(account: id)
        await router.remove(account: id)
        let outgoing = try await engine.removeAccount(id)
        await data.forget(account: id, outgoing: outgoing)
        for message in outgoing {
            for directory in Set(message.attachments.map { $0.fileURL.deletingLastPathComponent() })
            where directory.path.hasPrefix(outboxDirectory.path) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let kind = try await store.account(id: id)?.provider
        try await store.removeAccount(id: id)
        // Vectors went with the messages (cascade); drop them from memory too.
        try? await indexer?.index.reload()
        // Revocation is best effort (it needs the network); the Keychain item goes regardless.
        if let kind, let client = tokenClient(for: kind) { try? await client.disconnect(accountID: id, revoke: true) }
        try await credentials.delete(accountID: id.rawValue)
        await data.accountsChanged()
    }

    private func refreshIdentities(_ provider: any MailProvider) async {
        guard let account = try? await store.account(id: provider.accountID) else { return }
        var identities = (try? await provider.sendAsIdentities()) ?? []
        if identities.isEmpty {
            // Outlook (and Gmail if the call failed): the primary address only, unless we already
            // have Gmail's list from an earlier refresh.
            if account.provider == .gmail, let stored = try? await store.sendIdentities(accountID: account.id), !stored.isEmpty { return }
            identities = [SendIdentity(accountID: account.id, address: account.emailAddress, displayName: account.displayName,
                                       isPrimary: true, isDefault: true)]
        } else if !identities.contains(where: { $0.isPrimary }) {
            identities.insert(SendIdentity(accountID: account.id, address: account.emailAddress, displayName: account.displayName,
                                           isPrimary: true), at: 0)
        }
        try? await store.replaceSendIdentities(identities, accountID: account.id)
        await data.accountsChanged()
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
