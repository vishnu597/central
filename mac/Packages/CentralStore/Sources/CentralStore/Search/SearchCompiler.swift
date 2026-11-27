import CentralCore
import Foundation
import GRDB

/// Compiles a `SearchQuery` into an FTS5 MATCH expression plus SQL filters over `message m`.
///
/// Top-level AND conjuncts that are pure text (free text, `from:`, `subject:` ... and
/// OR/AND combinations of them) are folded into a single MATCH expression so bm25 can rank
/// them; negated text becomes FTS5 `NOT`. Everything else (flags, dates, labels, accounts,
/// and text mixed into OR with non-text terms) becomes SQL; text inside SQL is evaluated
/// with an `m.id IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)` subquery.
struct SearchCompiler {
    struct Output {
        /// FTS5 expression to MATCH, or nil for a pure-filter query (ordered by date).
        var match: String?
        /// SQL predicates over alias `m` (ANDed).
        var predicates: [String] = []
        var arguments: [any DatabaseValueConvertible & Sendable] = []

        var whereClause: String { predicates.isEmpty ? "1" : predicates.map { "(\($0))" }.joined(separator: " AND ") }
    }

    let db: Database
    let now: Date
    let calendar: Calendar
    var includeTrashAndSpam: Bool

    func compile(_ node: SearchNode?) throws -> Output {
        var out = Output()
        let conjuncts: [SearchNode] = switch node {
        case .none: []
        case .and(let ns)?: ns
        case let n?: [n]
        }
        var positive: [String] = []
        var negative: [String] = []
        var sqlNodes: [SearchNode] = []
        for c in conjuncts {
            if case .not(let inner) = c, let fts = Self.fts(inner) {
                negative.append(fts)
            } else if let fts = Self.fts(c) {
                positive.append(fts)
            } else if Self.isVacuousText(c) {
                continue // e.g. a term of only punctuation matches nothing useful; ignore it
            } else {
                sqlNodes.append(c)
            }
        }
        if !positive.isEmpty {
            var expr = positive.count == 1 ? positive[0] : "(" + positive.joined(separator: " AND ") + ")"
            for n in negative { expr = "(\(expr) NOT \(n))" }
            out.match = expr
        } else {
            for n in negative {
                out.predicates.append("m.id NOT IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)")
                out.arguments.append(n)
            }
        }
        for node in sqlNodes {
            if let sql = try self.sql(node, &out.arguments) { out.predicates.append(sql) }
        }
        let mentionsHiddenFolders = conjuncts.flatMap { $0.positiveTerms() }.contains { term in
            if case .location(let loc) = term { return ["trash", "spam", "anywhere", "bin", "junk"].contains(loc) }
            return false
        }
        if !includeTrashAndSpam, !mentionsHiddenFolders {
            out.predicates.append("""
                NOT EXISTS (SELECT 1 FROM messageFolder xf JOIN folder xfo ON xfo.id = xf.folderId \
                WHERE xf.messageId = m.id AND xfo.role IN ('trash', 'spam'))
                """)
        }
        return out
    }

    // MARK: FTS

    /// FTS5 expression for a text-only node; nil if the node needs SQL.
    static func fts(_ node: SearchNode) -> String? {
        switch node {
        case .term(let term):
            return ftsTerm(term)
        case .or(let ns):
            var parts: [String] = []
            for n in ns {
                if case .not = n { return nil }
                guard let s = fts(n) else { return nil }
                parts.append(s)
            }
            return "(" + parts.joined(separator: " OR ") + ")"
        case .and(let ns):
            var pos: [String] = []
            var neg: [String] = []
            for n in ns {
                if case .not(let inner) = n {
                    guard let s = fts(inner) else { return nil }
                    neg.append(s)
                } else {
                    guard let s = fts(n) else { return nil }
                    pos.append(s)
                }
            }
            guard !pos.isEmpty else { return nil }
            var expr = "(" + pos.joined(separator: " AND ") + ")"
            for n in neg { expr = "(\(expr) NOT \(n))" }
            return expr
        case .not:
            return nil
        }
    }

    static func ftsTerm(_ term: SearchTerm) -> String? {
        switch term {
        case .text(let value, _, let prefix):
            return phrase(value, prefix: prefix)
        case .field(let field, let value, _, let prefix):
            guard let p = phrase(value, prefix: prefix) else { return nil }
            let columns: String = switch field {
            case .from: SearchIndex.ColumnName.sender
            case .to: "{\(SearchIndex.ColumnName.to) \(SearchIndex.ColumnName.cc) \(SearchIndex.ColumnName.bcc)}"
            case .cc: SearchIndex.ColumnName.cc
            case .bcc: SearchIndex.ColumnName.bcc
            case .subject: SearchIndex.ColumnName.subject
            case .filename: SearchIndex.ColumnName.attachments
            }
            return "\(columns) : \(p)"
        default:
            return nil
        }
    }

    /// A quoted FTS5 string. The unicode61 tokenizer splits it into a phrase, so
    /// `alex@example.com` matches the adjacent tokens `alex example com`.
    static func phrase(_ value: String, prefix: Bool) -> String? {
        guard value.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\"" + (prefix ? "*" : "")
    }

