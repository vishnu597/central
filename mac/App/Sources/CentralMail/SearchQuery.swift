import Foundation

/// A structured search filter, shown in the search field as a chip.
public struct SearchToken: Hashable, Sendable, Identifiable {
    public enum Key: String, Sendable, CaseIterable {
        case from, to, subject, has, `is`, before, after, `in`, account, label
    }

    public var key: Key
    public var value: String
    public var id: String { "\(key.rawValue):\(value.lowercased())" }

    public init(key: Key, value: String) {
        self.key = key
        self.value = value
    }

    /// Filters offered as suggestions under an empty search field.
    public static let suggestions: [String] = [
        "from:", "to:", "has:attachment", "is:unread", "is:starred", "is:unreplied", "before:", "after:", "in:", "account:",
    ]
}

/// A parsed query: deterministic metadata filters plus free text.
/// `from:alex has:attachment budget` → [from:alex, has:attachment] + "budget".
public struct SearchQuery: Hashable, Sendable {
    public var tokens: [SearchToken]
    public var text: String

    public init(tokens: [SearchToken] = [], text: String = "") {
        self.tokens = tokens
        self.text = text
    }

    public var isEmpty: Bool { tokens.isEmpty && text.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Splits raw input into complete tokens and the remaining text.
    /// A token is complete once followed by whitespace, so typing `from:al`
    /// keeps the text editable until the user presses space.
    public static func extractTokens(from raw: String, requireTrailingSpace: Bool = true) -> (tokens: [SearchToken], remainder: String) {
        var tokens: [SearchToken] = []
        var remainder: [String] = []
        let words = tokenize(raw)
        for (index, word) in words.enumerated() {
            let isLast = index == words.count - 1
            let complete = !isLast || !requireTrailingSpace || raw.last?.isWhitespace == true
            if complete, let token = parseToken(word) {
                tokens.append(token)
            } else {
                remainder.append(word)
            }
        }
        var rest = remainder.joined(separator: " ")
        if raw.last?.isWhitespace == true, !rest.isEmpty { rest += " " }
        return (tokens, rest)
    }

    public static func parse(_ raw: String) -> SearchQuery {
        let (tokens, rest) = extractTokens(from: raw, requireTrailingSpace: false)
        return SearchQuery(tokens: tokens, text: rest.trimmingCharacters(in: .whitespaces))
    }

    static func parseToken(_ word: String) -> SearchToken? {
        guard let colon = word.firstIndex(of: ":") else { return nil }
        let keyText = word[..<colon].lowercased()
        var value = String(word[word.index(after: colon)...])
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
        guard let key = SearchToken.Key(rawValue: keyText), !value.isEmpty else { return nil }
        return SearchToken(key: key, value: value)
    }

    /// Whitespace split that keeps `"quoted phrases"` together.
    static func tokenize(_ raw: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" { inQuotes.toggle(); current.append(ch); continue }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { words.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Resolves `before:`/`after:` values: ISO dates (2025-03-01, 2025/03/01)
    /// or relative spans (7d, 2w, 3m, 1y).
    public static func date(from value: String, now: Date = .now) -> Date? {
        let v = value.lowercased()
        if let unit = v.last, let n = Int(v.dropLast()) {
            let cal = Calendar(identifier: .gregorian)
            switch unit {
            case "d": return cal.date(byAdding: .day, value: -n, to: now)
            case "w": return cal.date(byAdding: .day, value: -7 * n, to: now)
            case "m": return cal.date(byAdding: .month, value: -n, to: now)
            case "y": return cal.date(byAdding: .year, value: -n, to: now)
            default: break
            }
        }
        let normalized = v.replacingOccurrences(of: "/", with: "-")
        let parts = normalized.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]; comps.month = parts[1]; comps.day = parts[2]
        return Calendar(identifier: .gregorian).date(from: comps)
    }
}

/// Everything the matcher needs to know about a conversation beyond its summary.
public struct SearchContext: Sendable {
    public var accountEmail: String
    public var accountName: String
    public var mailboxNames: [String: String]
    public var recipients: [Person]
    /// Lowercased full text: subject, snippet, participants and body.
    /// Built once at index time so a keystroke never re-lowercases the corpus.
    public var haystack: String

    public init(accountEmail: String, accountName: String, mailboxNames: [String: String], recipients: [Person], haystack: String) {
        self.accountEmail = accountEmail
        self.accountName = accountName
        self.mailboxNames = mailboxNames
        self.recipients = recipients
        self.haystack = haystack
    }

    public static func haystack(for c: ConversationSummary, body: String) -> String {
        ([c.subject, c.snippet, body] + c.participants.flatMap { [$0.name, $0.email] })
            .joined(separator: " \u{1F} ").lowercased()
    }
}

public extension SearchQuery {
    func matches(_ c: ConversationSummary, context: SearchContext, now: Date = .now) -> Bool {
        for token in tokens {
            let v = token.value.lowercased()
            switch token.key {
            case .from:
                guard c.participants.contains(where: { $0.name.lowercased().contains(v) || $0.email.lowercased().contains(v) }) else { return false }
            case .to:
                guard context.recipients.contains(where: { $0.name.lowercased().contains(v) || $0.email.lowercased().contains(v) }) else { return false }
            case .subject:
                guard c.subject.lowercased().contains(v) else { return false }
            case .has:
                if v.hasPrefix("attach") { guard c.hasAttachments else { return false } }
                else if v == "star" || v == "starred" { guard c.isStarred else { return false } }
            case .is:
                switch v {
                case "unread": guard c.isUnread else { return false }
                case "read": guard !c.isUnread else { return false }
                case "starred", "flagged": guard c.isStarred else { return false }
                case "replied": guard c.userReplied else { return false }
                case "unreplied", "unanswered": guard !c.userReplied else { return false }
                default: break
                }
            case .before:
                guard let d = SearchQuery.date(from: v, now: now), c.date < d else { return false }
            case .after:
                guard let d = SearchQuery.date(from: v, now: now), c.date >= d else { return false }
            case .in, .label:
                let names = c.mailboxIDs.compactMap { context.mailboxNames[$0]?.lowercased() }
                guard names.contains(where: { $0.contains(v) }) || c.mailboxIDs.contains(v) else { return false }
            case .account:
                guard context.accountEmail.lowercased().contains(v) || context.accountName.lowercased().contains(v) else { return false }
            }
        }
        let words = text.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return true }
        return words.allSatisfy { context.haystack.contains($0) }
    }
}
