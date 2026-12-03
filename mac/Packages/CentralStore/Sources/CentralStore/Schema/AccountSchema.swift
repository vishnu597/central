import GRDB

/// Tables for per-account send identities (addresses + signatures) and the contact index
/// behind composer autocomplete. Both cascade with their account.
enum AccountSchema {
    static func createSendIdentities(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE sendIdentity (
                accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                address TEXT NOT NULL COLLATE NOCASE,
                displayName TEXT NOT NULL DEFAULT '',
                replyTo TEXT,
                isPrimary BOOLEAN NOT NULL DEFAULT 0,
                isDefault BOOLEAN NOT NULL DEFAULT 0,
                providerSignature TEXT,
                customSignature TEXT,
                sortOrder INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (accountId, address)
            )
            """)
    }

    /// One row per (account, address) the user has exchanged mail with, with counts and
    /// recency for ranking, and an external-content FTS5 index over name and address so a
    /// prefix lookup is an index probe rather than a scan of every message.
    static func createContacts(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE contact (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                address TEXT NOT NULL,
                name TEXT NOT NULL DEFAULT '',
                sentCount INTEGER NOT NULL DEFAULT 0,
                receivedCount INTEGER NOT NULL DEFAULT 0,
                lastSeen REAL NOT NULL DEFAULT 0,
                UNIQUE (accountId, address)
            );
            CREATE VIRTUAL TABLE contact_fts USING fts5(
                name, address, content = 'contact', content_rowid = 'id',
                tokenize = 'unicode61 remove_diacritics 2', prefix = '1 2 3'
            );
            CREATE TRIGGER contact_fts_after_insert AFTER INSERT ON contact BEGIN
                INSERT INTO contact_fts(rowid, name, address) VALUES (new.id, new.name, new.address);
            END;
            CREATE TRIGGER contact_fts_after_delete AFTER DELETE ON contact BEGIN
                INSERT INTO contact_fts(contact_fts, rowid, name, address) VALUES ('delete', old.id, old.name, old.address);
            END;
            CREATE TRIGGER contact_fts_after_update AFTER UPDATE OF name, address ON contact BEGIN
                INSERT INTO contact_fts(contact_fts, rowid, name, address) VALUES ('delete', old.id, old.name, old.address);
                INSERT INTO contact_fts(rowid, name, address) VALUES (new.id, new.name, new.address);
            END;
            """)
        // Backfill from mail already in the store: people who wrote to me, and people I wrote to.
        let excluded = ContactIndex.excludedPatterns.map { "addr NOT LIKE '%\($0)%'" }.joined(separator: " AND ")
        let recipients = ["toRecipients", "ccRecipients", "bccRecipients"].map { column in
            """
            SELECT m.accountId, lower(trim(json_extract(r.value, '$.address'))) AS addr,
                   COALESCE(json_extract(r.value, '$.name'), '') AS nm, 1 AS sent, 0 AS recv, m.internalDate AS seen
            FROM message m, json_each(m.\(column)) r
            WHERE m.isFromMe = 1 AND m.isDraft = 0
            """
        }.joined(separator: "\nUNION ALL\n")
        try db.execute(sql: """
            INSERT INTO contact (accountId, address, name, sentCount, receivedCount, lastSeen)
            SELECT accountId, addr, COALESCE(nm, ''), SUM(sent), SUM(recv), MAX(seen) FROM (
                SELECT m.accountId, lower(trim(m.fromAddress)) AS addr, COALESCE(m.fromName, '') AS nm,
                       0 AS sent, 1 AS recv, m.internalDate AS seen
                FROM message m
                WHERE m.isFromMe = 0 AND m.isDraft = 0 AND m.fromAddress IS NOT NULL
                UNION ALL
                \(recipients)
            )
            WHERE addr LIKE '%_@_%' AND \(excluded)
            GROUP BY accountId, addr
            """)
    }
}
