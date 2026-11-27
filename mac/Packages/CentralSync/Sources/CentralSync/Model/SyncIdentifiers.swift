import CentralCore
import Foundation

/// Identifies a single queued mailbox operation.
public struct OperationID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

/// Groups the per-conversation operations created by one user gesture (e.g. a bulk archive).
public struct BatchID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

/// Identifies a draft / outgoing message in the outbox.
public struct OutgoingMessageID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

extension Sequence where Element: Hashable {
    /// Removes duplicates while preserving first-seen order.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
