import CentralCore
import Foundation
import GRDB

/// Local-first mail store: SQLite (WAL) via a GRDB `DatabasePool`, FTS5 search index
/// and an on-disk cache for attachments and sanitized HTML bodies.
///
/// All API is `async` and runs on GRDB's reader/writer queues, never the caller's actor,
/// so it is safe to call from `@MainActor` UI code. Readers never block the writer.
///
/// Directory layout under `rootURL`:
/// ```
/// central.sqlite (+ -wal, -shm)
/// accounts/<accountId>/attachments/<attachmentId>/<filename>
/// accounts/<accountId>/bodies/<messageId>.html
/// ```
public final class CentralStore: Sendable {
    public let rootURL: URL
    let dbPool: DatabasePool

    /// Opens (creating if needed) the store in `directory` and runs pending migrations.
    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.rootURL = directory
        var config = Configuration()
        config.label = "CentralStore"
        config.foreignKeysEnabled = true
        config.maximumReaderCount = 4
        config.prepareDatabase { db in
            // WAL is set by DatabasePool; NORMAL is durable across app crashes in WAL mode.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        let path = directory.appendingPathComponent("central.sqlite").path
        self.dbPool = try DatabasePool(path: path, configuration: config)
        try CentralSchema.migrator.migrate(dbPool)
    }

    /// A store in a fresh temporary directory (tests, previews, benchmarks).
    public static func temporary() throws -> CentralStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CentralStore-\(UUID().uuidString)", isDirectory: true)
        return try CentralStore(directory: dir)
    }

    /// Identifiers of migrations applied to the database, in order.
    public func appliedMigrations() async throws -> [String] {
        try await dbPool.read { db in try CentralSchema.migrator.appliedIdentifiers(db).sorted() }
    }

    /// Truncates the WAL and optimizes the FTS index. Call when idle (e.g. after initial sync).
    public func optimize() async throws {
        try await dbPool.write { db in
            try db.execute(sql: "INSERT INTO message_fts(message_fts) VALUES('optimize')")
            try db.execute(sql: "PRAGMA optimize")
        }
        _ = try await dbPool.writeWithoutTransaction { db in
            try db.checkpoint(.truncate)
        }
    }

    // MARK: - Paths

    func accountDirectory(_ accountID: AccountID) -> URL {
        rootURL.appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(accountID.rawValue, isDirectory: true)
    }

    func absoluteURL(forRelativePath path: String) -> URL {
        rootURL.appendingPathComponent(path)
    }
}

// MARK: - Accounts

extension CentralStore {
    @discardableResult
    public func addAccount(_ account: Account) async throws -> Account {
        try await dbPool.write { db in
            var account = account
            try account.insert(db)
            return account
        }
    }

    public func accounts() async throws -> [Account] {
        try await dbPool.read { db in
            try Account.order(Column("sortOrder"), Column("createdAt")).fetchAll(db)
        }
    }

    public func account(id: AccountID) async throws -> Account? {
        try await dbPool.read { db in try Account.fetchOne(db, key: id) }
    }