    static func isVacuousText(_ node: SearchNode) -> Bool {
        switch node {
        case .term(let t):
            switch t {
            case .text, .field: return ftsTerm(t) == nil
            default: return false
            }
        case .not(let n): return isVacuousText(n)
        case .and(let ns), .or(let ns): return ns.allSatisfy(isVacuousText)
        }
    }

    // MARK: SQL

    func sql(_ node: SearchNode, _ args: inout [any DatabaseValueConvertible & Sendable]) throws -> String? {
        switch node {
        case .term(let term):
            return try sql(term, &args)
        case .not(let inner):
            return try sql(inner, &args).map { "NOT (\($0))" }
        case .and(let ns):
            let parts = try ns.compactMap { try sql($0, &args) }
            return parts.isEmpty ? nil : parts.map { "(\($0))" }.joined(separator: " AND ")
        case .or(let ns):
            let parts = try ns.compactMap { try sql($0, &args) }
            return parts.isEmpty ? nil : parts.map { "(\($0))" }.joined(separator: " OR ")
        }
    }

    func sql(_ term: SearchTerm, _ args: inout [any DatabaseValueConvertible & Sendable]) throws -> String? {
        switch term {
        case .text, .field:
            guard let fts = Self.ftsTerm(term) else { return nil }
            args.append(fts)
            return "m.id IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)"
        case .hasAttachment:
            return "m.hasAttachments = 1"
        case .status(let status):
            switch status {
            case .unread: return "m.isRead = 0"
            case .read: return "m.isRead = 1"
            case .starred: return "m.isStarred = 1"
            case .flagged: return "m.isFlagged = 1"
            case .unreplied:
                return "EXISTS (SELECT 1 FROM conversation rc WHERE rc.id = m.conversationId AND rc.lastMessageIsFromMe = 0 AND rc.lastInboundDate IS NOT NULL)"
            case .replied:
                return "EXISTS (SELECT 1 FROM conversation rc WHERE rc.id = m.conversationId AND rc.lastOutboundDate IS NOT NULL AND rc.lastInboundDate IS NOT NULL)"
            }
        case .before(let date):
            args.append(date.timeIntervalSince1970)
            return "m.internalDate < ?"
        case .after(let date):
            args.append(date.timeIntervalSince1970)
            return "m.internalDate >= ?"
        case .olderThan(let age):
            args.append(age.date(before: now, calendar: calendar).timeIntervalSince1970)
            return "m.internalDate < ?"
        case .newerThan(let age):
            args.append(age.date(before: now, calendar: calendar).timeIntervalSince1970)
            return "m.internalDate >= ?"
        case .location(let location):
            return try locationSQL(location, &args)
        case .label(let name):
            return try labelSQL(name)
        case .account(let value):
            let v = value.lowercased()
            let ids = try String.fetchAll(db, sql: """
                SELECT id FROM account
                WHERE lower(emailAddress) = ? OR lower(id) = ? OR lower(displayName) = ? OR lower(emailAddress) LIKE ? ESCAPE '\\'
                """, arguments: [v, v, v, Self.likeEscape(v) + "%"])
            guard !ids.isEmpty else { return "0" }
            args.append(contentsOf: ids)
            return "m.accountId IN (\(databaseQuestionMarks(count: ids.count)))"
        }
    }

    static let roleAliases: [String: FolderRole] = [
        "inbox": .inbox, "sent": .sent, "sentitems": .sent, "draft": .drafts, "drafts": .drafts,
        "trash": .trash, "bin": .trash, "deleted": .trash, "spam": .spam, "junk": .spam,
        "archive": .archive, "starred": .starred, "important": .important, "all": .allMail, "allmail": .allMail,
    ]

    func locationSQL(_ location: String, _ args: inout [any DatabaseValueConvertible & Sendable]) throws -> String {
        if location == "anywhere" { return "1" }
        guard let role = Self.roleAliases[location] else { return try labelSQL(location) }
        let roleClause = "EXISTS (SELECT 1 FROM messageFolder lf JOIN folder lfo ON lfo.id = lf.folderId WHERE lf.messageId = m.id AND lfo.role = ?)"
        args.append(role.rawValue)
        switch role {
        case .starred: return "m.isStarred = 1 OR \(roleClause)"
        case .drafts: return "m.isDraft = 1 OR \(roleClause)"
        case .allMail: return "1"
        default: return roleClause
        }
    }

    /// Matches folders by name (case-insensitive; Gmail-style `-` for spaces and `/` nesting) or provider id.
    func labelSQL(_ name: String) throws -> String {
        let v = name.lowercased()
        let ids = try FolderRowID.fetchAll(db, sql: """
            SELECT id FROM folder
            WHERE lower(name) = ?1 OR lower(replace(name, ' ', '-')) = ?1 OR lower(replace(name, '/', '-')) = ?1
               OR lower(providerId) = ?1
            """, arguments: [v])
        guard !ids.isEmpty else { return "0" }
        // Folder ids are integers from our own database: safe to inline.
        return "EXISTS (SELECT 1 FROM messageFolder lf WHERE lf.messageId = m.id AND lf.folderId IN (\(ids.map(String.init).joined(separator: ","))))"
    }

    static func likeEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
