import CentralCore
import Foundation

/// What the server told us that contradicts an operation.
public enum RemoteConflict: Sendable, Hashable {
    case notFound
    case stateMismatch(serverState: ConversationState?)
}

public enum ConflictResolution: Sendable, Hashable {
    /// Client intent wins: re-send (counts as an attempt, bounded by the retry policy).
    case retry
    /// Server wins: drop the operation and rebase the local view on `serverState`
    /// (with any other pending operations re-applied on top). `nil` = gone on server.
    case acceptServer(ConversationState?)
    /// The server already reflects the intent (or the intent is moot); complete it.
    case treatAsCompleted
    /// Give up and surface to the user.
    case fail(String)
}

public protocol ConflictResolving: Sendable {
    func resolve(_ operation: MailboxOperation, conflict: RemoteConflict) -> ConflictResolution
}

/// Default policy:
/// - Trash/delete of something already gone → done.
/// - Anything else on a vanished conversation → accept server (remove locally).
/// - Server already in the desired state → done.
/// - Location change when the conversation was moved elsewhere by another client
///   (server location ≠ our prior location) → server wins; we never yank mail out of a
///   folder the user filed it into on another device.
/// - Idempotent flags/labels (read, star, label) → client intent wins; retry.
public struct DefaultConflictResolver: ConflictResolving {
    public init() {}

    public func resolve(_ operation: MailboxOperation, conflict: RemoteConflict) -> ConflictResolution {
        switch conflict {
        case .notFound:
            switch operation.action {
            case .deletePermanently, .move(.trash): return .treatAsCompleted
            default: return .acceptServer(nil)
            }
        case .stateMismatch(let serverState):
            guard let serverState else {
                if operation.action == .deletePermanently || operation.action == .trash { return .treatAsCompleted }
                return .acceptServer(nil)
            }
            if operation.action.applied(to: serverState) == serverState { return .treatAsCompleted }
            switch operation.action.dimension {
            case .location:
                if let prior = operation.priorState, prior.location != serverState.location {
                    return .acceptServer(serverState)
                }
                return .retry
            case .existence:
                return .acceptServer(serverState)
            case .read, .starred, .label:
                return .retry
            }
        }
    }
}
