import CentralCore
import Foundation

/// `MailProviderClient` over the shared `MailProvider` boundary: routes each queue/outbox
/// call to the provider registered for the operation's account.
///
/// An account with no registered provider (signed out, or not yet restored at launch)
/// reports `authenticationRequired`, which suspends just that account's work until
/// `SyncEngine.credentialsRestored(for:)`; nothing is dropped.
public actor MailProviderRouter: MailProviderClient {
    private var providers: [AccountID: any MailProvider] = [:]

    public init(_ providers: [any MailProvider] = []) {
        for provider in providers { self.providers[provider.accountID] = provider }
    }

    public func register(_ provider: any MailProvider) { providers[provider.accountID] = provider }
    public func remove(account: AccountID) { providers[account] = nil }
    public func provider(for account: AccountID) -> (any MailProvider)? { providers[account] }
    public var accounts: [AccountID] { Array(providers.keys) }

    private func required(_ account: AccountID) throws -> any MailProvider {
        guard let provider = providers[account] else { throw MailProviderError.authenticationRequired }
        return provider
    }

    public func perform(_ action: MailboxAction, on conversations: [ConversationID], account: AccountID) async throws {
        try await required(account).apply(action, to: conversations)
    }

    public func send(_ message: OutgoingMessage) async throws -> SentMessageReceipt {
        try await required(message.accountID).send(message.sendRequest)
    }

    public func findSentMessage(messageIDHeader: String, account: AccountID) async throws -> SentMessageReceipt? {
        try await required(account).findSentMessage(messageIDHeader: messageIDHeader)
    }

    public func saveDraft(_ message: OutgoingMessage, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef {
        try await required(message.accountID).saveDraft(message.draftRequest, replacing: existing)
    }

    public func deleteDraft(_ draftID: String, account: AccountID) async throws {
        try await required(account).deleteDraft(draftID)
    }

    public func findDraft(messageIDHeader: String, account: AccountID) async throws -> RemoteDraftRef? {
        try await required(account).findDraft(messageIDHeader: messageIDHeader)
    }
}