    public func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        observe { db in try Account.order(Column("sortOrder"), Column("createdAt")).fetchAll(db) }
    }

    /// Updates account metadata. If aliases or the address changed, `isFromMe` and reply
    /// status are recomputed for all of the account's messages.
    public func updateAccount(_ account: Account) async throws {
        try await dbPool.write { db in
            guard let old = try Account.fetchOne(db, key: account.id) else {
                throw CentralStoreError.accountNotFound(account.id)
            }
            try account.update(db)
            if old.ownAddresses != account.ownAddresses {
                try MailWriter.recomputeFromMe(db, account: account)
            }
        }
    }

    /// Deletes every local row belonging to the account (cascade) and its cached files.
    public func removeAccount(id: AccountID) async throws {
        try await dbPool.write { db in
            // FTS rows are removed by the message delete trigger (which also fires for cascades);
            // delete messages explicitly first so the work is bounded and observable.
            try db.execute(sql: "DELETE FROM message WHERE accountId = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM account WHERE id = ?", arguments: [id])
        }
        let dir = accountDirectory(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

// MARK: - Folders

extension CentralStore {
    /// Inserts or updates folders by provider id. Returns stored folders in input order.
    @discardableResult
    public func upsertFolders(_ folders: [RemoteFolder], accountID: AccountID) async throws -> [Folder] {
        try await dbPool.write { db in
            guard try Account.exists(db, key: accountID) else { throw CentralStoreError.accountNotFound(accountID) }
            var result: [Folder] = []
            for input in folders {
                var folder = try Folder.filter(Column("accountId") == accountID && Column("providerId") == input.providerId).fetchOne(db)
                    ?? Folder(accountId: accountID, providerId: input.providerId, name: input.name, kind: input.kind)
                folder.name = input.name
                folder.kind = input.kind
                folder.role = input.role
                folder.isSystem = input.isSystem
                try folder.save(db)
                result.append(folder)
            }
            // Resolve parents after all folders exist.
            for (index, input) in folders.enumerated() {
                let parentId: FolderRowID? = try input.parentProviderId.flatMap { pid in
                    try FolderRowID.fetchOne(db, sql: "SELECT id FROM folder WHERE accountId = ? AND providerId = ?", arguments: [accountID, pid])
                }
                if result[index].parentId != parentId {
                    result[index].parentId = parentId
                    try result[index].update(db)
                }
            }
            return result
        }
    }

    public func folders(accountID: AccountID) async throws -> [Folder] {
        try await dbPool.read { db in
            try Folder.filter(Column("accountId") == accountID)
                .order(Column("isSystem").desc, Column("name").collating(.localizedCaseInsensitiveCompare))
                .fetchAll(db)
        }
    }

    public func folder(id: FolderRowID) async throws -> Folder? {
        try await dbPool.read { db in try Folder.fetchOne(db, key: id) }
    }

    public func folder(role: FolderRole, accountID: AccountID) async throws -> Folder? {
        try await dbPool.read { db in
            try Folder.filter(Column("accountId") == accountID && Column("role") == role).fetchOne(db)
        }
    }

    /// Deletes a folder/label and its memberships; conversations are re-derived.
    public func deleteFolder(id: FolderRowID) async throws {
        try await dbPool.write { db in
            let conversations = try ConversationRowID.fetchAll(db, sql: "SELECT conversationId FROM conversationFolder WHERE folderId = ?", arguments: [id])
            _ = try Folder.deleteOne(db, key: id)
            try MailWriter.refreshConversations(db, ids: Set(conversations))
        }
    }

    /// Number of unread conversations per folder (for the sidebar).
    public func unreadConversationCounts(accountID: AccountID? = nil) async throws -> [FolderRowID: Int] {
        try await dbPool.read { db in try MailReader.unreadCounts(db, accountID: accountID) }
    }

    public func observeUnreadConversationCounts(accountID: AccountID? = nil) -> AsyncThrowingStream<[FolderRowID: Int], any Error> {
        observe { db in try MailReader.unreadCounts(db, accountID: accountID) }
    }
}

// MARK: - Messages

extension CentralStore {
    /// Inserts or updates messages by provider id in one transaction: resolves/creates
    /// conversations, replaces label membership, upserts attachment metadata (keeping
    /// download state), updates the FTS index and re-derives conversation aggregates.
    @discardableResult
    public func upsertMessages(_ messages: [RemoteMessage], accountID: AccountID) async throws -> [MessageRowID] {
        let root = rootURL
        return try await dbPool.write { db in try MailWriter.upsert(db, messages: messages, accountID: accountID, root: root) }
    }

    public func deleteMessages(ids: [MessageRowID]) async throws {
        let root = rootURL
        try await dbPool.write { db in try MailWriter.delete(db, messageIDs: ids, root: root) }
    }

    public func deleteMessages(providerIDs: [String], accountID: AccountID) async throws {
        let root = rootURL
        try await dbPool.write { db in
            let ids = try MailReader.messageIDs(db, providerIDs: providerIDs, accountID: accountID)
            try MailWriter.delete(db, messageIDs: Array(ids.values), root: root)
        }
    }

    /// Maps provider message ids to local ids (missing ids are omitted).
    public func messageIDs(providerIDs: [String], accountID: AccountID) async throws -> [String: MessageRowID] {
        try await dbPool.read { db in try MailReader.messageIDs(db, providerIDs: providerIDs, accountID: accountID) }
    }

    public func message(id: MessageRowID) async throws -> Message? {
        try await dbPool.read { db in try Message.fetchOne(db, key: id) }
    }

    public func messages(conversationID: ConversationRowID) async throws -> [Message] {
        try await dbPool.read { db in try MailReader.messages(db, conversationID: conversationID) }
    }

    public func observeMessages(conversationID: ConversationRowID) -> AsyncThrowingStream<[Message], any Error> {
        observe { db in try MailReader.messages(db, conversationID: conversationID) }
    }

    public func folders(messageID: MessageRowID) async throws -> [Folder] {
        try await dbPool.read { db in
            try Folder.fetchAll(db, sql: """
                SELECT folder.* FROM folder JOIN messageFolder mf ON mf.folderId = folder.id
                WHERE mf.messageId = ? ORDER BY folder.name
                """, arguments: [messageID])
        }
    }

    public func updateFlags(messageIDs: [MessageRowID], _ change: FlagChange) async throws {
        try await dbPool.write { db in try MailWriter.updateFlags(db, messageIDs: messageIDs, change: change) }
    }

    /// Applies a flag change to every message of the given conversations.
    public func updateFlags(conversationIDs: [ConversationRowID], _ change: FlagChange) async throws {
        try await dbPool.write { db in
            let ids = try MailReader.messageIDs(db, conversationIDs: conversationIDs)
            try MailWriter.updateFlags(db, messageIDs: ids, change: change)
        }
    }

    /// Adds labels/folders to messages (Gmail "apply label").
    public func addFolders(_ folderIDs: [FolderRowID], toMessages messageIDs: [MessageRowID]) async throws {
        try await dbPool.write { db in try MailWriter.changeFolders(db, messageIDs: messageIDs, add: folderIDs, remove: []) }
    }

    /// Removes labels/folders from messages (Gmail "archive" = remove INBOX).
    public func removeFolders(_ folderIDs: [FolderRowID], fromMessages messageIDs: [MessageRowID]) async throws {
        try await dbPool.write { db in try MailWriter.changeFolders(db, messageIDs: messageIDs, add: [], remove: folderIDs) }
    }

    /// Replaces all membership of the messages with `folderIDs` (Outlook "move").
    public func setFolders(_ folderIDs: [FolderRowID], forMessages messageIDs: [MessageRowID]) async throws {
        try await dbPool.write { db in try MailWriter.setFolders(db, messageIDs: messageIDs, folderIDs: folderIDs) }
    }

    /// Applies provider label deltas by provider ids (Gmail history `labelsAdded/Removed`).
    public func applyLabelChanges(
        accountID: AccountID, providerMessageID: String, added: [String], removed: [String]
    ) async throws {
        try await dbPool.write { db in
            guard let id = try MailReader.messageIDs(db, providerIDs: [providerMessageID], accountID: accountID)[providerMessageID] else { return }
            let add = try MailWriter.resolveFolders(db, providerIDs: added, accountID: accountID)
            let remove = try MailWriter.resolveFolders(db, providerIDs: removed, accountID: accountID, createMissing: false)
            try MailWriter.changeFolders(db, messageIDs: [id], add: add, remove: remove)
        }
    }

    // MARK: Bodies

    /// Writes already-sanitized HTML for a message to the body cache and records its path.
    public func storeSanitizedHTML(_ html: String, messageID: MessageRowID) async throws {
        let root = rootURL
        try await dbPool.write { db in
            guard var message = try Message.fetchOne(db, key: messageID) else { throw CentralStoreError.messageNotFound(messageID) }
            let relative = "accounts/\(message.accountId)/bodies/\(messageID).html"
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(html.utf8).write(to: url, options: .atomic)
            message.sanitizedHTMLPath = relative
            try message.update(db, columns: ["sanitizedHTMLPath"])
        }
    }

    public func sanitizedHTML(messageID: MessageRowID) async throws -> String? {
        let root = rootURL
        return try await dbPool.read { db -> String? in
            guard let path = try String.fetchOne(db, sql: "SELECT sanitizedHTMLPath FROM message WHERE id = ?", arguments: [messageID]) else { return nil }
            return try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
    }
}

// MARK: - Conversations

extension CentralStore {
    public func conversations(in scope: MailboxScope, limit: Int = 100, after cursor: ConversationCursor? = nil) async throws -> [Conversation] {
        try await dbPool.read { db in try MailReader.conversations(db, scope: scope, limit: limit, after: cursor) }
    }

    /// Emits the first `limit` conversations of a mailbox now and after every relevant change.
    public func observeConversations(in scope: MailboxScope, limit: Int = 100) -> AsyncThrowingStream<[Conversation], any Error> {
        observe { db in try MailReader.conversations(db, scope: scope, limit: limit, after: nil) }
    }

    public func conversation(id: ConversationRowID) async throws -> Conversation? {
        try await dbPool.read { db in try Conversation.fetchOne(db, key: id) }
    }

    public func conversation(providerThreadID: String, accountID: AccountID) async throws -> Conversation? {
        try await dbPool.read { db in
            try Conversation.filter(Column("accountId") == accountID && Column("providerThreadId") == providerThreadID).fetchOne(db)
        }
    }
}

// MARK: - Observation plumbing

extension CentralStore {
    /// Bridges a GRDB `ValueObservation` into a plain `AsyncThrowingStream` so clients
    /// don't need to import GRDB. Values are fetched off the main thread and duplicates removed.
    func observe<T: Sendable & Equatable>(
        _ fetch: @escaping @Sendable (Database) throws -> T
    ) -> AsyncThrowingStream<T, any Error> {
        let observation = ValueObservation.tracking(fetch).removeDuplicates()
        let pool = dbPool
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: pool) {
                        continuation.yield(value)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
