import Foundation

/// Things that happen without the UI asking.
public enum MailEvent: Sendable {
    /// An enqueued operation changed state (pending → completed / queued / failed).
    case operation(OperationID, OperationState)
    /// Background indexing progress for an account.
    case sync(SyncProgress)
    /// On-device semantic search indexing progress (all accounts). Never blocks anything.
    case searchIndex(SearchIndexProgress)
    case connectivity(isOnline: Bool)
    /// New mail arrived (push). The UI inserts it if it belongs to the visible scope.
    case newConversation(ConversationSummary)
    /// Mailbox unread counts changed.
    case mailboxesChanged
    case outbox(OutboxItem)
    /// Stored conversations changed (sync delivered mail or reconciled state). Reload visible lists.
    case conversationsChanged
    /// The account's credentials expired or were revoked. Its changes wait until it reconnects.
    case authenticationRequired(AccountID)
    /// A saved draft's server copy changed state (saved locally → syncing → synced / failed).
    case draftSync(DraftID, DraftSyncState)
    /// A draft was changed (or deleted, `nil`) on another device. `keptBoth` means it was also
    /// edited here, so both versions were kept as separate drafts.
    case draftChangedElsewhere(DraftID, ComposeDraft?, keptBoth: Bool)
    /// Accounts or their send-as identities changed (alias list refreshed, account removed).
    case accountsChanged
}

/// Position after the last row of a page. Opaque to the UI.
public struct ListCursor: Hashable, Sendable {
    public let date: Date
    public let token: Int64
    public init(date: Date, token: Int64) {
        self.date = date
        self.token = token
    }
}

/// One window of a conversation list, newest first.
public struct ConversationPage: Sendable, Hashable {
    public var items: [ConversationSummary]
    /// Pass to the next `conversations(in:after:limit:)` call; `nil` when this is the last page.
    public var next: ListCursor?
    public init(items: [ConversationSummary], next: ListCursor?) {
        self.items = items
        self.next = next
    }
}

public enum MailDataError: Error, Sendable, LocalizedError {
    case notFound
    case offline
    case rejected(String)

    public var errorDescription: String? {
        switch self {
        case .notFound: "This conversation is no longer available."
        case .offline: "You're offline."
        case .rejected(let reason): reason
        }
    }
}

/// The seam between the interface and storage/sync.
///
/// Contract:
/// - Reads come from the local store and must return without touching the network.
/// - `enqueue` commits to the local store before returning, then delivers the
///   change to the provider in the background. Progress arrives via `events`.
/// - Implementations are actors (or otherwise thread-safe); nothing here runs
///   on the main thread.
public protocol MailboxDataSource: AnyObject, Sendable {
    func accounts() async -> [Account]
    func mailboxes() async -> [Mailbox]
    /// A page of the list, read from the local store (keyset pagination).
    func conversations(in scope: MailboxScope, after cursor: ListCursor?, limit: Int) async -> ConversationPage
    func conversation(_ id: ConversationKey) async throws -> ConversationDetail
    func search(_ query: SearchQuery, in scope: MailboxScope?) async -> [ConversationSummary]
    /// Results as they improve: keyword and filter matches first, then (when a local semantic
    /// index exists) the same list with meaning-based matches appended below it. Every later
    /// list starts with the previous one unchanged, so rows on screen never move.
    func searchUpdates(_ query: SearchQuery, in scope: MailboxScope?) -> AsyncStream<[ConversationSummary]>

    func enqueue(_ operation: MailOperation) async
    func retry(_ operation: OperationID) async
    /// Reverts an enqueued operation through the sync engine (cancelling it outright while
    /// it's still inside its grace window). Returns `false` if the source can't, in which
    /// case the caller enqueues the inverse action itself.
    func undo(_ operation: OperationID) async -> Bool

