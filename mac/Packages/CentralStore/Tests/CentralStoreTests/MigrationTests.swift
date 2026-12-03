import CentralCore
import Foundation
import GRDB
import Testing
@testable import CentralStore

@Suite struct MigrationTests {
    @Test func appliesAllMigrationsInOrder() async throws {
        let store = try CentralStore.temporary()
        #expect(try await store.appliedMigrations() == ["v1_core", "v2_fullTextSearch", "v3_listIndexes", "v4_semanticIndex", "v4_sendIdentitiesAndContacts", "v_snooze"])
    }

    @Test func usesWALAndForeignKeys() async throws {
        let store = try CentralStore.temporary()
        let (mode, fk) = try await store.dbPool.read { db in
            (try String.fetchOne(db, sql: "PRAGMA journal_mode"), try Int.fetchOne(db, sql: "PRAGMA foreign_keys"))
        }
        #expect(mode == "wal")
        #expect(fk == 1)
    }

    @Test func upgradesExistingDatabaseIncrementally() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CentralStore-mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Simulate an older app version that only shipped v1.
        do {
            let pool = try DatabasePool(path: dir.appendingPathComponent("central.sqlite").path)
            try CentralSchema.migrator.migrate(pool, upTo: "v1_core")
            let tables = try await pool.read { db in try db.tableExists("message_fts") }
            #expect(tables == false)
            try await pool.write { db in
                try db.execute(sql: "INSERT INTO account (id, provider, emailAddress, createdAt) VALUES ('a1', 'gmail', 'x@y.z', 0)")
            }
            try pool.close()
        }
        let store = try CentralStore(directory: dir)
        #expect(try await store.appliedMigrations() == ["v1_core", "v2_fullTextSearch", "v3_listIndexes", "v4_semanticIndex", "v4_sendIdentitiesAndContacts", "v_snooze"])
        #expect(try await store.account(id: "a1")?.emailAddress == "x@y.z")
        // Reopening is a no-op.
        let again = try CentralStore(directory: dir)
        #expect(try await again.accounts().count == 1)
    }

    @Test func v3BackfillsUnreadFlagFromExistingRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CentralStore-mig3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let pool = try DatabasePool(path: dir.appendingPathComponent("central.sqlite").path)
            try CentralSchema.migrator.migrate(pool, upTo: "v2_fullTextSearch")
            try await pool.write { db in
                try db.execute(sql: """
                    INSERT INTO account (id, provider, emailAddress, createdAt) VALUES ('a1', 'gmail', 'x@y.z', 0);
                    INSERT INTO folder (id, accountId, providerId, name, kind, role) VALUES (1, 'a1', 'INBOX', 'Inbox', 'label', 'inbox');
                    INSERT INTO conversation (id, accountId, providerThreadId, firstMessageDate, lastMessageDate, unreadCount)
                        VALUES (1, 'a1', 't1', 0, 10, 2), (2, 'a1', 't2', 0, 20, 0);
                    INSERT INTO conversationFolder (conversationId, folderId, accountId, role, lastMessageDate)
                        VALUES (1, 1, 'a1', 'inbox', 10), (2, 1, 'a1', 'inbox', 20);
                    """)
            }
            try pool.close()
        }
        let store = try CentralStore(directory: dir)
        #expect(try await store.unreadConversationCounts() == [1: 1])
        let page = try await store.conversations(in: .role(.inbox, account: nil), limit: 10,
                                                 after: ConversationCursor(lastMessageDate: Date(timeIntervalSince1970: 20), conversationId: 2))
        #expect(page.map(\.id) == [1])
    }

    @Test func schemaHasExpectedTables() async throws {
        let store = try CentralStore.temporary()
        let names = try await store.dbPool.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('table') ORDER BY name")
        }
        for t in ["account", "folder", "conversation", "message", "messageFolder", "conversationFolder",
                  "attachment", "draft", "syncState", "message_fts"] {
            #expect(names.contains(t), "missing table \(t)")
        }
    }
}
