import Foundation

public enum FolderKind: String, Codable, Sendable, Hashable {
    /// Gmail label: a message can carry many.
    case label
    /// Outlook mail folder: a message lives in exactly one.
    case folder
}

/// Well-known mailbox roles shared by Gmail system labels and Outlook well-known folders.
public enum FolderRole: String, Codable, Sendable, Hashable, CaseIterable {
    case inbox, sent, drafts, trash, spam, archive, starred, important, allMail
}

/// A label or folder as the provider describes it.
public struct RemoteFolder: Sendable, Hashable {
    /// Gmail label id (e.g. `INBOX`, `Label_12`) or Graph folder id.
    public var providerId: String
    public var name: String
    public var kind: FolderKind
    public var role: FolderRole?
    public var isSystem: Bool
    public var parentProviderId: String?

    public init(providerId: String, name: String, kind: FolderKind, role: FolderRole? = nil,
                isSystem: Bool = false, parentProviderId: String? = nil) {
        self.providerId = providerId
        self.name = name
        self.kind = kind
        self.role = role
        self.isSystem = isSystem
        self.parentProviderId = parentProviderId
    }
}

/// A partial update of message flags; `nil` leaves a flag unchanged.
public struct FlagChange: Sendable, Hashable {
    public var read: Bool?
    public var starred: Bool?
    public var flagged: Bool?
    public init(read: Bool? = nil, starred: Bool? = nil, flagged: Bool? = nil) {
        self.read = read
        self.starred = starred
        self.flagged = flagged
    }
}
