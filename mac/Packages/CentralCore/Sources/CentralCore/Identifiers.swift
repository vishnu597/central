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
/// Unique only within its account; pair it with an `AccountID` as a `ConversationKey`.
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

extension ConversationKey: Comparable {
    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.account, lhs.conversation) < (rhs.account, rhs.conversation)
    }
}
