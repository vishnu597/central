import CentralCore
import Foundation

/// Address/text fields addressable with `field:value`.
public enum SearchField: String, Sendable, Hashable, CaseIterable {
    case from, to, cc, bcc, subject, filename
}

public enum MessageStatus: String, Sendable, Hashable {
    case unread, read, starred, flagged
    /// Conversation has inbound mail and the user hasn't sent anything after the latest
    /// inbound message (its last non-draft message isn't from the user or an alias).
    case unreplied
    /// Conversation has inbound mail and the user sent a message after the latest one.
    case replied
}

public struct RelativeAge: Sendable, Hashable {
    public enum Unit: String, Sendable, Hashable { case hour = "h", day = "d", week = "w", month = "m", year = "y" }
    public var value: Int
    public var unit: Unit

    public init(value: Int, unit: Unit) {
        self.value = value
        self.unit = unit
    }

    func date(before now: Date, calendar: Calendar) -> Date {
        let component: Calendar.Component = switch unit {
        case .hour: .hour
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
        return calendar.date(byAdding: component, value: -value, to: now) ?? now
    }
}

public enum SearchTerm: Sendable, Hashable {
    /// Free text matched against every indexed column.
    case text(String, phrase: Bool, prefix: Bool)
    case field(SearchField, String, phrase: Bool, prefix: Bool)
    case hasAttachment
    case status(MessageStatus)
    /// Messages strictly before the date (`before:`).
    case before(Date)
    /// Messages on or after the date (`after:`).
    case after(Date)
    case olderThan(RelativeAge)
    case newerThan(RelativeAge)
    /// `in:` — a role (`inbox`, `sent`, `trash`, `anywhere`, ...) or a folder/label name.
    case location(String)
    /// `label:` — a folder/label name.
    case label(String)
    /// `account:` — account email, display name or id.
    case account(String)

    var isFreeText: Bool {
        if case .text = self { return true }
        return false
    }
}

public indirect enum SearchNode: Sendable, Hashable {
    case term(SearchTerm)
    case and([SearchNode])
    case or([SearchNode])
    case not(SearchNode)

    /// The node with free-text terms removed (structured filters only), or nil if nothing remains.
    func removingFreeText() -> SearchNode? {
        switch self {
        case .term(let t): return t.isFreeText ? nil : self
        case .not(let n): return n.removingFreeText().map { .not($0) }
        case .and(let ns):
            let kept = ns.compactMap { $0.removingFreeText() }
            return kept.isEmpty ? nil : (kept.count == 1 ? kept[0] : .and(kept))
        case .or(let ns):
            // An OR with any free-text branch can't be expressed as a structured filter: drop it.
            let kept = ns.compactMap { $0.removingFreeText() }
            return kept.count == ns.count ? .or(kept) : nil
        }
    }

    func positiveTerms() -> [SearchTerm] {
        switch self {
        case .term(let t): return [t]
        case .not: return []
        case .and(let ns), .or(let ns): return ns.flatMap { $0.positiveTerms() }
        }
    }
}

/// A parsed Gmail-style query. Precedence follows Gmail: `OR` binds tighter than the
/// implicit AND between terms, so `a b OR c` means `a AND (b OR c)`.
public struct SearchQuery: Sendable, Hashable {
    public var raw: String
    public var root: SearchNode

    public var isEmpty: Bool {
        if case .and(let ns) = root { return ns.isEmpty }
        return false
    }

    /// Positive free-text words/phrases, joined — the input for a semantic candidate provider.
    public var freeText: String {
        root.positiveTerms().compactMap { term -> String? in
            if case .text(let s, _, _) = term { return s }
            return nil
        }.joined(separator: " ")
    }

    /// Structured filters only (from:, is:, dates, labels ...), used to constrain semantic candidates.
    public var structuredFilters: SearchNode? { root.removingFreeText() }
}

public enum PrefixMatching: Sendable, Hashable {
    /// Exact tokens only.
    case none
    /// The final unquoted word gets prefix matching when the input does not end in
    /// whitespace — results while the user is typing (`budg` → budget).
    case lastTerm
    /// Every unquoted word is a prefix.
    case allTerms
}

// MARK: - Parser

public struct SearchQueryParser: Sendable {
    public var prefixMatching: PrefixMatching
    public var calendar: Calendar

    public init(prefixMatching: PrefixMatching = .lastTerm, calendar: Calendar = .current) {
        self.prefixMatching = prefixMatching
        self.calendar = calendar
    }