    /// Durably saves the composer's latest content on this Mac (then syncs it to the server
    /// in the background). Returns when the local save is committed.
    func saveDraft(_ draft: ComposeDraft) async throws -> Date
    /// Discards a draft here and on the server.
    func discardDraft(_ id: DraftID) async
    /// The draft behind a row in a Drafts list, ready to reopen in the composer (importing a
    /// server draft created elsewhere if needed). `nil` if the row isn't a draft.
    func resumeDraft(_ conversation: ConversationKey) async -> ComposeDraft?
    /// The composer for this draft closed (its server copy may now follow remote edits).
    func draftClosed(_ id: DraftID) async
    /// Hand a draft to the outbox. Must be idempotent per `DraftID` so a retry
    /// can never produce a duplicate send.
    func send(_ draft: ComposeDraft) async

    /// "Send later": hands a draft to the outbox to send at `date`. Idempotent per `DraftID`
    /// like `send`. Local: it goes out only while Central is running, online and awake (or at
    /// the next launch/wake after `date`).
    func scheduleSend(_ draft: ComposeDraft, at date: Date) async throws
    /// Messages waiting for their "Send later" time, soonest first.
    func scheduledSends() async -> [OutboxItem]
    /// Takes a scheduled message back before it sends, returning it as an editable draft
    /// (`nil` if it already left or isn't known).
    func cancelScheduledSend(_ id: DraftID) async -> ComposeDraft?

    func download(_ attachment: AttachmentID) -> AsyncThrowingStream<AttachmentDownload, any Error>

    /// Every address each account can send as (primary first), with signatures.
    func sendIdentities() async -> [SendIdentity]
    /// Saves the user's signature for one send-as address (`nil` restores the provider's).
    func setSignature(_ signature: String?, account: AccountID, address: String) async
    /// People matching what's typed in a recipient field, best first. Reads the local index only.
    func contactSuggestions(_ text: String, limit: Int) async -> [Person]

    /// A single stream of background events. Call once.
    func events() -> AsyncStream<MailEvent>
}

extension MailboxDataSource {
    /// Every conversation in a scope (all pages). For tests and small scopes only; the UI pages.
    public func conversations(in scope: MailboxScope) async -> [ConversationSummary] {
        var all: [ConversationSummary] = []
        var cursor: ListCursor?
        repeat {
            let page = await conversations(in: scope, after: cursor, limit: 1_000)
            all += page.items
            cursor = page.next
        } while cursor != nil
        return all
    }

    public func undo(_ operation: OperationID) async -> Bool { false }
    public func resumeDraft(_ conversation: ConversationKey) async -> ComposeDraft? { nil }
    public func draftClosed(_ id: DraftID) async {}

    /// One update: the plain `search` result.
    public func searchUpdates(_ query: SearchQuery, in scope: MailboxScope?) -> AsyncStream<[ConversationSummary]> {
        AsyncStream { continuation in
            let task = Task {
                let results = await self.search(query, in: scope)
                if !Task.isCancelled { continuation.yield(results) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func sendIdentities() async -> [SendIdentity] {
        await accounts().map { SendIdentity(accountID: $0.id, address: $0.emailAddress, displayName: $0.displayName, isPrimary: true) }
    }
    public func setSignature(_ signature: String?, account: AccountID, address: String) async {}
    public func contactSuggestions(_ text: String, limit: Int) async -> [Person] { [] }

    public func scheduleSend(_ draft: ComposeDraft, at date: Date) async throws {
        throw MailDataError.rejected("Send later isn't available here.")
    }
    public func scheduledSends() async -> [OutboxItem] { [] }
    public func cancelScheduledSend(_ id: DraftID) async -> ComposeDraft? { nil }
}

/// Signs accounts in. Implemented by the live environment; absent on mock data.
@MainActor
public protocol AccountConnecting: AnyObject {
    /// Whether OAuth client IDs for `provider` are configured.
    func isConfigured(_ provider: ProviderKind) -> Bool
    /// What to tell the user when `provider` isn't configured.
    func configurationHelp(_ provider: ProviderKind) -> String
    /// Runs the browser sign-in, then adds the account and starts syncing it.
    func connect(_ provider: ProviderKind) async throws -> Account
    /// Signs an existing account in again (expired or revoked credentials) and resumes its sync.
    /// Fails if the user signs in as a different address.
    func reconnect(_ account: Account) async throws -> Account
    /// Removes the account: its local mail, queued changes, outbox, caches and Keychain items.
    func remove(_ account: AccountID) async throws
}
