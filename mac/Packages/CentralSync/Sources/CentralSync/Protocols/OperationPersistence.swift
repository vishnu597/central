import CentralCore
import Foundation
import Synchronization

/// Durable storage for the operation queue and the outbox.
///
/// Calls are synchronous: they're issued from the queue/outbox actors (never the main
/// thread) and must complete before the engine acknowledges a change. Each call must be
/// atomic — a crash mid-call leaves either the old or the new state.
public protocol OperationPersistence: Sendable {
    func loadOperations() throws -> [MailboxOperation]
    /// Atomically upsert `upserts` and delete `deletions`.
    func saveOperations(_ upserts: [MailboxOperation], deleting deletions: [OperationID]) throws

    func loadOutgoingMessages() throws -> [OutgoingMessage]
    func saveOutgoingMessage(_ message: OutgoingMessage) throws
    func deleteOutgoingMessage(_ id: OutgoingMessageID) throws
}

/// Volatile persistence for tests and previews. A shared instance survives "restarts"
/// of the queue/outbox actors within one process.
public final class InMemoryOperationPersistence: OperationPersistence {
    private struct State {
        var operations: [OperationID: MailboxOperation] = [:]
        var outgoing: [OutgoingMessageID: OutgoingMessage] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public func loadOperations() throws -> [MailboxOperation] {
        state.withLock { $0.operations.values.sorted { $0.sequence < $1.sequence } }
    }

    public func saveOperations(_ upserts: [MailboxOperation], deleting deletions: [OperationID]) throws {
        state.withLock { state in
            for id in deletions { state.operations[id] = nil }
            for operation in upserts { state.operations[operation.id] = operation }
        }
    }

    public func loadOutgoingMessages() throws -> [OutgoingMessage] {
        state.withLock { $0.outgoing.values.sorted { $0.createdAt < $1.createdAt } }
    }

    public func saveOutgoingMessage(_ message: OutgoingMessage) throws {
        state.withLock { $0.outgoing[message.id] = message }
    }

    public func deleteOutgoingMessage(_ id: OutgoingMessageID) throws {
        _ = state.withLock { $0.outgoing.removeValue(forKey: id) }
    }
}
