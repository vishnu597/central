import CentralCore
import GRDB

/// Versioned schema. Never edit a shipped migration; append a new one.
enum CentralSchema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        #if DEBUG
        migrator.eraseDatabaseOnSchemaChange = false
        #endif

        migrator.registerMigration("v1_core") { db in
            try db.create(table: "account") { t in
                t.primaryKey("id", .text)
                t.column("provider", .text).notNull()
                t.column("emailAddress", .text).notNull()
                t.column("displayName", .text).notNull().defaults(to: "")
                t.column("aliases", .jsonText).notNull().defaults(to: "[]")
                t.column("createdAt", .double).notNull()
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }

            try db.create(table: "folder") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.column("providerId", .text).notNull()
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("role", .text)
                t.column("isSystem", .boolean).notNull().defaults(to: false)
                t.column("parentId", .integer).references("folder", onDelete: .setNull)
                t.uniqueKey(["accountId", "providerId"])
            }
            try db.create(index: "folder_on_role", on: "folder", columns: ["role"])

            try db.create(table: "conversation") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.column("providerThreadId", .text).notNull()
                t.column("subject", .text).notNull().defaults(to: "")
                t.column("snippet", .text).notNull().defaults(to: "")
                t.column("firstMessageDate", .double).notNull()
                t.column("lastMessageDate", .double).notNull()
                t.column("messageCount", .integer).notNull().defaults(to: 0)
                t.column("unreadCount", .integer).notNull().defaults(to: 0)
                t.column("hasAttachments", .boolean).notNull().defaults(to: false)
                t.column("isStarred", .boolean).notNull().defaults(to: false)
                t.column("isFlagged", .boolean).notNull().defaults(to: false)
                t.column("participants", .jsonText).notNull().defaults(to: "[]")
                t.column("lastSender", .jsonText)
                t.column("lastMessageIsFromMe", .boolean).notNull().defaults(to: false)
                t.column("lastInboundDate", .double)
                t.column("lastOutboundDate", .double)
                t.uniqueKey(["accountId", "providerThreadId"])
            }
            try db.create(index: "conversation_on_date", on: "conversation", columns: ["lastMessageDate"])
            try db.create(index: "conversation_on_account_date", on: "conversation", columns: ["accountId", "lastMessageDate"])

            try db.create(table: "message") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.belongsTo("conversation", onDelete: .cascade).notNull()
                t.column("providerMessageId", .text).notNull()
                t.column("providerThreadId", .text).notNull()
                t.column("rfc822MessageId", .text)
                t.column("inReplyTo", .text)
                t.column("references", .jsonText).notNull().defaults(to: "[]")
                t.column("fromName", .text)
                t.column("fromAddress", .text)
                t.column("toRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("ccRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("bccRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("replyTo", .jsonText).notNull().defaults(to: "[]")
                t.column("subject", .text).notNull().defaults(to: "")
                t.column("snippet", .text).notNull().defaults(to: "")
                t.column("bodyText", .text)
                t.column("sanitizedHTMLPath", .text)
                t.column("internalDate", .double).notNull()
                t.column("isRead", .boolean).notNull().defaults(to: false)
                t.column("isStarred", .boolean).notNull().defaults(to: false)
                t.column("isFlagged", .boolean).notNull().defaults(to: false)
                t.column("isDraft", .boolean).notNull().defaults(to: false)
                t.column("isFromMe", .boolean).notNull().defaults(to: false)
                t.column("hasAttachments", .boolean).notNull().defaults(to: false)
                t.column("sizeBytes", .integer)
                t.column("headers", .jsonText).notNull().defaults(to: "[]")
                t.uniqueKey(["accountId", "providerMessageId"])
            }
            try db.create(index: "message_on_conversation_date", on: "message", columns: ["conversationId", "internalDate"])
            try db.create(index: "message_on_date", on: "message", columns: ["internalDate"])
            try db.create(index: "message_on_account_date", on: "message", columns: ["accountId", "internalDate"])

            // Label/folder membership. Gmail: many per message; Outlook: one.
            try db.create(table: "messageFolder") { t in
                t.belongsTo("message", onDelete: .cascade).notNull()
                t.belongsTo("folder", onDelete: .cascade).notNull()
                t.primaryKey(["messageId", "folderId"])
            }
            try db.create(index: "messageFolder_on_folder", on: "messageFolder", columns: ["folderId"])

            // Denormalized conversation <-> folder index so mailbox lists are a single index range scan.
            try db.create(table: "conversationFolder") { t in
                t.belongsTo("conversation", onDelete: .cascade).notNull()
                t.belongsTo("folder", onDelete: .cascade).notNull()
                t.column("accountId", .text).notNull()
                t.column("role", .text)
                t.column("lastMessageDate", .double).notNull()
                t.primaryKey(["conversationId", "folderId"])
            }
            try db.create(index: "conversationFolder_on_folder_date", on: "conversationFolder", columns: ["folderId", "lastMessageDate"])
            try db.create(index: "conversationFolder_on_role_date", on: "conversationFolder", columns: ["role", "lastMessageDate"])

            try db.create(table: "attachment") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.belongsTo("message", onDelete: .cascade).notNull()
                t.column("providerAttachmentId", .text).notNull()
                t.column("filename", .text).notNull()
                t.column("mimeType", .text).notNull()
                t.column("sizeBytes", .integer).notNull().defaults(to: 0)
                t.column("contentId", .text)
                t.column("isInline", .boolean).notNull().defaults(to: false)
                t.column("downloadState", .text).notNull().defaults(to: AttachmentDownloadState.notDownloaded.rawValue)
                t.column("localPath", .text)
                t.column("downloadedAt", .double)
                t.column("lastError", .text)
                t.uniqueKey(["messageId", "providerAttachmentId"])
            }

            try db.create(table: "draft") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.column("kind", .text).notNull()
                t.column("conversationId", .integer).references("conversation", onDelete: .setNull)
                t.column("replyToMessageId", .integer).references("message", onDelete: .setNull)
                t.column("providerDraftId", .text)
                t.column("clientSendId", .text).notNull().unique()
                t.column("toRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("ccRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("bccRecipients", .jsonText).notNull().defaults(to: "[]")
                t.column("subject", .text).notNull().defaults(to: "")
                t.column("bodyText", .text).notNull().defaults(to: "")
                t.column("bodyHTML", .text)
                t.column("attachments", .jsonText).notNull().defaults(to: "[]")
                t.column("sendState", .text).notNull()
                t.column("lastError", .text)
                t.column("createdAt", .double).notNull()
                t.column("updatedAt", .double).notNull()
            }

            try db.create(table: "syncState") { t in
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.column("scope", .text).notNull().defaults(to: "")
                t.column("kind", .text).notNull()
                t.column("cursor", .text).notNull()
                t.column("updatedAt", .double).notNull()
                t.column("lastFullSyncAt", .double)
                t.primaryKey(["accountId", "scope"])
            }
        }

        migrator.registerMigration("v2_fullTextSearch") { db in
            // Self-contained FTS5 table keyed by message.id (rowid). Rows are written
            // explicitly by the store (`SearchIndex.reindex`) whenever a message or its
            // attachments change; deletes are handled by trigger so cascades
            // (conversation/account removal) never leave orphans.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE message_fts USING fts5(
                    subject, sender, toRecipients, ccRecipients, bccRecipients, body, attachmentNames,
                    tokenize = 'unicode61 remove_diacritics 2',
                    prefix = '2 3'
                );
                CREATE TRIGGER message_fts_after_delete AFTER DELETE ON message BEGIN
                    DELETE FROM message_fts WHERE rowid = old.id;
                END;
                """)
        }

        migrator.registerMigration("v3_listIndexes") { db in
            // Keyset pagination orders by (lastMessageDate DESC, conversationId DESC); the v1
            // indexes lacked the tiebreaker, forcing a temp B-tree sort of every older row.
            try db.execute(sql: """
                DROP INDEX conversationFolder_on_folder_date;
                DROP INDEX conversationFolder_on_role_date;
                CREATE INDEX conversationFolder_on_folder_date ON conversationFolder(folderId, lastMessageDate, conversationId);
                CREATE INDEX conversationFolder_on_role_date ON conversationFolder(role, lastMessageDate, conversationId);
                CREATE INDEX conversationFolder_on_account_role_date ON conversationFolder(accountId, role, lastMessageDate, conversationId);
                """)
            // Denormalized unread flag so sidebar counts are a covering-index count.
            try db.alter(table: "conversationFolder") { t in
                t.add(column: "isUnread", .boolean).notNull().defaults(to: false)
            }
            try db.execute(sql: """
                UPDATE conversationFolder SET isUnread =
                    (SELECT c.unreadCount > 0 FROM conversation c WHERE c.id = conversationFolder.conversationId);
                CREATE INDEX conversationFolder_on_unread ON conversationFolder(isUnread, accountId, folderId);
                """)
        }

        migrator.registerMigration("v4_semanticIndex") { db in
            // On-device embedding per message (`SemanticIndex`). `modelId` names the model and
            // text pipeline: rows from another model are stale and get rebuilt. Rows go away with
            // their message (cascade, including account removal), and the trigger drops a row
            // when the embedded text changes so the indexer re-embeds it.
            try db.execute(sql: """
                CREATE TABLE messageEmbedding (
                    messageId INTEGER PRIMARY KEY NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    modelId TEXT NOT NULL,
                    vector BLOB NOT NULL
                );
                CREATE TRIGGER messageEmbedding_invalidate
                AFTER UPDATE OF subject, snippet, bodyText, fromName, fromAddress ON message
                WHEN old.subject IS NOT new.subject OR old.snippet IS NOT new.snippet OR old.bodyText IS NOT new.bodyText
                  OR old.fromName IS NOT new.fromName OR old.fromAddress IS NOT new.fromAddress
                BEGIN
                    DELETE FROM messageEmbedding WHERE messageId = new.id;
                END;
                """)
        }

        migrator.registerMigration("v4_sendIdentitiesAndContacts") { db in
            try AccountSchema.createSendIdentities(db)
            try AccountSchema.createContacts(db)
        }

        // Named rather than numbered so it can't collide with migrations added on other branches.
        migrator.registerMigration("v_snooze") { db in
            // Local snooze. Keyed by the provider thread (not the conversation row) so a
            // conversation that sync drops and re-creates keeps its snooze. `returnedAt` is set
            // when the snooze fires; the row then keeps the conversation sorted at its return
            // time until newer mail arrives (see `MailWriter.refreshConversations`).
            try db.create(table: "snooze") { t in
                t.belongsTo("account", onDelete: .cascade).notNull()
                t.column("providerThreadId", .text).notNull()
                t.column("until", .double).notNull()
                t.column("snoozedAt", .double).notNull()
                t.column("returnedAt", .double)
                t.primaryKey(["accountId", "providerThreadId"])
            }
            try db.execute(sql: "CREATE INDEX snooze_on_pending_until ON snooze(until) WHERE returnedAt IS NULL")
        }

        return migrator
    }
}