    public func parse(_ input: String) -> SearchQuery {
        var lexer = Lexer(input: input)
        let tokens = lexer.tokenize()
        var parser = Parser(tokens: tokens, owner: self)
        let nodes = parser.parseSequence(field: nil, closing: false)
        let root: SearchNode = nodes.count == 1 ? nodes[0] : .and(nodes)
        return SearchQuery(raw: input, root: root)
    }

    // MARK: Lexer

    enum Token: Equatable {
        case lparen, rparen, not, or
        case word(field: String?, value: String, quoted: Bool, atEnd: Bool)
        /// `field:(` — a grouped field value like `from:(alex OR sam)`.
        case fieldGroup(String)
    }

    struct Lexer {
        let chars: [Character]
        var i = 0
        init(input: String) { chars = Array(input) }

        mutating func tokenize() -> [Token] {
            var tokens: [Token] = []
            while i < chars.count {
                let c = chars[i]
                if c.isWhitespace { i += 1; continue }
                if c == "(" { tokens.append(.lparen); i += 1; continue }
                if c == ")" { tokens.append(.rparen); i += 1; continue }
                if c == "-", i + 1 < chars.count, !chars[i + 1].isWhitespace, isTokenStart(at: i) {
                    tokens.append(.not); i += 1; continue
                }
                if c == "\"" {
                    let value = readQuoted()
                    tokens.append(.word(field: nil, value: value, quoted: true, atEnd: false))
                    continue
                }
                // Bare word, possibly `field:value`.
                let start = i
                while i < chars.count, !chars[i].isWhitespace, chars[i] != "(", chars[i] != ")", chars[i] != "\"" {
                    if chars[i] == ":" { break }
                    i += 1
                }
                let head = String(chars[start ..< i])
                if i < chars.count, chars[i] == ":", SearchQueryParser.knownOperators.contains(head.lowercased()) {
                    i += 1 // consume ':'
                    let field = head.lowercased()
                    if i < chars.count, chars[i] == "\"" {
                        let value = readQuoted()
                        tokens.append(.word(field: field, value: value, quoted: true, atEnd: false))
                    } else if i < chars.count, chars[i] == "(" {
                        i += 1
                        tokens.append(.fieldGroup(field))
                    } else {
                        let vstart = i
                        while i < chars.count, !chars[i].isWhitespace, chars[i] != "(", chars[i] != ")" { i += 1 }
                        tokens.append(.word(field: field, value: String(chars[vstart ..< i]), quoted: false, atEnd: i == chars.count))
                    }
                    continue
                }
                // Not an operator: consume the rest of the word including any ':'.
                while i < chars.count, !chars[i].isWhitespace, chars[i] != "(", chars[i] != ")", chars[i] != "\"" { i += 1 }
                let word = String(chars[start ..< i])
                if word == "OR" || word == "|" {
                    tokens.append(.or)
                } else if word == "AND" {
                    continue
                } else {
                    tokens.append(.word(field: nil, value: word, quoted: false, atEnd: i == chars.count))
                }
            }
            return tokens
        }

        func isTokenStart(at index: Int) -> Bool {
            index == 0 || chars[index - 1].isWhitespace || chars[index - 1] == "("
        }

        mutating func readQuoted() -> String {
            i += 1 // opening quote
            let start = i
            while i < chars.count, chars[i] != "\"" { i += 1 }
            let value = String(chars[start ..< i])
            if i < chars.count { i += 1 } // closing quote
            return value
        }
    }

    static let knownOperators: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "filename", "has", "is", "before", "after",
        "older_than", "newer_than", "older", "newer", "in", "label", "account",
    ]

    // MARK: Parser

    struct Parser {
        let tokens: [Token]
        let owner: SearchQueryParser
        var p = 0

        init(tokens: [Token], owner: SearchQueryParser) {
            self.tokens = tokens
            self.owner = owner
        }

        var peek: Token? { p < tokens.count ? tokens[p] : nil }

        /// Implicit-AND sequence until `)` (if `closing`) or end of input.
        mutating func parseSequence(field: String?, closing: Bool) -> [SearchNode] {
            var nodes: [SearchNode] = []
            while let token = peek {
                if token == .rparen {
                    p += 1
                    if closing { return nodes }
                    continue // stray ')'
                }
                if token == .or { p += 1; continue } // dangling OR
                if let node = parseOr(field: field) { nodes.append(node) }
            }
            return nodes
        }

