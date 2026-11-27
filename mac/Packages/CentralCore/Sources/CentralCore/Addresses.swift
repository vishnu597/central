import Foundation

/// A mailbox address with an optional display name. Encodes as `{"name", "address"}`,
/// which is also Microsoft Graph's `emailAddress` shape.
public struct EmailAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    public var name: String?
    public var address: String

    public init(name: String? = nil, address: String) {
        self.name = name
        self.address = address
    }

    public init(_ address: String, name: String? = nil) {
        self.init(name: name, address: address)
    }

    public init(address: String, name: String?) {
        self.init(name: name, address: address)
    }

    public var domain: String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let domain = address[address.index(after: at)...]
        return domain.isEmpty ? nil : String(domain)
    }

    public var description: String {
        if let name, !name.isEmpty { return "\(name) <\(address)>" }
        return address
    }
}

/// A raw RFC 5322 header as delivered by the provider.
public struct MessageHeader: Codable, Sendable, Hashable {
    public var name: String
    public var value: String
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}
