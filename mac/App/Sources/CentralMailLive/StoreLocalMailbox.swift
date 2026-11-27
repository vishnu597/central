import CentralStore
import CentralSync

/// CentralSync's optimistic write surface, implemented by CentralStore. Each call is one
/// short GRDB write transaction (well inside the 50 ms acknowledgement budget).
public struct StoreLocalMailbox: LocalMailboxApplying {
    public let store: CentralStore
    public init(store: CentralStore) { self.store = store }

    public func states(for keys: [ConversationKey]) async throws -> [ConversationKey: ConversationState] {
        try await store.conversationStates(keys)
    }

    public func apply(_ action: MailboxAction, to keys: [ConversationKey]) async throws {
        try await store.applyMailboxAction(action, to: keys)
    }

    public func replaceState(_ state: ConversationState?, for key: ConversationKey) async throws {
        try await store.replaceConversationState(state, for: key)
    }
}
