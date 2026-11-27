import Foundation

/// A strongly typed, string-backed identifier. Encodes as a bare JSON string.
public protocol StringIdentifier: RawRepresentable, Hashable, Codable, Sendable, Comparable,
    CustomStringConvertible, ExpressibleByStringLiteral where RawValue == String {}

extension StringIdentifier {
    public init(_ value: String) { self.init(rawValue: value)! }
    public init(stringLiteral value: String) { self.init(rawValue: value)! }
    public var description: String { rawValue }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A strongly typed, UUID-backed identifier generated on the client.
public protocol UUIDIdentifier: RawRepresentable, Hashable, Codable, Sendable,
    CustomStringConvertible where RawValue == UUID {}

extension UUIDIdentifier {
    public init() { self.init(rawValue: UUID())! }
    public var description: String { rawValue.uuidString }
}

/// Identifies a connected mail account (Gmail or Outlook).
public struct AccountID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Provider conversation/thread identifier (Gmail threadId, Graph conversationId).
public struct ConversationID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Provider label identifier (Gmail label id, Outlook category name).
public struct LabelID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Provider folder identifier (Outlook folder id, Gmail user label used as a folder).
public struct FolderID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Identifies a single queued mailbox operation.
public struct OperationID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

/// Groups the per-conversation operations created by one user gesture (e.g. a bulk archive).
public struct BatchID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

/// Identifies a draft / outgoing message in the outbox.
public struct OutgoingMessageID: UUIDIdentifier {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
}

/// A conversation is only unique within its account.
public struct ConversationKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public var account: AccountID
    public var conversation: ConversationID

    public init(account: AccountID, conversation: ConversationID) {
        self.account = account
        self.conversation = conversation
    }

    public var description: String { "\(account)/\(conversation)" }
}

extension Sequence where Element: Hashable {
    /// Removes duplicates while preserving first-seen order.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
