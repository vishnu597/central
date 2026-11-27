import CentralCore
import Foundation

/// Lifecycle of a queued mailbox operation.
///
/// ```
///             enqueue (applied locally, persisted)
///                    │
///                    ▼
///   ┌──────────▶  pending ──(grace elapsed, online, head of conversation)──▶ inFlight
///   │                ▲                                                       │
///   │                └──── transient / offline / auth / conflict-retry ──────┤
///   │                                                                         │
///   │  user retry                                     success / already-applied
///   │                                                                         ▼
///  failed ◀──────── permanent error / attempts exhausted ──────────────── completed
/// ```
public enum OperationStatus: String, Codable, Sendable, Hashable {
    /// Applied locally, waiting to be sent (grace window, backoff, offline or ordering).
    case pending
    /// A provider request is outstanding.
    case inFlight
    /// Gave up; local effect rolled back. Can be retried or discarded by the user.
    case failed
    /// Confirmed by the server (or resolved by reconciliation). Removed from persistence.
    case completed
}

/// Where an operation came from; useful for UI and diagnostics.
public enum OperationOrigin: String, Codable, Sendable, Hashable {
    case user
    case undo
    case retry
}

/// One mailbox action targeting exactly one conversation.
///
/// Bulk gestures fan out into one operation per conversation sharing a `batchID`;
/// the executor re-groups ready operations into provider batch requests.
public struct MailboxOperation: Identifiable, Codable, Sendable, Hashable {
    public var id: OperationID
    public var batchID: BatchID
    /// Monotonic enqueue order. Operations on the same conversation execute in this order.
    public var sequence: Int64
    public var key: ConversationKey
    public var action: MailboxAction
    /// Local state before this operation (or before the first operation it coalesced).
    public var priorState: ConversationState?
    public var origin: OperationOrigin
    public var status: OperationStatus
    /// Number of attempts that reached the provider and failed retryably.
    public var attempts: Int
    public var createdAt: Date
    /// Not sent before this instant: the undo grace window.
    public var notBefore: Date
    /// Not retried before this instant: backoff.
    public var nextAttemptAt: Date
    public var lastError: String?
    public var failureReason: String?

    public init(
        id: OperationID = OperationID(),
        batchID: BatchID,
        sequence: Int64,
        key: ConversationKey,
        action: MailboxAction,
        priorState: ConversationState?,
        origin: OperationOrigin = .user,
        status: OperationStatus = .pending,
        attempts: Int = 0,
        createdAt: Date,
        notBefore: Date,
        nextAttemptAt: Date,
        lastError: String? = nil,
        failureReason: String? = nil
    ) {
        self.id = id
        self.batchID = batchID
        self.sequence = sequence
        self.key = key
        self.action = action
        self.priorState = priorState
        self.origin = origin
        self.status = status
        self.attempts = attempts
        self.createdAt = createdAt
        self.notBefore = notBefore
        self.nextAttemptAt = nextAttemptAt
        self.lastError = lastError
        self.failureReason = failureReason
    }

    /// Pending or in flight: still affects the optimistic local view.
    public var isActive: Bool { status == .pending || status == .inFlight }

    /// Earliest instant this operation may be sent.
    public var eligibleAt: Date { max(notBefore, nextAttemptAt) }
}
