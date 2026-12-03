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

    // MARK: Server drafts

    /// Create (`existing == nil`) or replace the server draft for `message`, uploading
    /// `message.draftRequest` (its latest content under its draft header).
    func saveDraft(_ message: OutgoingMessage, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef
    /// Delete a server draft; `notFound` means it's already gone.
    func deleteDraft(_ draftID: String, account: AccountID) async throws
    /// The draft created with `messageIDHeader` (a draft header), after an ambiguous create.
    func findDraft(messageIDHeader: String, account: AccountID) async throws -> RemoteDraftRef?
}

extension MailProviderClient {
    public func saveDraft(_ message: OutgoingMessage, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef {
        throw MailProviderError.permanent("Server drafts aren't supported for this account")
    }
    public func deleteDraft(_ draftID: String, account: AccountID) async throws {
        throw MailProviderError.permanent("Server drafts aren't supported for this account")
    }
    public func findDraft(messageIDHeader: String, account: AccountID) async throws -> RemoteDraftRef? { nil }
}
