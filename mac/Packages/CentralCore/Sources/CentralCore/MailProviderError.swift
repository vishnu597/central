import Foundation

/// How a provider call failed, in terms the operation queue and outbox can recover from.
/// Provider packages map their HTTP/transport errors onto these cases.
public enum MailProviderError: Error, Sendable, Hashable, CustomStringConvertible {
    /// No route to the provider. The request definitely did not take effect.
    /// Does not consume a retry attempt.
    case offline
    /// The request timed out or the connection dropped after it was sent: it may or may
    /// not have been applied. Sends are verified before re-sending.
    case timedOut
    /// 5xx, 429 or another retryable failure. `retryAfter` honours Retry-After headers.
    case transient(String, retryAfter: TimeInterval? = nil)
    /// Token expired/revoked. The account is suspended until credentials are restored.
    case authenticationRequired
    /// The conversation (or label/folder) no longer exists on the server.
    case notFound
    /// The server state diverged (e.g. moved by another device, precondition failed).
    /// Pass the current server state when the provider knows it; `nil` means deleted.
    case conflict(serverState: ConversationState?)
    /// A non-retryable error (validation, permission, message too large...).
    case permanent(String)

    public var description: String {
        switch self {
        case .offline: "offline"
        case .timedOut: "timed out"
        case .transient(let message, _): message
        case .authenticationRequired: "authentication required"
        case .notFound: "not found"
        case .conflict: "conflict"
        case .permanent(let message): message
        }
    }

    /// Whether this error is about the whole request (so batching can't isolate it).
    public var affectsWholeBatch: Bool {
        switch self {
        case .offline, .timedOut, .transient, .authenticationRequired: true
        case .notFound, .conflict, .permanent: false
        }
    }

    /// Maps arbitrary errors (URLError, cancellation, provider SDK errors) onto the
    /// engine's recovery categories.
    public static func classify(_ error: any Error) -> MailProviderError {
        if let error = error as? MailProviderError { return error }
        if error is CancellationError { return .transient("cancelled") }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dataNotAllowed,
                .internationalRoamingOff, .dnsLookupFailed:
                return .offline
            case .timedOut, .networkConnectionLost:
                return .timedOut
            case .userAuthenticationRequired:
                return .authenticationRequired
            default:
                return .transient(urlError.localizedDescription)
            }
        }
        return .transient(String(describing: error))
    }
}
