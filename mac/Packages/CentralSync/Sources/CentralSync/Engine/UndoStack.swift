import CentralCore
import Foundation

public struct UndoEntry: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case mailbox(MailboxUndoRecord)
        case send(OutgoingMessageID)
    }

    public let id: UUID
    public let kind: Kind
    public let title: String
    public let createdAt: Date

    public init(id: UUID = UUID(), kind: Kind, title: String, createdAt: Date) {
        self.id = id
        self.kind = kind
        self.title = title
        self.createdAt = createdAt
    }
}

/// Bounded LIFO of undoable gestures. In-memory by design: undo history doesn't
/// survive relaunch (operations themselves do).
public struct UndoStack: Sendable {
    public private(set) var entries: [UndoEntry] = []
    public let maxDepth: Int

    public init(maxDepth: Int = 50) {
        self.maxDepth = max(1, maxDepth)
    }

    public mutating func push(_ entry: UndoEntry) {
        entries.append(entry)
        if entries.count > maxDepth { entries.removeFirst(entries.count - maxDepth) }
    }

    public mutating func popLast() -> UndoEntry? { entries.popLast() }

    public var last: UndoEntry? { entries.last }

    public var isEmpty: Bool { entries.isEmpty }

    public mutating func remove(id: UUID) -> UndoEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: index)
    }
}

public enum UndoResult: Sendable, Hashable {
    case mailbox(MailboxUndoOutcome)
    /// The message is back in `draft`; reopen the composer with it.
    case sendCancelled(OutgoingMessage)
    case sendTooLate(OutgoingStatus)
}
