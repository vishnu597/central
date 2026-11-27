import CentralCore
import GRDB

/// Explicit maintenance of the `message_fts` FTS5 index.
///
/// Columns (and bm25 weights): subject (10), sender (6), toRecipients (3), ccRecipients (2),
/// bccRecipients (1.5), body (1), attachmentNames (4).
enum SearchIndex {
    enum ColumnName {
        static let subject = "subject"
        static let sender = "sender"
        static let to = "toRecipients"
        static let cc = "ccRecipients"
        static let bcc = "bccRecipients"
        static let body = "body"
        static let attachments = "attachmentNames"
    }

    static let bm25Weights = "10.0, 6.0, 3.0, 2.0, 1.5, 1.0, 4.0"

    /// Rewrites the FTS row for `message` (must be called after its attachments are stored).
    static func reindex(_ db: Database, message: Message) throws {
        guard let id = message.id else { return }
        try db.cachedStatement(sql: "DELETE FROM message_fts WHERE rowid = ?").execute(arguments: [id])
        let sender = [message.fromName, message.fromAddress].compactMap { $0 }.joined(separator: " ")
        try db.cachedStatement(sql: """
            INSERT INTO message_fts (rowid, subject, sender, toRecipients, ccRecipients, bccRecipients, body, attachmentNames)
            VALUES (?, ?, ?, ?, ?, ?, ?, (SELECT group_concat(filename, ' ') FROM attachment WHERE messageId = ?))
            """).execute(arguments: [
                id, message.subject, sender,
                message.toRecipients.map(\.searchText).joined(separator: " "),
                message.ccRecipients.map(\.searchText).joined(separator: " "),
                message.bccRecipients.map(\.searchText).joined(separator: " "),
                message.bodyText ?? message.snippet,
                id,
            ])
    }

    /// Rebuilds the index for every message (e.g. after a tokenizer change).
    static func rebuildAll(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM message_fts")
        let cursor = try Message.fetchCursor(db)
        while let message = try cursor.next() {
            try reindex(db, message: message)
        }
    }
}
