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

extension EmailAddress {
    /// Parses an RFC 5322 address-list header value (already RFC 2047-decoded), e.g.
    /// `"Doe, Jane" <jane@example.com>, bob@example.com, Team: a@x.com, b@x.com;`.
    /// Lenient: malformed entries without an `@` are skipped, never thrown.
    public static func parseList(_ header: String) -> [EmailAddress] {
        var entries: [String] = []
        var current = ""
        var inQuotes = false, angleDepth = 0, commentDepth = 0, escaped = false
        for character in header {
            if escaped { current.append(character); escaped = false; continue }
            switch character {
            case "\\" where inQuotes: escaped = true; current.append(character)
            case "\"" where commentDepth == 0: inQuotes.toggle(); current.append(character)
            case "(" where !inQuotes: commentDepth += 1; current.append(character)
            case ")" where !inQuotes && commentDepth > 0: commentDepth -= 1; current.append(character)
            case "<" where !inQuotes && commentDepth == 0: angleDepth += 1; current.append(character)
            case ">" where !inQuotes && commentDepth == 0: angleDepth = max(0, angleDepth - 1); current.append(character)
            case "," where !inQuotes && angleDepth == 0 && commentDepth == 0,
                 ";" where !inQuotes && angleDepth == 0 && commentDepth == 0:
                entries.append(current); current = ""
            case ":" where !inQuotes && angleDepth == 0 && commentDepth == 0:
                current = "" // group display name ("Team:"); members follow
            default: current.append(character)
            }
        }
        entries.append(current)
        return entries.compactMap(parse)
    }

    /// Parses a single mailbox (`Name <addr>` or a bare `addr`).
    public static func parse(_ mailbox: String) -> EmailAddress? {
        let trimmed = mailbox.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let address = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            guard address.contains("@") else { return nil }
            var name = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
            return EmailAddress(name: name.isEmpty ? nil : name, address: address)
        }
        // Bare address, possibly followed by a "(comment)" display name.
        var address = trimmed, name: String?
        if let open = trimmed.firstIndex(of: "("), let close = trimmed.lastIndex(of: ")"), open < close {
            name = String(trimmed[trimmed.index(after: open)..<close])
            address = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
        }
        guard address.contains("@"), !address.contains(" ") else { return nil }
        return EmailAddress(name: name, address: address)
    }
}
