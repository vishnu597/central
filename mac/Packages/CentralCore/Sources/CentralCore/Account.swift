import Foundation

/// Which mail service an account talks to.
public enum ProviderKind: String, Codable, Sendable, Hashable, CaseIterable {
    case gmail
    case outlook

    public var displayName: String {
        switch self {
        case .gmail: "Gmail"
        case .outlook: "Outlook"
        }
    }
}

/// A connected mail account. Persisted by CentralStore; credentials live in the Keychain
/// (CentralAuth), keyed by `id`.
public struct Account: Codable, Sendable, Hashable, Identifiable {
    public var id: AccountID
    public var provider: ProviderKind
    public var emailAddress: String
    public var displayName: String
    /// What to call the account in the interface: its name, or its address when
    /// the provider gave no name (Gmail's profile has none).
    public var title: String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? emailAddress : name
    }
    /// Additional addresses that count as "me" (send-as aliases). Used for reply status.
    public var aliases: [String]
    public var createdAt: Date
    /// Position in the sidebar; also picks the account's tint in the unified inbox.
    public var sortOrder: Int

    public init(
        id: AccountID = AccountID(UUID().uuidString),
        provider: ProviderKind,
        emailAddress: String,
        displayName: String = "",
        aliases: [String] = [],
        createdAt: Date = Date(),
        sortOrder: Int = 0
    ) {
        self.id = id
        self.provider = provider
        self.emailAddress = emailAddress
        self.displayName = displayName
        self.aliases = aliases
        self.createdAt = createdAt
        self.sortOrder = sortOrder
    }

    /// Lower-cased set of addresses that identify the account owner.
    public var ownAddresses: Set<String> {
        Set(([emailAddress] + aliases).map { $0.lowercased() })
    }
}

/// What a provider reports about the signed-in user right after authentication.
public struct ProviderAccountProfile: Sendable, Hashable {
    public var emailAddress: String
    public var displayName: String?
    public var aliases: [String]

    public init(emailAddress: String, displayName: String? = nil, aliases: [String] = []) {
        self.emailAddress = emailAddress
        self.displayName = displayName
        self.aliases = aliases
    }
}
