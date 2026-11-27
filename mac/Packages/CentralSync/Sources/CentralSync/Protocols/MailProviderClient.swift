import CentralCore
import Foundation

/// Remote mutations and sends, implemented by the Gmail and Outlook provider packages.
///
/// Implementations should throw `MailProviderError` so the engine can pick the right
/// recovery; any other error is classified with `MailProviderError.classify(_:)`.
public protocol MailProviderClient: Sendable {
    /// Apply `action` to every conversation in `conversations` (all in `account`).
    /// Gmail: threads.modify / batchModify; Graph: message PATCH/move in a JSON batch.
    /// Should be all-or-nothing where possible; on item-specific errors the engine
    /// re-issues the items one at a time to isolate the failure.
    func perform(_ action: MailboxAction, on conversations: [ConversationID], account: AccountID) async throws

    /// Send `message`, using `message.messageIDHeader` as the RFC 5322 Message-ID (and
    /// as the provider idempotency key where one exists).
    func send(_ message: OutgoingMessage) async throws -> SentMessageReceipt

    /// Look up an already-sent message by its Message-ID header
    /// (Gmail: `rfc822msgid:` search in SENT; Graph: `internetMessageId eq '…'`).
    /// Used to make sends idempotent after crashes and ambiguous failures.
    func findSentMessage(messageIDHeader: String, account: AccountID) async throws -> SentMessageReceipt?
}
