import CentralCore
import Foundation
import GRDB

/// Write-side helpers. Every function expects to run inside a write transaction.
enum MailWriter {
    static let jsonEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return e
    }()

    static func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try jsonEncoder.encode(value), as: UTF8.self)
    }

    // MARK: Upsert

    static func upsert(_ db: Database, messages inputs: [RemoteMessage], accountID: AccountID, root: URL) throws -> [MessageRowID] {
        guard let account = try Account.fetchOne(db, key: accountID) else { throw CentralStoreError.accountNotFound(accountID) }
        let own = account.ownAddresses
        let defaultKind: FolderKind = account.provider == .gmail ? .label : .folder
        var folderCache = try Dictionary(
            Row.fetchAll(db, sql: "SELECT providerId, id FROM folder WHERE accountId = ?", arguments: [accountID])
                .map { ($0["providerId"] as String, $0["id"] as FolderRowID) },
            uniquingKeysWith: { a, _ in a })
        var conversationCache: [String: ConversationRowID] = [:]
        var touchedConversations = Set<ConversationRowID>()
        var ids: [MessageRowID] = []
        ids.reserveCapacity(inputs.count)

        for input in inputs {
            // Conversation
            let conversationID: ConversationRowID
            if let cached = conversationCache[input.providerThreadId] {
                conversationID = cached
            } else if let existing = try ConversationRowID.fetchOne(
                db.cachedStatement(sql: "SELECT id FROM conversation WHERE accountId = ? AND providerThreadId = ?"),
                arguments: [accountID, input.providerThreadId]) {
                conversationID = existing
            } else {
                try db.cachedStatement(sql: """
                    INSERT INTO conversation (accountId, providerThreadId, subject, firstMessageDate, lastMessageDate)
                    VALUES (?, ?, ?, ?, ?)
                    """).execute(arguments: [accountID, input.providerThreadId, input.subject,
                                             input.internalDate.timeIntervalSince1970, input.internalDate.timeIntervalSince1970])
                conversationID = db.lastInsertedRowID
            }
            conversationCache[input.providerThreadId] = conversationID
            touchedConversations.insert(conversationID)

            // Message
            let existing = try Message.filter(Column("accountId") == accountID && Column("providerMessageId") == input.providerMessageId).fetchOne(db)
            if let existing, existing.conversationId != conversationID {
                touchedConversations.insert(existing.conversationId)
            }
            let isFromMe = input.from.map { own.contains($0.address.lowercased()) } ?? false
            var message = Message(
                id: existing?.id, accountId: accountID, conversationId: conversationID,
                providerMessageId: input.providerMessageId, providerThreadId: input.providerThreadId,
                rfc822MessageId: input.rfc822MessageId, inReplyTo: input.inReplyTo, references: input.references,
                fromName: input.from?.name, fromAddress: input.from?.address,
                toRecipients: input.to, ccRecipients: input.cc, bccRecipients: input.bcc, replyTo: input.replyTo,
                subject: input.subject, snippet: input.snippet, bodyText: input.bodyText ?? existing?.bodyText,
                sanitizedHTMLPath: existing?.sanitizedHTMLPath, internalDate: input.internalDate,
                isRead: input.isRead, isStarred: input.isStarred, isFlagged: input.isFlagged, isDraft: input.isDraft,
                isFromMe: isFromMe, hasAttachments: input.attachments.contains { !$0.isInline },
                sizeBytes: input.sizeBytes, headers: input.headers)
            if existing == nil {
                try message.insert(db)
                try ContactIndex.record(db, message: message)
            } else {
                try message.update(db)
            }
            let messageID = message.id!
            ids.append(messageID)

            // Membership
            var folderIDs: [FolderRowID] = []
            for providerID in input.folderProviderIds {
                if let id = folderCache[providerID] {
                    folderIDs.append(id)
                } else {
                    var placeholder = Folder(accountId: accountID, providerId: providerID, name: providerID, kind: defaultKind)
                    try placeholder.insert(db)
                    folderCache[providerID] = placeholder.id!
                    folderIDs.append(placeholder.id!)
                }
            }
            if existing != nil {
                try db.cachedStatement(sql: "DELETE FROM messageFolder WHERE messageId = ?").execute(arguments: [messageID])
            }
            for folderID in Set(folderIDs) {
                try db.cachedStatement(sql: "INSERT OR IGNORE INTO messageFolder (messageId, folderId) VALUES (?, ?)")
                    .execute(arguments: [messageID, folderID])
            }

            // Attachments (preserve cached content for unchanged provider ids)
            try upsertAttachments(db, input.attachments, messageID: messageID, accountID: accountID, isNew: existing == nil, root: root)

            try SearchIndex.reindex(db, message: message)
        }
        try refreshConversations(db, ids: touchedConversations)
        return ids
    }

    static func upsertAttachments(_ db: Database, _ inputs: [RemoteAttachment], messageID: MessageRowID, accountID: AccountID, isNew: Bool, root: URL) throws {
        var keep = Set<String>()
        for input in inputs {
            keep.insert(input.providerAttachmentId)
            try db.cachedStatement(sql: """
                INSERT INTO attachment (accountId, messageId, providerAttachmentId, filename, mimeType, sizeBytes, contentId, isInline)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (messageId, providerAttachmentId) DO UPDATE SET
                    filename = excluded.filename, mimeType = excluded.mimeType, sizeBytes = excluded.sizeBytes,
                    contentId = excluded.contentId, isInline = excluded.isInline
                """).execute(arguments: [accountID, messageID, input.providerAttachmentId, input.filename,
                                         input.mimeType, input.sizeBytes, input.contentId, input.isInline])
        }
        guard !isNew else { return }
        let stale = try Attachment.filter(Column("messageId") == messageID).fetchAll(db)
            .filter { !keep.contains($0.providerAttachmentId) }
        for attachment in stale {
            AttachmentFiles.removeCachedFile(attachment, root: root)
            _ = try attachment.delete(db)
        }
    }

    // MARK: Delete

    static func delete(_ db: Database, messageIDs: [MessageRowID], root: URL) throws {
        guard !messageIDs.isEmpty else { return }
        var conversations = Set<ConversationRowID>()
        for id in messageIDs {
            guard let message = try Message.fetchOne(db, key: id) else { continue }
            conversations.insert(message.conversationId)
            for attachment in try Attachment.filter(Column("messageId") == id).fetchAll(db) {
                AttachmentFiles.removeCachedFile(attachment, root: root)
            }
            if let path = message.sanitizedHTMLPath {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(path))
            }
            _ = try message.delete(db)
        }
        try refreshConversations(db, ids: conversations)
    }

    // MARK: Flags & membership

    static func updateFlags(_ db: Database, messageIDs: [MessageRowID], change: FlagChange) throws {
        guard !messageIDs.isEmpty else { return }
        var sets: [String] = []
        var args: [any DatabaseValueConvertible] = []
        if let v = change.read { sets.append("isRead = ?"); args.append(v) }
        if let v = change.starred { sets.append("isStarred = ?"); args.append(v) }
        if let v = change.flagged { sets.append("isFlagged = ?"); args.append(v) }
        guard !sets.isEmpty else { return }
        for chunk in messageIDs.chunked(500) {
            let placeholders = databaseQuestionMarks(count: chunk.count)
            try db.execute(sql: "UPDATE message SET \(sets.joined(separator: ", ")) WHERE id IN (\(placeholders))",
                           arguments: StatementArguments(args + chunk.map { $0 as any DatabaseValueConvertible }))
        }
        try refreshConversations(db, ids: conversationIDs(db, messageIDs: messageIDs))
    }

    static func changeFolders(_ db: Database, messageIDs: [MessageRowID], add: [FolderRowID], remove: [FolderRowID]) throws {
        for messageID in messageIDs {
            for folderID in add {
                try db.cachedStatement(sql: "INSERT OR IGNORE INTO messageFolder (messageId, folderId) VALUES (?, ?)")
                    .execute(arguments: [messageID, folderID])
            }
            for folderID in remove {
                try db.cachedStatement(sql: "DELETE FROM messageFolder WHERE messageId = ? AND folderId = ?")
                    .execute(arguments: [messageID, folderID])
            }
        }
        try refreshConversations(db, ids: conversationIDs(db, messageIDs: messageIDs))
    }

    static func setFolders(_ db: Database, messageIDs: [MessageRowID], folderIDs: [FolderRowID]) throws {
        for messageID in messageIDs {
            try db.cachedStatement(sql: "DELETE FROM messageFolder WHERE messageId = ?").execute(arguments: [messageID])
        }
        try changeFolders(db, messageIDs: messageIDs, add: folderIDs, remove: [])
    }

    static func resolveFolders(_ db: Database, providerIDs: [String], accountID: AccountID, createMissing: Bool = true) throws -> [FolderRowID] {
        guard let account = try Account.fetchOne(db, key: accountID) else { throw CentralStoreError.accountNotFound(accountID) }
        var result: [FolderRowID] = []
        for providerID in providerIDs {
            if let id = try FolderRowID.fetchOne(db, sql: "SELECT id FROM folder WHERE accountId = ? AND providerId = ?", arguments: [accountID, providerID]) {
                result.append(id)
            } else if createMissing {
                var folder = Folder(accountId: accountID, providerId: providerID, name: providerID,
                                    kind: account.provider == .gmail ? .label : .folder)
                try folder.insert(db)
                result.append(folder.id!)
            }
        }
        return result
    }

    static func recomputeFromMe(_ db: Database, account: Account) throws {
        let own = Array(account.ownAddresses)
        try db.execute(sql: """
            UPDATE message SET isFromMe = (lower(fromAddress) IN (\(databaseQuestionMarks(count: own.count))))
            WHERE accountId = ?
            """, arguments: StatementArguments(own + [account.id]))
        let ids = try ConversationRowID.fetchAll(db, sql: "SELECT id FROM conversation WHERE accountId = ?", arguments: [account.id])
        try refreshConversations(db, ids: Set(ids))
    }

    static func conversationIDs(_ db: Database, messageIDs: [MessageRowID]) throws -> Set<ConversationRowID> {
        var result = Set<ConversationRowID>()
        for chunk in messageIDs.chunked(500) {
            let ids = try ConversationRowID.fetchAll(db, sql: "SELECT DISTINCT conversationId FROM message WHERE id IN (\(databaseQuestionMarks(count: chunk.count)))",
                                                  arguments: StatementArguments(chunk))
            result.formUnion(ids)
        }
        return result
    }

    // MARK: Conversation aggregates

    /// Re-derives conversation aggregates and folder index rows from member messages.
    /// Conversations left without messages are deleted.
    static func refreshConversations(_ db: Database, ids: Set<ConversationRowID>) throws {
        for id in ids {
            guard let agg = try Row.fetchOne(db.cachedStatement(sql: """
                SELECT COUNT(*) AS n,
                       TOTAL(isRead = 0 AND isDraft = 0) AS unread,
                       MAX(hasAttachments) AS att, MAX(isStarred) AS star, MAX(isFlagged) AS flag,
                       MIN(internalDate) AS first, MAX(internalDate) AS last,
                       MAX(CASE WHEN isDraft = 0 AND isFromMe = 0 THEN internalDate END) AS lastIn,
                       MAX(CASE WHEN isDraft = 0 AND isFromMe = 1 THEN internalDate END) AS lastOut
                FROM message WHERE conversationId = ?
                """), arguments: [id]) else { continue }
            let count: Int = agg["n"]
            if count == 0 {
                try db.cachedStatement(sql: "DELETE FROM conversation WHERE id = ?").execute(arguments: [id])
                continue
            }
            let latest = try Row.fetchOne(db.cachedStatement(sql: """
                SELECT fromName, fromAddress, snippet, isFromMe, isDraft FROM message
                WHERE conversationId = ? ORDER BY isDraft ASC, internalDate DESC, id DESC LIMIT 1
                """), arguments: [id])!
            let subject = try String.fetchOne(db.cachedStatement(sql: """
                SELECT subject FROM message WHERE conversationId = ? ORDER BY internalDate ASC, id ASC LIMIT 1
                """), arguments: [id]) ?? ""
            let participants = try Row.fetchAll(db.cachedStatement(sql: """
                SELECT fromName, fromAddress FROM message
                WHERE conversationId = ? AND fromAddress IS NOT NULL
                GROUP BY lower(fromAddress) ORDER BY MIN(internalDate) LIMIT 8
                """), arguments: [id]).map { EmailAddress(name: $0["fromName"], address: $0["fromAddress"]) }
            let lastSender: EmailAddress? = (latest["fromAddress"] as String?).map { EmailAddress(name: latest["fromName"], address: $0) }
            let latestIsDraft: Bool = latest["isDraft"]
            let lastIsFromMe: Bool = !latestIsDraft && (latest["isFromMe"] as Bool)
            // A conversation back from snooze sorts at its return time until newer mail arrives.
            let returnedAt = try Double.fetchOne(db.cachedStatement(sql: """
                SELECT s.returnedAt FROM conversation c
                JOIN snooze s ON s.accountId = c.accountId AND s.providerThreadId = c.providerThreadId
                WHERE c.id = ? AND s.returnedAt IS NOT NULL
                """), arguments: [id])
            let lastDate: Double = max(agg["last"], returnedAt ?? -.infinity)
            let unread = Int(agg["unread"] as Double)

            try db.cachedStatement(sql: """
                UPDATE conversation SET subject = ?, snippet = ?, firstMessageDate = ?, lastMessageDate = ?,
                    messageCount = ?, unreadCount = ?, hasAttachments = ?, isStarred = ?, isFlagged = ?,
                    participants = ?, lastSender = ?, lastMessageIsFromMe = ?, lastInboundDate = ?, lastOutboundDate = ?
                WHERE id = ?
                """).execute(arguments: [
                    subject, latest["snippet"] as String, agg["first"] as Double, lastDate,
                    count, unread, agg["att"] as Bool, agg["star"] as Bool, agg["flag"] as Bool,
                    try json(participants), try lastSender.map(json), lastIsFromMe,
                    agg["lastIn"] as Double?, agg["lastOut"] as Double?, id,
                ])

            try db.cachedStatement(sql: "DELETE FROM conversationFolder WHERE conversationId = ?").execute(arguments: [id])
            try db.cachedStatement(sql: """
                INSERT INTO conversationFolder (conversationId, folderId, accountId, role, lastMessageDate, isUnread)
                SELECT DISTINCT ?, f.id, f.accountId, f.role, ?, ?
                FROM message m JOIN messageFolder mf ON mf.messageId = m.id JOIN folder f ON f.id = mf.folderId
                WHERE m.conversationId = ?
                """).execute(arguments: [id, lastDate, unread > 0, id])
        }
    }
}

extension Array {
    func chunked(_ size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0 ..< Swift.min($0 + size, count)] }
    }
}