        mutating func parseOr(field: String?) -> SearchNode? {
            var branches: [SearchNode] = []
            if let first = parseUnary(field: field) { branches.append(first) }
            while peek == .or {
                p += 1
                if let next = parseUnary(field: field) { branches.append(next) }
            }
            switch branches.count {
            case 0: return nil
            case 1: return branches[0]
            default: return .or(branches)
            }
        }

        mutating func parseUnary(field: String?) -> SearchNode? {
            guard let token = peek else { return nil }
            if token == .not {
                p += 1
                return parseUnary(field: field).map { .not($0) }
            }
            return parsePrimary(field: field)
        }

        mutating func parsePrimary(field: String?) -> SearchNode? {
            guard let token = peek else { return nil }
            p += 1
            switch token {
            case .lparen:
                let nodes = parseSequence(field: field, closing: true)
                return nodes.isEmpty ? nil : (nodes.count == 1 ? nodes[0] : .and(nodes))
            case .fieldGroup(let f):
                let nodes = parseSequence(field: f, closing: true)
                return nodes.isEmpty ? nil : (nodes.count == 1 ? nodes[0] : .and(nodes))
            case .word(let explicitField, let value, let quoted, let atEnd):
                return owner.makeTerm(field: explicitField ?? field, value: value, quoted: quoted, atEnd: atEnd).map { .term($0) }
            case .rparen, .not, .or:
                return nil
            }
        }
    }

    // MARK: Terms

    func makeTerm(field: String?, value rawValue: String, quoted: Bool, atEnd: Bool) -> SearchTerm? {
        var value = rawValue
        var explicitPrefix = false
        if !quoted, value.hasSuffix("*") {
            value = String(value.dropLast())
            explicitPrefix = true
        }
        let prefix: Bool = explicitPrefix || (!quoted && {
            switch prefixMatching {
            case .none: return false
            case .lastTerm: return atEnd
            case .allTerms: return true
            }
        }())
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()

        guard let field else {
            return .text(value, phrase: quoted, prefix: prefix)
        }
        let fallback = SearchTerm.text("\(field):\(value)", phrase: false, prefix: false)
        switch field {
        case "from", "to", "cc", "bcc", "subject", "filename":
            return .field(SearchField(rawValue: field)!, value, phrase: quoted, prefix: prefix)
        case "has":
            switch lower {
            case "attachment", "attachments": return .hasAttachment
            case "star", "stars": return .status(.starred)
            default: return fallback
            }
        case "is":
            switch lower {
            case "unread": return .status(.unread)
            case "read": return .status(.read)
            case "starred": return .status(.starred)
            case "flagged": return .status(.flagged)
            case "unreplied", "unanswered": return .status(.unreplied)
            case "replied", "answered": return .status(.replied)
            case "important": return .location("important")
            default: return fallback
            }
        case "before", "older":
            return parseDate(value).map { .before($0) } ?? fallback
        case "after", "newer":
            return parseDate(value).map { .after($0) } ?? fallback
        case "older_than":
            return parseAge(lower).map { .olderThan($0) } ?? fallback
        case "newer_than":
            return parseAge(lower).map { .newerThan($0) } ?? fallback
        case "in":
            return .location(lower)
        case "label":
            return .label(value)
        case "account":
            return .account(value)
        default:
            return fallback
        }
    }

    /// Accepts `yyyy/mm/dd`, `yyyy-mm-dd`, `mm/dd/yyyy` (local midnight) and Unix seconds.
    func parseDate(_ value: String) -> Date? {
        if value.count >= 9, value.allSatisfy(\.isNumber), let seconds = TimeInterval(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        let parts = value.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." }).compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var comps = DateComponents()
        if parts[0] > 31 {
            (comps.year, comps.month, comps.day) = (parts[0], parts[1], parts[2])
        } else if parts[2] > 31 {
            (comps.month, comps.day, comps.year) = (parts[0], parts[1], parts[2])
        } else {
            return nil
        }
        guard let month = comps.month, (1 ... 12).contains(month), let day = comps.day, (1 ... 31).contains(day) else { return nil }
        return calendar.date(from: comps)
    }

    func parseAge(_ value: String) -> RelativeAge? {
        guard let unitChar = value.last, let unit = RelativeAge.Unit(rawValue: String(unitChar)),
              let n = Int(value.dropLast()), n >= 0 else { return nil }
        return RelativeAge(value: n, unit: unit)
    }
}
