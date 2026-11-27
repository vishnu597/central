import CentralCore
import Foundation

/// Everything observable the sync layer does, for UI badges ("Sending…", "1 action
/// pending", "Couldn't archive — Retry"), toasts and diagnostics.
public enum SyncEvent: Sendable, Hashable {
    case operationEnqueued(MailboxOperation)
    /// Coalescing removed an unsent operation (superseded or cancelled out).
    case operationCoalesced(OperationID, into: OperationID?)
    case operationRetryScheduled(MailboxOperation)
    case operationCompleted(MailboxOperation)
    case operationFailed(MailboxOperation)
    case operationDiscarded(OperationID)
    case conflictResolved(ConversationKey, serverState: ConversationState?)

    case outgoingChanged(OutgoingMessage)
    case outgoingDiscarded(OutgoingMessageID)

    case authenticationRequired(AccountID)
    case connectivityChanged(isOnline: Bool)
    case suspended(Set<SuspensionReason>)
    case resumed
    case recoveryRequested(RecoveryReason)
    case persistenceError(String)
}

/// Why the engine is currently not talking to providers.
public enum SuspensionReason: String, Sendable, Hashable, Codable {
    case offline
    case asleep
    case manual
}

/// Why the engine asks the store/providers to run a catch-up sync (Gmail history /
/// Graph delta) before draining queued work.
public enum RecoveryReason: String, Sendable, Hashable, Codable {
    case launch
    case reconnected
    case didWake
    case credentialsRestored
}
