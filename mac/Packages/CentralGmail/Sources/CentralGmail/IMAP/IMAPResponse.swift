import Foundation

/// The completion status of a tagged IMAP response (RFC 9051 §7.1).
public enum IMAPStatus: String, Sendable, Equatable {
    case ok = "OK", no = "NO", bad = "BAD"
}

/// The untagged server responses the IDLE watcher cares about. Everything else is
/// carried as `.other` so the session can skip it.
public enum IMAPUntagged: Sendable, Equatable {
    /// `* <n> EXISTS`: the mailbox now holds `n` messages (new mail).
    case exists(Int)
    /// `* <n> EXPUNGE`: message `n` was removed.
    case expunge(Int)
    /// `* <n> RECENT`.
    case recent(Int)
    /// `* <n> FETCH (...)`: flags (read, starred, labels) changed on message `n`.
    case fetch(Int)
    /// `* OK/NO/BAD/PREAUTH ...` status responses (greeting, warnings).
    case condition(String, text: String)
    /// `* BYE ...`: the server is closing the connection.
    case bye(String)
    case other(String)

    /// Whether this response means the selected mailbox changed and a sync is worth running.
    public var isMailboxChange: Bool {
        switch self {
        case .exists, .expunge, .recent, .fetch: true
        default: false
        }
    }
}

/// One line from the server.
public enum IMAPResponse: Sendable, Equatable {
    /// `+ <text>`: a command continuation request (IDLE's "+ idling", an XOAUTH2 error challenge).
    case continuation(String)
    case tagged(tag: String, status: IMAPStatus?, text: String)
    case untagged(IMAPUntagged)

    /// Parses one CRLF-stripped response line. Never throws: unknown shapes become `.other`
    /// or a tagged response with a `nil` status.
    public static func parse(_ line: String) -> IMAPResponse {
        if line == "+" { return .continuation("") }
        if line.hasPrefix("+ ") { return .continuation(String(line.dropFirst(2))) }
        if line.hasPrefix("* ") {
            let rest = line.dropFirst(2)
            let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard let first = parts.first else { return .untagged(.other(String(rest))) }
            if let number = Int(first), parts.count >= 2 {
                switch parts[1].uppercased() {
                case "EXISTS": return .untagged(.exists(number))
                case "EXPUNGE": return .untagged(.expunge(number))
                case "RECENT": return .untagged(.recent(number))
                case "FETCH": return .untagged(.fetch(number))
                default: return .untagged(.other(String(rest)))
                }
            }
            let keyword = first.uppercased()
            let text = parts.count > 1 ? parts[1...].joined(separator: " ") : ""
            switch keyword {
            case "BYE": return .untagged(.bye(text))
            case "OK", "NO", "BAD", "PREAUTH": return .untagged(.condition(keyword, text: text))
            default: return .untagged(.other(String(rest)))
            }
        }
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let tag = parts.first else { return .untagged(.other(line)) }
        let status = parts.count > 1 ? IMAPStatus(rawValue: parts[1].uppercased()) : nil
        let text = parts.count > 2 ? String(parts[2]) : ""
        return .tagged(tag: String(tag), status: status, text: text)
    }
}

/// Gmail's SASL XOAUTH2 error challenge: a base64 JSON object such as
/// `{"status":"400","schemes":"Bearer","scope":"https://mail.google.com/"}`.
public struct XOAuth2Failure: Sendable, Equatable, Decodable {
    public let status: String?
    public let schemes: String?
    public let scope: String?

    public init(status: String?, schemes: String? = nil, scope: String? = nil) {
        self.status = status
        self.schemes = schemes
        self.scope = scope
    }

    /// Decodes the text of a `+ <base64>` challenge; `nil` if it isn't one.
    public static func decode(challenge: String) -> XOAuth2Failure? {
        guard let data = Data(base64Encoded: challenge.trimmingCharacters(in: .whitespaces)) else { return nil }
        return try? JSONDecoder().decode(XOAuth2Failure.self, from: data)
    }
}

/// The SASL XOAUTH2 initial response for `AUTHENTICATE XOAUTH2` (base64).
public enum XOAuth2 {
    public static func initialResponse(email: String, accessToken: String) -> String {
        Data("user=\(email)\u{01}auth=Bearer \(accessToken)\u{01}\u{01}".utf8).base64EncodedString()
    }
}
