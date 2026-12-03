import Foundation

/// A draft as it exists on the provider: enough to update, delete or recognise it later.
///
/// | Field | Gmail | Microsoft Graph |
/// | --- | --- | --- |
/// | `draftID` | `users.drafts` id (`r-…`) | message id (stable while it stays a draft) |
/// | `messageID` | id of the draft's current message (changes on every update) | same as `draftID` |
/// | `version` | the current message id | `changeKey` |
///
/// `version` changes whenever the draft is edited anywhere, which is how Central notices a
/// draft that was changed on another device.
public struct RemoteDraftRef: Hashable, Codable, Sendable {
    public var draftID: String
    public var messageID: String
    public var conversationID: ConversationID?
    public var version: String
    /// The draft's Message-ID / correlation header when the provider returned it.
    public var messageIDHeader: String?
    public var updatedAt: Date?

    public init(draftID: String, messageID: String, conversationID: ConversationID? = nil, version: String,
                messageIDHeader: String? = nil, updatedAt: Date? = nil) {
        self.draftID = draftID
        self.messageID = messageID
        self.conversationID = conversationID
        self.version = version
        self.messageIDHeader = messageIDHeader
        self.updatedAt = updatedAt
    }
}

/// A server draft with its content, for resuming a draft that was created or changed elsewhere.
public struct RemoteDraft: Hashable, Sendable {
    public var ref: RemoteDraftRef
    public var message: RemoteMessage

    public init(ref: RemoteDraftRef, message: RemoteMessage) {
        self.ref = ref
        self.message = message
    }
}

/// Server-side draft operations. Part of `MailProvider`; the defaults below report the
/// operation as unsupported, which the outbox treats as "keep the draft on this Mac only".
///
/// Contract for implementations:
/// - `saveDraft(_:replacing:)` creates a draft when `existing` is `nil`, otherwise replaces the
///   whole draft (recipients, subject, body, attachments) in place. It returns the draft's
///   new `version`. It throws `MailProviderError.notFound` if `existing` no longer exists.
/// - `request.messageIDHeader` is the draft's own header (never the send idempotency key):
///   Gmail puts it in the MIME `Message-ID`, Graph in the correlation header. It's what
///   `findDraft(messageIDHeader:)` searches for after an ambiguous create.
/// - `deleteDraft` throws `notFound` for a draft that is already gone; callers treat that as success.
/// - `drafts()` lists every draft (all pages).
extension MailProvider {
    public func saveDraft(_ request: SendRequest, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef {
        throw MailProviderError.permanent("Server drafts aren't supported for this account")
    }

    public func deleteDraft(_ draftID: String) async throws {
        throw MailProviderError.permanent("Server drafts aren't supported for this account")
    }

    public func drafts() async throws -> [RemoteDraftRef] { [] }

    public func draft(id: String) async throws -> RemoteDraft { throw MailProviderError.notFound }

    public func findDraft(messageIDHeader: String) async throws -> RemoteDraftRef? { nil }
}
