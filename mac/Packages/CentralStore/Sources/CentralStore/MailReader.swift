import CentralCore
import Foundation
import GRDB

/// Read-side helpers shared by one-shot fetches and observations.
enum MailReader {
    static func conversations(_ db: Database, scope: MailboxScope, limit: Int, after cursor: ConversationCursor?) throws -> [Conversation] {
        var args: [any DatabaseValueConvertible] = []
        var cursorClause = ""
        func addCursor(_ dateColumn: String, _ idColumn: String) {
            if let cursor {
                // Row-value comparison lets SQLite seek the (date, id) index directly.
                cursorClause = " AND (\(dateColumn), \(idColumn)) < (?, ?)"
                args += [cursor.lastMessageDate.timeIntervalSince1970, cursor.conversationId]
            }
        }
        let sql: String
        switch scope {
        case .folder(let folderID):
            args.append(folderID)
            addCursor("cf.lastMessageDate", "cf.conversationId")
            sql = """
                SELECT c.* FROM conversationFolder cf JOIN conversation c ON c.id = cf.conversationId
                WHERE cf.folderId = ?\(cursorClause)
                ORDER BY cf.lastMessageDate DESC, cf.conversationId DESC LIMIT ?
                """
        case .role(let role, let account):
            args.append(role.rawValue)
            var accountClause = ""
            if let account { accountClause = " AND cf.accountId = ?"; args.append(account) }
            addCursor("cf.lastMessageDate", "cf.conversationId")
            sql = """
                SELECT c.* FROM conversationFolder cf JOIN conversation c ON c.id = cf.conversationId
                WHERE cf.role = ?\(accountClause)\(cursorClause)
                ORDER BY cf.lastMessageDate DESC, cf.conversationId DESC LIMIT ?
                """
        case .allMail(let account), .starredOrFlagged(let account), .archived(let account):
            var accountClause = ""
            if let account { accountClause = " AND c.accountId = ?"; args.append(account) }
            var extra = ""
            if case .starredOrFlagged = scope { extra = " AND (c.isStarred OR c.isFlagged)" }
            var excluded = "'trash', 'spam'"
            if case .archived = scope { excluded += ", 'inbox'" }
            addCursor("c.lastMessageDate", "c.id")
            sql = """
                SELECT c.* FROM conversation c
                WHERE NOT EXISTS (SELECT 1 FROM conversationFolder x WHERE x.conversationId = c.id AND x.role IN (\(excluded)))
                \(accountClause)\(extra)\(cursorClause)
                ORDER BY c.lastMessageDate DESC, c.id DESC LIMIT ?
                """
        }
        args.append(limit)
        return try Conversation.fetchAll(db, sql: sql, arguments: StatementArguments(args))
    }

    static func messages(_ db: Database, conversationID: ConversationRowID) throws -> [Message] {
        try Message.filter(Column("conversationId") == conversationID)
            .order(Column("internalDate"), Column("id"))
            .fetchAll(db)
    }

    static func messageIDs(_ db: Database, providerIDs: [String], accountID: AccountID) throws -> [String: MessageRowID] {
        var result: [String: MessageRowID] = [:]
        for chunk in providerIDs.chunked(500) {
            let rows = try Row.fetchAll(db, sql: """
                SELECT providerMessageId, id FROM message
                WHERE accountId = ? AND providerMessageId IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments([accountID] + Array(chunk)))
            for row in rows { result[row["providerMessageId"]] = row["id"] }
        }
        return result
    }

    static func messageIDs(_ db: Database, conversationIDs: [ConversationRowID]) throws -> [MessageRowID] {
        var result: [MessageRowID] = []
        for chunk in conversationIDs.chunked(500) {
            result += try MessageRowID.fetchAll(db, sql: "SELECT id FROM message WHERE conversationId IN (\(databaseQuestionMarks(count: chunk.count)))",
                                             arguments: StatementArguments(Array(chunk)))
        }
        return result
    }

    static func unreadCounts(_ db: Database, accountID: AccountID?) throws -> [FolderRowID: Int] {
        var sql = """
            SELECT cf.folderId AS folderId, COUNT(*) AS n FROM conversationFolder cf
            WHERE cf.isUnread = 1
            """
        var args: [any DatabaseValueConvertible] = []
        if let accountID { sql += " AND cf.accountId = ?"; args.append(accountID) }
        sql += " GROUP BY cf.folderId"
        var result: [FolderRowID: Int] = [:]
        for row in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)) {
            result[row["folderId"]] = row["n"]
        }
        return result
    }
}
