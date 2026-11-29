import Foundation

/// An address an account can send as: its primary address, or a verified send-as alias
/// (Gmail `users.settings.sendAs`). Providers report them; CentralStore keeps them per
/// account together with any signature the user edited locally.
public struct SendIdentity: Codable, Sendable, Hashable, Identifiable {
    public var accountID: AccountID
    public var address: String
    public var displayName: String
    public var replyTo: String?
    /// The account's own address (as opposed to an alias).
    public var isPrimary: Bool
    /// The provider's default From for new mail.
    public var isDefault: Bool
    /// The provider's signature for this address, as plain text. `nil` when it has none.
    public var providerSignature: String?
    /// The signature edited in Central. Overrides `providerSignature`; an empty string means "no signature".
    public var customSignature: String?

    public init(accountID: AccountID, address: String, displayName: String = "", replyTo: String? = nil,
                isPrimary: Bool = false, isDefault: Bool = false, providerSignature: String? = nil,
                customSignature: String? = nil) {
        self.accountID = accountID
        self.address = address
        self.displayName = displayName
        self.replyTo = replyTo
        self.isPrimary = isPrimary
        self.isDefault = isDefault
        self.providerSignature = providerSignature
        self.customSignature = customSignature
    }

    public var id: String { accountID.rawValue + "|" + address.lowercased() }

    /// The signature to insert into new messages and replies.
    public var signature: String { customSignature ?? providerSignature ?? "" }

    public func matches(_ address: String) -> Bool {
        self.address.caseInsensitiveCompare(address) == .orderedSame
    }
}

extension MailProvider {
    /// Addresses this account can send as. Providers without aliases report none, and
    /// callers fall back to the account's primary address.
    public func sendAsIdentities() async throws -> [SendIdentity] { [] }
}
