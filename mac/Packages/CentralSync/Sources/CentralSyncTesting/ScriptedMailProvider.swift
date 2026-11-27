import CentralCore
import CentralSync
import Foundation
import Synchronization

/// A simulated mail server with scriptable failures. Applies successful mutations to its
/// own conversation states and records every call, so tests can assert exactly what
/// reached the "network".
public final class ScriptedMailProvider: MailProviderClient {
    public struct PerformCall: Sendable, Hashable {
        public let action: MailboxAction
        public let conversations: [ConversationID]
        public let account: AccountID
    }

    public enum SendBehavior: Sendable {
        case succeed
        /// Rejected before delivery.
        case fail(MailProviderError)
        /// Delivered, but the response is lost (timeout / connection drop).
        case deliverThenFail(MailProviderError)
        /// Delivered, then the call never returns (until the task is cancelled) —
        /// use with `CrashablePersistence.crash()` to simulate dying mid-send.
        case deliverThenHang
    }

    private struct State {
        var server: [ConversationKey: ConversationState] = [:]
        var performCalls: [PerformCall] = []
        var performErrors: [MailProviderError] = []
        var conversationErrors: [ConversationKey: MailProviderError] = [:]
        var performHook: (@Sendable (PerformCall) async throws -> Void)?
        var sendScript: [SendBehavior] = []
        var sendAttempts: [OutgoingMessage] = []
        var delivered: [OutgoingMessage] = []
        var receipts: [String: SentMessageReceipt] = [:]
        var lookupCount = 0
        var lookupErrors: [MailProviderError] = []
    }

    private let state = Mutex(State())

    public init(server: [ConversationKey: ConversationState] = [:]) {
        state.withLock { $0.server = server }
    }

    // MARK: Scripting

    public func setServerState(_ value: ConversationState?, for key: ConversationKey) {
        state.withLock { $0.server[key] = value }
    }

    public func serverState(for key: ConversationKey) -> ConversationState? {
        state.withLock { $0.server[key] }
    }

    /// The next `perform` calls throw these errors, in order.
    public func failNextPerforms(_ errors: MailProviderError...) {
        state.withLock { $0.performErrors += errors }
    }

    /// Any request touching `key` throws `error` until cleared.
    public func setError(_ error: MailProviderError?, for key: ConversationKey) {
        state.withLock { $0.conversationErrors[key] = error }
    }

    /// Runs before each perform (e.g. to suspend, or to observe state mid-flight).
    public func setPerformHook(_ hook: (@Sendable (PerformCall) async throws -> Void)?) {
        state.withLock { $0.performHook = hook }
    }

    public func scriptSends(_ behaviors: SendBehavior...) {
        state.withLock { $0.sendScript += behaviors }
    }

    public func failNextLookups(_ errors: MailProviderError...) {
        state.withLock { $0.lookupErrors += errors }
    }

    // MARK: Observations

    public var performCalls: [PerformCall] { state.withLock { $0.performCalls } }
    /// Every call to `send` (including rejected ones).
    public var sendAttempts: [OutgoingMessage] { state.withLock { $0.sendAttempts } }
    /// Messages that actually went out. Duplicates here are duplicate sends.
    public var deliveredMessages: [OutgoingMessage] { state.withLock { $0.delivered } }
    public var lookupCount: Int { state.withLock { $0.lookupCount } }

    public func resetCalls() {
        state.withLock { $0.performCalls.removeAll() }
    }

    // MARK: MailProviderClient

    public func perform(_ action: MailboxAction, on conversations: [ConversationID], account: AccountID) async throws {
        let call = PerformCall(action: action, conversations: conversations, account: account)
        let hook = state.withLock { state in
            state.performCalls.append(call)
            return state.performHook
        }
        if let hook { try await hook(call) }
        try state.withLock { state in
            if !state.performErrors.isEmpty { throw state.performErrors.removeFirst() }
            let keys = conversations.map { ConversationKey(account: account, conversation: $0) }
            for key in keys {
                if let error = state.conversationErrors[key] { throw error }
            }
            for key in keys {
                if let current = state.server[key] {
                    state.server[key] = action.applied(to: current)
                }
            }
        }
    }

    public func send(_ message: OutgoingMessage) async throws -> SentMessageReceipt {
        let behavior = state.withLock { state -> SendBehavior in
            state.sendAttempts.append(message)
            return state.sendScript.isEmpty ? .succeed : state.sendScript.removeFirst()
        }
        switch behavior {
        case .fail(let error):
            throw error
        case .succeed:
            return deliver(message)
        case .deliverThenFail(let error):
            _ = deliver(message)
            throw error
        case .deliverThenHang:
            _ = deliver(message)
            try await Task.sleep(for: .seconds(3_600))
            throw MailProviderError.timedOut
        }
    }

    private func deliver(_ message: OutgoingMessage) -> SentMessageReceipt {
        state.withLock { state in
            state.delivered.append(message)
            let receipt = SentMessageReceipt(
                remoteMessageID: "remote-\(state.delivered.count)",
                conversationID: message.conversationID,
                sentAt: nil)
            state.receipts[message.messageIDHeader] = receipt
            return receipt
        }
    }

    public func findSentMessage(messageIDHeader: String, account: AccountID) async throws -> SentMessageReceipt? {
        try state.withLock { state in
            state.lookupCount += 1
            if !state.lookupErrors.isEmpty { throw state.lookupErrors.removeFirst() }
            return state.receipts[messageIDHeader]
        }
    }
}
