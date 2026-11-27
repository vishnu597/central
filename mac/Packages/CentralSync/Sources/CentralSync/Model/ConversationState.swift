import Foundation

/// Where a conversation lives. Provider adapters map this onto Gmail system labels
/// (INBOX / TRASH / SPAM, archive = no INBOX) or Outlook well-known folders.
public enum MailboxLocation: Hashable, Codable, Sendable, CustomStringConvertible {
    case inbox
    case archive
    case trash
    case spam
    case folder(FolderID)

    public var description: String {
        switch self {
        case .inbox: "inbox"
        case .archive: "archive"
        case .trash: "trash"
        case .spam: "spam"
        case .folder(let id): "folder(\(id))"
        }
    }
}

/// The slice of conversation state that mailbox operations mutate.
///
/// The sync engine reasons about this value only; the local store owns the full
/// conversation/message model and maps these fields onto it.
public struct ConversationState: Hashable, Codable, Sendable {
    public var isRead: Bool
    public var isStarred: Bool
    public var location: MailboxLocation
    public var labels: Set<LabelID>

    public init(
        isRead: Bool = false,
        isStarred: Bool = false,
        location: MailboxLocation = .inbox,
        labels: Set<LabelID> = []
    ) {
        self.isRead = isRead
        self.isStarred = isStarred
        self.location = location
        self.labels = labels
    }
}
