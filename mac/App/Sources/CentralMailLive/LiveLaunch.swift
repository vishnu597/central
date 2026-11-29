import AppKit
import CentralAuth
import CentralGmail
import CentralMail
import CentralSync
import Foundation

/// Builds the live stack for the app. `MailEnvironment` opens databases, so it's created
/// on a background task; the UI gets a data source and a connector immediately, and their
/// calls simply wait for the environment to finish opening.
public enum LiveLaunch {
    @MainActor
    public static func make(directory: URL = MailEnvironment.defaultDirectory(),
                            auth: AuthConfiguration = .load()) -> (data: any MailboxDataSource, connector: any AccountConnecting) {
        let lifecycle = WorkspaceLifecycleMonitor()
        let policy = PollingPolicy.load()
        // IMAP IDLE push hints for Gmail; `defaults write studio.central.mac CentralDisableIMAPIdle -bool YES` turns them off.
        let imap: GmailPushHints.TransportFactory? = UserDefaults.standard.bool(forKey: "CentralDisableIMAPIdle")
            ? nil : { @Sendable () -> any IMAPTransport in NetworkIMAPTransport() }
        let environment = Task.detached(priority: .userInitiated) { () -> Result<MailEnvironment, any Error> in
            do {
                let env = try MailEnvironment(directory: directory, auth: auth,
                                              credentials: KeychainCredentialStore(service: "studio.central.mac.oauth"),
                                              lifecycle: lifecycle, pollingPolicy: policy, imapTransport: imap)
                await env.start()
                return .success(env)
            } catch {
                return .failure(error)
            }
        }
        ApplicationActivityMonitor.shared.observe { isActive in
            Task.detached {
                guard let env = try? await environment.value.get() else { return }
                await env.setApplicationActive(isActive)
            }
        }
        return (DeferredMailboxDataSource(environment), LiveAccountConnector(environment: environment, auth: auth))
    }
}

/// Forwards to the live data source once the environment has opened.
final class DeferredMailboxDataSource: MailboxDataSource {
    private let environment: Task<Result<MailEnvironment, any Error>, Never>

    init(_ environment: Task<Result<MailEnvironment, any Error>, Never>) { self.environment = environment }

    private var live: LiveMailboxDataSource? {
        get async { try? await environment.value.get().data }
    }

    func accounts() async -> [Account] { await live?.accounts() ?? [] }
    func mailboxes() async -> [Mailbox] { await live?.mailboxes() ?? [] }
    func conversations(in scope: MailboxScope, after cursor: ListCursor?, limit: Int) async -> ConversationPage {
        await live?.conversations(in: scope, after: cursor, limit: limit) ?? ConversationPage(items: [], next: nil)
    }
    func conversation(_ id: ConversationKey) async throws -> ConversationDetail {
        guard let live = await live else { throw MailDataError.notFound }
        return try await live.conversation(id)
    }
    func search(_ query: SearchQuery, in scope: MailboxScope?) async -> [ConversationSummary] {
        await live?.search(query, in: scope) ?? []
    }
    func enqueue(_ operation: MailOperation) async { await live?.enqueue(operation) }
    func retry(_ operation: UIOperationID) async { await live?.retry(operation) }
    func undo(_ operation: UIOperationID) async -> Bool { await live?.undo(operation) ?? false }
    func saveDraft(_ draft: ComposeDraft) async throws -> Date {
        guard let live = await live else { throw MailDataError.rejected(Self.unavailable) }
        return try await live.saveDraft(draft)
    }
    func discardDraft(_ id: DraftID) async { await live?.discardDraft(id) }
    func send(_ draft: ComposeDraft) async { await live?.send(draft) }

    func download(_ attachment: AttachmentID) -> AsyncThrowingStream<AttachmentDownload, any Error> {
        let environment = environment
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard let live = try? await environment.value.get().data else {
                    continuation.finish(throwing: MailDataError.offline)
                    return
                }
                do {
                    for try await update in live.download(attachment) { continuation.yield(update) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func events() -> AsyncStream<MailEvent> {
        let environment = environment
        return AsyncStream { continuation in
            let task = Task {
                guard let live = try? await environment.value.get().data else { continuation.finish(); return }
                for await event in live.events() { continuation.yield(event) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static let unavailable = "Central couldn't open its mail database. Quit and reopen the app; if it persists, see Console for details."
}

/// Browser sign-in via CentralAuth (ASWebAuthenticationSession + PKCE), then hands the
/// new credentials to the environment, which reads the profile and starts syncing.
@MainActor
final class LiveAccountConnector: AccountConnecting {
    private let environment: Task<Result<MailEnvironment, any Error>, Never>
    private let auth: AuthConfiguration

    init(environment: Task<Result<MailEnvironment, any Error>, Never>, auth: AuthConfiguration) {
        self.environment = environment
        self.auth = auth
    }

    func isConfigured(_ provider: ProviderKind) -> Bool { auth.configuration(for: provider) != nil }

    func configurationHelp(_ provider: ProviderKind) -> String { AuthConfiguration.help(for: provider) }

    func connect(_ provider: ProviderKind) async throws -> Account {
        let env: MailEnvironment
        switch await environment.value {
        case .success(let value): env = value
        case .failure: throw MailDataError.rejected(DeferredMailboxDataSource.unavailable)
        }
        guard let tokens = env.tokenClient(for: provider) else { throw MailDataError.rejected(configurationHelp(provider)) }
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) else {
            throw MailDataError.rejected("Open the Central window, then try signing in again.")
        }
        let session = WebAuthenticationSession(presentationWindow: window)
        let accountID = AccountID(UUID().uuidString)
        try await tokens.authenticate(accountID: accountID, authorizer: session)
        return try await env.addAccount(kind: provider, signedInAs: accountID, tokens: tokens)
    }
}

/// App activation from `NSApplication` notifications: active → sync now and poll at the
/// active interval; resigned active or hidden → poll at the background interval.
@MainActor
final class ApplicationActivityMonitor {
    static let shared = ApplicationActivityMonitor()
    private var observers: [NSObjectProtocol] = []

    func observe(_ handler: @escaping @Sendable (Bool) -> Void) {
        let center = NotificationCenter.default
        let mapping: [(Notification.Name, Bool)] = [
            (NSApplication.didBecomeActiveNotification, true),
            (NSApplication.didResignActiveNotification, false),
            (NSApplication.didHideNotification, false),
        ]
        observers += mapping.map { name, isActive in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in handler(isActive) }
        }
    }
}
