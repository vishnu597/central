import CentralCore
import Foundation

/// Which conversations a list shows.
public enum MailboxScope: Sendable, Hashable {
    /// A specific folder or label.
    case folder(FolderRowID)
    /// A well-known role; `account == nil` is the unified view across accounts.
    case role(FolderRole, account: AccountID?)
    /// Everything except trash and spam.
    case allMail(account: AccountID?)
    /// Archived: everything outside the inbox, trash and spam.
    case archived(account: AccountID?)
    /// Starred (Gmail) or flagged (Outlook) conversations.
    case starredOrFlagged(account: AccountID?)
}

/// Keyset pagination cursor for conversation lists (exclusive).
public struct ConversationCursor: Sendable, Hashable {
    public var lastMessageDate: Date
    public var conversationId: ConversationRowID
    public init(lastMessageDate: Date, conversationId: ConversationRowID) {
        self.lastMessageDate = lastMessageDate
        self.conversationId = conversationId
    }
    public init?(after conversation: Conversation) {
        guard let id = conversation.id else { return nil }
        self.init(lastMessageDate: conversation.lastMessageDate, conversationId: id)
    }
}

public enum CentralStoreError: Error, Equatable, Sendable {
    case accountNotFound(AccountID)
    case messageNotFound(MessageRowID)
    case attachmentNotFound(AttachmentRowID)
    case folderNotFound(FolderRowID)
    case invalidPath(String)
}
