import CentralCore
import Foundation
import GRDB

/// A conversation that is (or was) snoozed. Local to this Mac: providers only see the archive
/// on snooze and the move back to the inbox on return.
public struct Snooze: Sendable, Hashable {
    public var key: ConversationKey
    /// When the conversation comes back to the inbox.
    public var until: Date
    public var snoozedAt: Date
    /// Set once the snooze fired.
    public var returnedAt: Date?

    public init(key: ConversationKey, until: Date, snoozedAt: Date, returnedAt: Date? = nil) {
        self.key = key
        self.until = until
        self.snoozedAt = snoozedAt
        self.returnedAt = returnedAt
    }
}

/// Keyset cursor for the Snoozed list, which is ordered by return time (soonest first).
public struct SnoozeCursor: Sendable, Hashable {
    public var until: Date
    public var conversationId: ConversationRowID
    public init(until: Date, conversationId: ConversationRowID) {
        self.until = until
        self.conversationId = conversationId
    }
}

extension CentralStore {
    /// Records (or replaces) a pending snooze for each conversation.
    public func snooze(_ keys: [ConversationKey], until: Date, at now: Date = Date()) async throws {
        try await dbPool.write { db in
            for key in keys {
                try db.execute(sql: """
                    INSERT INTO snooze (accountId, providerThreadId, until, snoozedAt, returnedAt) VALUES (?, ?, ?, ?, NULL)
                    ON CONFLICT(accountId, providerThreadId) DO UPDATE SET
                        until = excluded.until, snoozedAt = excluded.snoozedAt, returnedAt = NULL
                    """, arguments: [key.account, key.conversation.rawValue, until.timeIntervalSince1970, now.timeIntervalSince1970])
            }
        }
    }

    /// Forgets pending snoozes (undo, or the user moved the conversation back by hand).
    /// Returned snoozes are left alone so the conversation keeps its return-time sort position.
    public func cancelSnooze(_ keys: [ConversationKey]) async throws {
        try await dbPool.write { db in
            for key in keys {
                try db.execute(sql: "DELETE FROM snooze WHERE accountId = ? AND providerThreadId = ? AND returnedAt IS NULL",
                               arguments: [key.account, key.conversation.rawValue])
            }
        }
    }

    /// Pending snoozes whose time has come (`until <= now`), soonest first.
    public func dueSnoozes(at now: Date) async throws -> [Snooze] {
        try await dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM snooze WHERE returnedAt IS NULL AND until <= ? ORDER BY until, accountId, providerThreadId
                """, arguments: [now.timeIntervalSince1970]).map(Self.snooze)
        }
    }

    /// When the next pending snooze fires, or `nil` when nothing is snoozed.
    public func nextSnoozeDate() async throws -> Date? {
        try await dbPool.read { db in
            try Double.fetchOne(db, sql: "SELECT MIN(until) FROM snooze WHERE returnedAt IS NULL").map(Date.init(timeIntervalSince1970:))
        }
    }

    /// Pending snooze times for the given conversations (keys without one are omitted).
    public func pendingSnoozes(_ keys: [ConversationKey]) async throws -> [ConversationKey: Date] {
        guard !keys.isEmpty else { return [:] }
        return try await dbPool.read { db in
            var result: [ConversationKey: Date] = [:]
            for (account, group) in Dictionary(grouping: keys, by: \.account) {
                for chunk in group.map(\.conversation.rawValue).chunked(500) {
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT providerThreadId, until FROM snooze
                        WHERE returnedAt IS NULL AND accountId = ? AND providerThreadId IN (\(databaseQuestionMarks(count: chunk.count)))
                        """, arguments: StatementArguments([account.rawValue] + Array(chunk)))
                    for row in rows {
                        let thread: String = row["providerThreadId"]
                        result[ConversationKey(account: account, conversation: ConversationID(thread))] = Date(timeIntervalSince1970: row["until"])
                    }
                }
            }
            return result
        }
    }

    /// Marks snoozes as returned and moves each conversation to the top of its lists (its sort
    /// date becomes `now` until newer mail arrives). Call before moving it back to the inbox.
    public func markSnoozesReturned(_ keys: [ConversationKey], at now: Date) async throws {
        try await dbPool.write { db in
            let when = now.timeIntervalSince1970
            for key in keys {
                try db.execute(sql: """
                    UPDATE snooze SET returnedAt = ? WHERE accountId = ? AND providerThreadId = ? AND returnedAt IS NULL
                    """, arguments: [when, key.account, key.conversation.rawValue])
                guard db.changesCount > 0, let id = try MailboxState.conversation(db, key)?.id else { continue }
                try db.execute(sql: "UPDATE conversation SET lastMessageDate = MAX(lastMessageDate, ?) WHERE id = ?", arguments: [when, id])
                try db.execute(sql: "UPDATE conversationFolder SET lastMessageDate = MAX(lastMessageDate, ?) WHERE conversationId = ?",
                               arguments: [when, id])
            }
        }
    }

    /// Snoozed conversations (pending only), soonest return first. `account == nil` is every account.
    public func snoozedConversations(account: AccountID?, limit: Int, after cursor: SnoozeCursor? = nil) async throws
        -> [(conversation: Conversation, until: Date)]
    {
        try await dbPool.read { db in
            var args: [any DatabaseValueConvertible] = []
            var clauses = ["s.returnedAt IS NULL"]
            if let account { clauses.append("s.accountId = ?"); args.append(account) }
            if let cursor {
                clauses.append("(s.until, c.id) > (?, ?)")
                args += [cursor.until.timeIntervalSince1970, cursor.conversationId]
            }
            args.append(limit)
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.*, s.until AS snoozeUntil FROM snooze s
                JOIN conversation c ON c.accountId = s.accountId AND c.providerThreadId = s.providerThreadId
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY s.until, c.id LIMIT ?
                """, arguments: StatementArguments(args))
            return try rows.map { (try Conversation(row: $0), Date(timeIntervalSince1970: $0["snoozeUntil"])) }
        }
    }

    private static func snooze(_ row: Row) -> Snooze {
        let account: String = row["accountId"]
        let thread: String = row["providerThreadId"]
        let returned: Double? = row["returnedAt"]
        return Snooze(key: ConversationKey(account: AccountID(account), conversation: ConversationID(thread)),
                      until: Date(timeIntervalSince1970: row["until"]), snoozedAt: Date(timeIntervalSince1970: row["snoozedAt"]),
                      returnedAt: returned.map(Date.init(timeIntervalSince1970:)))
    }
}
