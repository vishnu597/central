import Foundation

/// Things that happen without the UI asking.
public enum MailEvent: Sendable {
    /// An enqueued operation changed state (pending → completed / queued / failed).
    case operation(OperationID, OperationState)
    /// Background indexing progress for an account.
    case sync(SyncProgress)
    case connectivity(isOnline: Bool)
    /// New mail arrived (push). The UI inserts it if it belongs to the visible scope.
    case newConversation(ConversationSummary)
    /// Mailbox unread counts changed.
    case mailboxesChanged
    case outbox(OutboxItem)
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
    func conversations(in scope: MailboxScope) async -> [ConversationSummary]
    func conversation(_ id: ConversationKey) async throws -> ConversationDetail
    func search(_ query: SearchQuery, in scope: MailboxScope?) async -> [ConversationSummary]

    func enqueue(_ operation: MailOperation) async
    func retry(_ operation: OperationID) async

    func saveDraft(_ draft: ComposeDraft) async throws -> Date
    func discardDraft(_ id: DraftID) async
    /// Hand a draft to the outbox. Must be idempotent per `DraftID` so a retry
    /// can never produce a duplicate send.
    func send(_ draft: ComposeDraft) async

    func download(_ attachment: AttachmentID) -> AsyncThrowingStream<AttachmentDownload, any Error>

    /// A single stream of background events. Call once.
    func events() -> AsyncStream<MailEvent>
}
