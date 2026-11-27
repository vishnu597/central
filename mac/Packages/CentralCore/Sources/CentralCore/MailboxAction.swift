import Foundation

/// A mailbox mutation. Every action is *absolute* (set read = true, move to X) rather
/// than a toggle, which makes re-sending after a crash or ambiguous failure safe and
/// lets later actions supersede earlier ones (coalescing).
public enum MailboxAction: Hashable, Codable, Sendable, CustomStringConvertible {
    case setRead(Bool)
    case setStarred(Bool)
    case move(MailboxLocation)
    case addLabel(LabelID)
    case removeLabel(LabelID)
    case deletePermanently

    // Convenience spellings matching user-facing verbs.
    public static let markRead = MailboxAction.setRead(true)
    public static let markUnread = MailboxAction.setRead(false)
    public static let star = MailboxAction.setStarred(true)
    public static let unstar = MailboxAction.setStarred(false)
    public static let archive = MailboxAction.move(.archive)
    public static let trash = MailboxAction.move(.trash)
    public static let moveToInbox = MailboxAction.move(.inbox)
    public static func restore(to location: MailboxLocation = .inbox) -> MailboxAction { .move(location) }

    /// The independent piece of state an action writes. Two actions on the same
    /// conversation and dimension can be coalesced: the later one wins.
    public enum Dimension: Hashable, Sendable {
        case read
        case starred
        case location
        case label(LabelID)
        case existence

        public var isCoalescable: Bool { self != .existence }
    }

    public var dimension: Dimension {
        switch self {
        case .setRead: .read
        case .setStarred: .starred
        case .move: .location
        case .addLabel(let id), .removeLabel(let id): .label(id)
        case .deletePermanently: .existence
        }
    }

    /// Pure application of the action to a state. `nil` means "the conversation no longer exists".
    public func applied(to state: ConversationState?) -> ConversationState? {
        guard var state else { return nil }
        switch self {
        case .setRead(let value): state.isRead = value
        case .setStarred(let value): state.isStarred = value
        case .move(let location): state.location = location
        case .addLabel(let id): state.labels.insert(id)
        case .removeLabel(let id): state.labels.remove(id)
        case .deletePermanently: return nil
        }
        return state
    }

    /// The action that restores `prior` in this action's dimension, or `nil` when the
    /// action has no inverse (permanent delete) or nothing would change.
    public func inverse(restoring prior: ConversationState?) -> MailboxAction? {
        guard let prior else { return nil }
        let inverse: MailboxAction? = switch self {
        case .setRead: .setRead(prior.isRead)
        case .setStarred: .setStarred(prior.isStarred)
        case .move: .move(prior.location)
        case .addLabel(let id): prior.labels.contains(id) ? nil : .removeLabel(id)
        case .removeLabel(let id): prior.labels.contains(id) ? .addLabel(id) : nil
        case .deletePermanently: nil
        }
        guard let inverse, inverse != self else { return nil }
        return inverse
    }

    /// Whether the undo stack can always revert this action (permanent delete is only
    /// revertible while it is still inside its grace window).
    public var hasInverse: Bool { self != .deletePermanently }

    public var description: String {
        switch self {
        case .setRead(true): "markRead"
        case .setRead(false): "markUnread"
        case .setStarred(true): "star"
        case .setStarred(false): "unstar"
        case .move(let location): "move(\(location))"
        case .addLabel(let id): "addLabel(\(id))"
        case .removeLabel(let id): "removeLabel(\(id))"
        case .deletePermanently: "deletePermanently"
        }
    }

    /// Human-readable verb for undo toasts / menus ("Undo Archive").
    public var displayName: String {
        switch self {
        case .setRead(true): "Mark as Read"
        case .setRead(false): "Mark as Unread"
        case .setStarred(true): "Star"
        case .setStarred(false): "Unstar"
        case .move(.archive): "Archive"
        case .move(.trash): "Move to Trash"
        case .move(.inbox): "Move to Inbox"
        case .move(.spam): "Mark as Spam"
        case .move(.folder): "Move"
        case .addLabel: "Add Label"
        case .removeLabel: "Remove Label"
        case .deletePermanently: "Delete"
        }
    }
}
