import CentralCore
import Foundation
import Synchronization

/// SQLite-backed durable queue + outbox.
///
/// Uses WAL with `synchronous=FULL` so a committed enqueue or outbox transition survives
/// app crashes *and* power loss. Rows store the Codable record as JSON plus a few
/// indexed columns. Lives in its own database file (separate from the mail cache) so a
/// cache rebuild can never drop unsent work.
public final class SQLiteOperationPersistence: OperationPersistence {
    private let database: Mutex<SQLiteDatabase>
    public let url: URL

    static let schemaVersion: Int64 = 1

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try SQLiteDatabase(path: url.path)
        try db.execute("PRAGMA journal_mode=WAL")
        try db.execute("PRAGMA synchronous=FULL")
        try Self.migrate(db)
        database = Mutex(db)
    }

    private static func migrate(_ db: SQLiteDatabase) throws {
        let version = try db.queryInt("PRAGMA user_version")
        if version < 1 {
            try db.transaction {
                try db.execute(
                    """
                    CREATE TABLE IF NOT EXISTS mailbox_operations (
                        id TEXT PRIMARY KEY NOT NULL,
                        sequence INTEGER NOT NULL,
                        account TEXT NOT NULL,
                        conversation TEXT NOT NULL,
                        status TEXT NOT NULL,
                        payload BLOB NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS mailbox_operations_sequence ON mailbox_operations(sequence);
                    CREATE TABLE IF NOT EXISTS outgoing_messages (
                        id TEXT PRIMARY KEY NOT NULL,
                        account TEXT NOT NULL,
                        status TEXT NOT NULL,
                        message_id_header TEXT NOT NULL,
                        created_at REAL NOT NULL,
                        payload BLOB NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS outgoing_messages_status ON outgoing_messages(status);
                    PRAGMA user_version = 1;
                    """)
            }
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public func loadOperations() throws -> [MailboxOperation] {
        let rows = try database.withLock { db in
            try db.queryBlobs("SELECT payload FROM mailbox_operations ORDER BY sequence")
        }
        let decoder = JSONDecoder()
        return try rows.map { try decoder.decode(MailboxOperation.self, from: $0) }
    }

    public func saveOperations(_ upserts: [MailboxOperation], deleting deletions: [OperationID]) throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        let encoder = Self.encoder()
        let encoded = try upserts.map { ($0, try encoder.encode($0)) }
        try database.withLock { db in
            try db.transaction {
                for id in deletions {
                    try db.run("DELETE FROM mailbox_operations WHERE id = ?", [.text(id.description)])
                }
                for (operation, payload) in encoded {
                    try db.run(
                        """
                        INSERT INTO mailbox_operations (id, sequence, account, conversation, status, payload)
                        VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            sequence = excluded.sequence, status = excluded.status, payload = excluded.payload
                        """,
                        [
                            .text(operation.id.description), .integer(operation.sequence),
                            .text(operation.key.account.rawValue), .text(operation.key.conversation.rawValue),
                            .text(operation.status.rawValue), .blob(payload),
                        ])
                }
            }
        }
    }

    public func loadOutgoingMessages() throws -> [OutgoingMessage] {
        let rows = try database.withLock { db in
            try db.queryBlobs("SELECT payload FROM outgoing_messages ORDER BY created_at")
        }
        let decoder = JSONDecoder()
        return try rows.map { try decoder.decode(OutgoingMessage.self, from: $0) }
    }

    public func saveOutgoingMessage(_ message: OutgoingMessage) throws {
        let payload = try Self.encoder().encode(message)
        try database.withLock { db in
            try db.run(
                """
                INSERT INTO outgoing_messages (id, account, status, message_id_header, created_at, payload)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET status = excluded.status, payload = excluded.payload
                """,
                [
                    .text(message.id.description), .text(message.accountID.rawValue),
                    .text(message.status.rawValue), .text(message.messageIDHeader),
                    .real(message.createdAt.timeIntervalSinceReferenceDate), .blob(payload),
                ])
        }
    }

    public func deleteOutgoingMessage(_ id: OutgoingMessageID) throws {
        try database.withLock { db in
            try db.run("DELETE FROM outgoing_messages WHERE id = ?", [.text(id.description)])
        }
    }
}
