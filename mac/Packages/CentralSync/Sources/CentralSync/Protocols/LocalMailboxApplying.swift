import CentralCore
import Foundation

/// The local store's write surface for optimistic updates. Implemented by the store
/// package (GRDB); `InMemoryLocalMailbox` is the reference implementation.
///
/// All calls are local and must be fast (the whole enqueue path targets < 50 ms).
public protocol LocalMailboxApplying: Sendable {
    /// Current local (already optimistic) state for each key. Missing keys are unknown locally.
    func states(for keys: [ConversationKey]) async throws -> [ConversationKey: ConversationState]
    /// Optimistically apply `action` to the local copy of `keys`.
    func apply(_ action: MailboxAction, to keys: [ConversationKey]) async throws
    /// Overwrite the local state after reconciliation (`nil` = remove locally).
    func replaceState(_ state: ConversationState?, for key: ConversationKey) async throws
}

/// Reference in-memory store, used by tests and previews.
public actor InMemoryLocalMailbox: LocalMailboxApplying {
    public private(set) var conversations: [ConversationKey: ConversationState]

    public init(_ conversations: [ConversationKey: ConversationState] = [:]) {
        self.conversations = conversations
    }

    public func states(for keys: [ConversationKey]) -> [ConversationKey: ConversationState] {
        var result: [ConversationKey: ConversationState] = [:]
        for key in keys { result[key] = conversations[key] }
        return result
    }

    public func apply(_ action: MailboxAction, to keys: [ConversationKey]) {
        for key in keys {
            guard let state = conversations[key] else { continue }
            conversations[key] = action.applied(to: state)
        }
    }

    public func replaceState(_ state: ConversationState?, for key: ConversationKey) {
        conversations[key] = state
    }

    public func state(of key: ConversationKey) -> ConversationState? { conversations[key] }

    public func set(_ state: ConversationState?, for key: ConversationKey) { conversations[key] = state }
}
