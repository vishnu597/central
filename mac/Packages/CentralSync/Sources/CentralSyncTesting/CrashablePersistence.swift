import CentralCore
import CentralSync
import Foundation
import Synchronization

/// Wraps a real persistence and simulates the process dying: after `crash()`, every
/// write from this handle is silently dropped (the "dead" process can't touch disk),
/// while a fresh handle over the same underlying store sees exactly what was committed.
public final class CrashablePersistence: OperationPersistence {
    public let underlying: any OperationPersistence
    private let crashed = Mutex(false)
    private let failWrites = Mutex(false)

    public init(_ underlying: any OperationPersistence) {
        self.underlying = underlying
    }

    public func crash() { crashed.withLock { $0 = true } }

    /// Makes writes throw (disk full / I/O error) without crashing.
    public func setWritesFail(_ fail: Bool) { failWrites.withLock { $0 = fail } }

    public var isCrashed: Bool { crashed.withLock { $0 } }

    private func checkWritable() throws -> Bool {
        if crashed.withLock({ $0 }) { return false }
        if failWrites.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        return true
    }

    public func loadOperations() throws -> [MailboxOperation] { try underlying.loadOperations() }

    public func saveOperations(_ upserts: [MailboxOperation], deleting deletions: [OperationID]) throws {
        guard try checkWritable() else { return }
        try underlying.saveOperations(upserts, deleting: deletions)
    }

    public func loadOutgoingMessages() throws -> [OutgoingMessage] { try underlying.loadOutgoingMessages() }

    public func saveOutgoingMessage(_ message: OutgoingMessage) throws {
        guard try checkWritable() else { return }
        try underlying.saveOutgoingMessage(message)
    }

    public func deleteOutgoingMessage(_ id: OutgoingMessageID) throws {
        guard try checkWritable() else { return }
        try underlying.deleteOutgoingMessage(id)
    }
}
