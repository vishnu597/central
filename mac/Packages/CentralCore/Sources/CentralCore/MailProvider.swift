import Foundation

/// The one integration boundary every mail service implements (CentralGmail,
/// CentralOutlook). Everything above it — store, operation queue, outbox, UI — is
/// provider-neutral.
///
/// Implementations are value types or actors; every call may hit the network. Throw
/// `MailProviderError` (or let `MailProviderError.classify(_:)` map the error) so callers
/// can pick a recovery.
public protocol MailProvider: Sendable {
    var kind: ProviderKind { get }
    var accountID: AccountID { get }

    /// The signed-in user's address, used to create the local `Account`.
    func accountProfile() async throws -> ProviderAccountProfile

    /// Addresses the account can send as (primary + verified aliases), with the provider's
    /// signatures. Defaults to none; callers then use the primary address.
    func sendAsIdentities() async throws -> [SendIdentity]

    /// Labels (Gmail) or folders (Outlook), system ones included.
    func folders() async throws -> [RemoteFolder]

    /// Progressive sync. With no cursors: snapshot the newest inbox page first (`.initial`),
    /// then backfill older history (`.backfill`), then catch up (`.incremental`). With
    /// saved cursors: resume or catch up from them. Each event must be durably applied
    /// before `receive` returns.
    func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws

    /// Full message (body included), for messages synced metadata-only.
    func message(providerMessageID: String) async throws -> RemoteMessage

    /// Apply a mailbox mutation to whole conversations (all in this account).
    func apply(_ action: MailboxAction, to conversations: [ConversationID]) async throws

    /// Send. `request.messageIDHeader` is the idempotency key.
    func send(_ request: SendRequest) async throws -> SentMessageReceipt

    /// Look up an already-sent message by Message-ID header, to make sends idempotent after
    /// crashes and ambiguous failures. `nil` is not proof that it was not sent.
    func findSentMessage(messageIDHeader: String) async throws -> SentMessageReceipt?

    /// Attachment bytes.
    func attachment(providerMessageID: String, providerAttachmentID: String) async throws -> Data

    // MARK: Server drafts (see `Drafts.swift` for the contract and the unsupported defaults)

    /// Create (`existing == nil`) or replace a server draft. Returns its new reference/version.
    func saveDraft(_ request: SendRequest, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef
    /// Delete a server draft. `notFound` means it's already gone.
    func deleteDraft(_ draftID: String) async throws
    /// Every draft on the server (ids and versions only).
    func drafts() async throws -> [RemoteDraftRef]
    /// One draft with its content.
    func draft(id: String) async throws -> RemoteDraft
    /// The draft created with this header, to recover from an ambiguous create. `nil` is not proof.
    func findDraft(messageIDHeader: String) async throws -> RemoteDraftRef?
}

/// Supplies OAuth access tokens. Implemented by CentralAuth's `OAuthClient`.
/// A rejected token is passed back so concurrent HTTP 401s share a single refresh.
public protocol AccessTokenProvider: Sendable {
    func accessToken(for accountID: AccountID) async throws -> String
    func refreshAccessToken(for accountID: AccountID, rejectedToken: String) async throws -> String
}
