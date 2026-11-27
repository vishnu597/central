import CentralCore
import Foundation
import GRDB

// MARK: - Provider sync batches

/// What a sync batch changed, so callers can re-overlay pending local intent and notify the UI.
public struct SyncBatchResult: Sendable, Hashable {
    /// Conversations whose messages were inserted, updated, moved or deleted.
    public var touchedConversations: Set<ConversationKey>
    public var upsertedMessageIDs: [MessageRowID]
    public init(touchedConversations: Set<ConversationKey> = [], upsertedMessageIDs: [MessageRowID] = []) {
        self.touchedConversations = touchedConversations
        self.upsertedMessageIDs = upsertedMessageIDs
    }
}

extension CentralStore {
    /// Applies one provider `SyncBatch` — upserts, deletions, folder removals and the
    /// batch's cursor — in a single transaction, so a crash can never persist a cursor
    /// without the changes it covers (or vice versa).
    ///
    /// `sanitizeHTML` turns untrusted provider HTML into what the reader may render; when
    /// `nil`, provider HTML is dropped and only the plain-text body is kept.
    @discardableResult
    public func applySyncBatch(
        _ batch: SyncBatch, accountID: AccountID, sanitizeHTML: (@Sendable (String) -> String)? = nil
    ) async throws -> SyncBatchResult {
        let root = rootURL
        return try await dbPool.write { db in
            var touched = Set<ConversationKey>()
            let key = { (thread: String) in ConversationKey(account: accountID, conversation: ConversationID(thread)) }

            // Deletions first: a message can be deleted and re-added within one Gmail history page.
            if !batch.deletedMessageIDs.isEmpty {
                let ids = try MailReader.messageIDs(db, providerIDs: batch.deletedMessageIDs, accountID: accountID)
                touched.formUnion(try Self.threads(db, messageIDs: Array(ids.values)).map(key))
                try MailWriter.delete(db, messageIDs: Array(ids.values), root: root)
            }
            if !batch.removedFromScope.isEmpty {
                touched.formUnion(try Self.removeMembership(db, providerIDs: batch.removedFromScope, folderProviderID: batch.scope,
                                                            accountID: accountID, root: root).map(key))
            }

            var upserted: [MessageRowID] = []
            if !batch.upserts.isEmpty {
                touched.formUnion(batch.upserts.map { key($0.providerThreadId) })
                // A message re-threaded by the provider leaves its old conversation.
                let existing = try MailReader.messageIDs(db, providerIDs: batch.upserts.map(\.providerMessageId), accountID: accountID)
                touched.formUnion(try Self.threads(db, messageIDs: Array(existing.values)).map(key))
                upserted = try MailWriter.upsert(db, messages: batch.upserts, accountID: accountID, root: root)
                if let sanitizeHTML {
                    for (input, id) in zip(batch.upserts, upserted) {
                        guard let html = input.bodyHTML else { continue }
                        try Self.writeHTML(db, sanitizeHTML(html), messageID: id, accountID: accountID, root: root)
                    }
                }
            }

            if let cursor = batch.cursor {
                var state = SyncState(accountId: accountID, scope: cursor.scope, kind: cursor.kind, cursor: cursor.value,
                                      lastFullSyncAt: batch.phase == .incremental ? nil : Date())
                if let previous = try SyncState.fetchOne(db, key: ["accountId": accountID, "scope": cursor.scope]) {
                    state.lastFullSyncAt = previous.lastFullSyncAt ?? state.lastFullSyncAt
                }
                try state.upsert(db)
            }
            return SyncBatchResult(touchedConversations: touched, upsertedMessageIDs: upserted)
        }
    }

    /// End of a full snapshot: removes local messages in `scope` (whole account for `""`,
    /// otherwise that folder's membership) that the snapshot did not visit.
    @discardableResult
    public func sweepSnapshot(accountID: AccountID, scope: String, seenProviderIDs: Set<String>) async throws -> Set<ConversationKey> {
        let root = rootURL
        return try await dbPool.write { db in
            let key = { (thread: String) in ConversationKey(account: accountID, conversation: ConversationID(thread)) }
            if scope.isEmpty {
                let rows = try Row.fetchAll(db, sql: "SELECT id, providerMessageId FROM message WHERE accountId = ?", arguments: [accountID])
                let unseen: [MessageRowID] = rows.compactMap { seenProviderIDs.contains($0["providerMessageId"]) ? nil : $0["id"] }
                let threads = try Self.threads(db, messageIDs: unseen)
                try MailWriter.delete(db, messageIDs: unseen, root: root)
                return Set(threads.map(key))
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.providerMessageId FROM message m
                JOIN messageFolder mf ON mf.messageId = m.id JOIN folder f ON f.id = mf.folderId
                WHERE f.accountId = ? AND f.providerId = ?
                """, arguments: [accountID, scope])
            let unseen = rows.map { $0["providerMessageId"] as String }.filter { !seenProviderIDs.contains($0) }
            return Set(try Self.removeMembership(db, providerIDs: unseen, folderProviderID: scope, accountID: accountID, root: root).map(key))
        }
    }

    /// Drops `folderProviderID` membership; messages left in no folder are deleted. Returns touched threads.
    static func removeMembership(_ db: Database, providerIDs: [String], folderProviderID: String,
                                 accountID: AccountID, root: URL) throws -> [String] {
        let ids = Array(try MailReader.messageIDs(db, providerIDs: providerIDs, accountID: accountID).values)
        guard !ids.isEmpty else { return [] }
        let threads = try threads(db, messageIDs: ids)
        if let folder = try MailWriter.resolveFolders(db, providerIDs: [folderProviderID], accountID: accountID, createMissing: false).first {
            try MailWriter.changeFolders(db, messageIDs: ids, add: [], remove: [folder])
        }
        var orphans: [MessageRowID] = []
        for chunk in ids.chunked(500) {
            orphans += try MessageRowID.fetchAll(db, sql: """
                SELECT id FROM message WHERE id IN (\(databaseQuestionMarks(count: chunk.count)))
                AND NOT EXISTS (SELECT 1 FROM messageFolder mf WHERE mf.messageId = message.id)
                """, arguments: StatementArguments(Array(chunk)))
        }
        try MailWriter.delete(db, messageIDs: orphans, root: root)
        return threads
    }

    static func threads(_ db: Database, messageIDs: [MessageRowID]) throws -> [String] {
        var result: [String] = []
        for chunk in messageIDs.chunked(500) {
            result += try String.fetchAll(db, sql: """
                SELECT DISTINCT providerThreadId FROM message WHERE id IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments(Array(chunk)))
        }
        return result
    }

    static func writeHTML(_ db: Database, _ html: String, messageID: MessageRowID, accountID: AccountID, root: URL) throws {
        let relative = "accounts/\(accountID.rawValue)/bodies/\(messageID).html"
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(html.utf8).write(to: url, options: .atomic)
        try db.execute(sql: "UPDATE message SET sanitizedHTMLPath = ? WHERE id = ?", arguments: [relative, messageID])
    }

    /// Every saved cursor for the account, in the provider-neutral shape `MailProvider.sync` takes.
    public func syncCursors(accountID: AccountID) async throws -> [SyncCursor] {
        try await syncStates(accountID: accountID).map { SyncCursor(scope: $0.scope, kind: $0.kind, value: $0.cursor) }
    }
}

// MARK: - Conversation state (optimistic mailbox actions)

extension CentralStore {
    /// The mutable slice of each conversation's state (read, starred, location, labels).
    /// Unknown keys are omitted.
    public func conversationStates(_ keys: [ConversationKey]) async throws -> [ConversationKey: ConversationState] {
        try await dbPool.read { db in
            var result: [ConversationKey: ConversationState] = [:]
            for key in keys {
                guard let row = try MailboxState.conversation(db, key) else { continue }
                result[key] = try MailboxState.state(db, conversation: row)
            }
            return result
        }
    }

    /// Optimistically applies a mailbox action to the local copy of each conversation.
    /// Conversations not stored locally are skipped.
    public func applyMailboxAction(_ action: MailboxAction, to keys: [ConversationKey]) async throws {
        let root = rootURL
        try await dbPool.write { db in
            for key in keys {
                guard let conversation = try MailboxState.conversation(db, key) else { continue }
                try MailboxState.apply(db, action, to: conversation, root: root)
            }
        }
    }

    /// Overwrites the local state of a conversation after reconciliation. `nil` removes it.
    public func replaceConversationState(_ state: ConversationState?, for key: ConversationKey) async throws {
        let root = rootURL
        try await dbPool.write { db in
            guard let conversation = try MailboxState.conversation(db, key) else { return }
            guard let state else {
                try MailWriter.delete(db, messageIDs: MailReader.messageIDs(db, conversationIDs: [conversation.id!]), root: root)
                return
            }
            let current = try MailboxState.state(db, conversation: conversation)
            var actions: [MailboxAction] = []
            if current.isRead != state.isRead { actions.append(.setRead(state.isRead)) }
            if current.isStarred != state.isStarred { actions.append(.setStarred(state.isStarred)) }
            if current.location != state.location { actions.append(.move(state.location)) }
            actions += state.labels.subtracting(current.labels).sorted().map { .addLabel($0) }
            actions += current.labels.subtracting(state.labels).sorted().map { .removeLabel($0) }
            for action in actions {
                // Re-fetch: aggregates change after each step.
                guard let fresh = try Conversation.fetchOne(db, key: conversation.id!) else { return }
                try MailboxState.apply(db, action, to: fresh, root: root)
            }
        }
    }

    /// Local row for a conversation key.
    public func conversation(key: ConversationKey) async throws -> Conversation? {
        try await conversation(providerThreadID: key.conversation.rawValue, accountID: key.account)
    }

    /// Folders/labels each conversation belongs to (for list rows and reader chrome).
    public func conversationFolders(_ ids: [ConversationRowID]) async throws -> [ConversationRowID: [Folder]] {
        try await dbPool.read { db in
            var result: [ConversationRowID: [Folder]] = [:]
            for chunk in ids.chunked(500) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT cf.conversationId AS cid, f.* FROM conversationFolder cf JOIN folder f ON f.id = cf.folderId
                    WHERE cf.conversationId IN (\(databaseQuestionMarks(count: chunk.count)))
                    """, arguments: StatementArguments(Array(chunk)))
                for row in rows { result[row["cid"], default: []].append(try Folder(row: row)) }
            }
            return result
        }
    }
}

enum MailboxState {
    static func conversation(_ db: Database, _ key: ConversationKey) throws -> Conversation? {
        try Conversation.filter(Column("accountId") == key.account && Column("providerThreadId") == key.conversation.rawValue).fetchOne(db)
    }

    static func folders(_ db: Database, conversationID: ConversationRowID) throws -> [Folder] {
        try Folder.fetchAll(db, sql: """
            SELECT f.* FROM conversationFolder cf JOIN folder f ON f.id = cf.folderId WHERE cf.conversationId = ?
            """, arguments: [conversationID])
    }

    static func state(_ db: Database, conversation: Conversation) throws -> ConversationState {
        let folders = try folders(db, conversationID: conversation.id!)
        let roles = Set(folders.compactMap(\.role))
        let location: MailboxLocation
        if roles.contains(.trash) { location = .trash }
        else if roles.contains(.spam) { location = .spam }
        else if roles.contains(.inbox) { location = .inbox }
        else if let user = folders.first(where: { $0.kind == .folder && $0.role == nil }) { location = .folder(FolderID(user.providerId)) }
        else { location = .archive }
        let labels = folders.filter { $0.kind == .label && $0.role == nil && !$0.isSystem }.map { LabelID($0.providerId) }
        return ConversationState(isRead: conversation.unreadCount == 0, isStarred: conversation.isStarred || conversation.isFlagged,
                                 location: location, labels: Set(labels))
    }

    /// Gmail system labels / Outlook well-known folder names used when the real folder
    /// hasn't synced yet (Graph accepts well-known names as move destinations).
    static let gmailRoleLabels: [FolderRole: String] = [.inbox: "INBOX", .trash: "TRASH", .spam: "SPAM"]
    static let outlookRoleFolders: [FolderRole: String] = [
        .inbox: "inbox", .trash: "deleteditems", .spam: "junkemail", .archive: "archive",
    ]

    static func roleFolder(_ db: Database, role: FolderRole, account: Account) throws -> FolderRowID? {
        if let id = try FolderRowID.fetchOne(db, sql: "SELECT id FROM folder WHERE accountId = ? AND role = ? ORDER BY isSystem DESC, id LIMIT 1",
                                             arguments: [account.id, role]) { return id }
        let isGmail = account.provider == .gmail
        guard let providerID = (isGmail ? gmailRoleLabels : outlookRoleFolders)[role] else { return nil }
        if let id = try FolderRowID.fetchOne(db, sql: "SELECT id FROM folder WHERE accountId = ? AND providerId = ?",
                                             arguments: [account.id, providerID]) {
            try db.execute(sql: "UPDATE folder SET role = ?, isSystem = 1 WHERE id = ?", arguments: [role, id])
            return id
        }
        var folder = Folder(accountId: account.id, providerId: providerID, name: providerID.capitalized,
                            kind: isGmail ? .label : .folder, role: role, isSystem: true)
        try folder.insert(db)
        return folder.id
    }

    static func apply(_ db: Database, _ action: MailboxAction, to conversation: Conversation, root: URL) throws {
        guard let account = try Account.fetchOne(db, key: conversation.accountId), let conversationID = conversation.id else { return }
        let messages = try MailReader.messages(db, conversationID: conversationID)
        let ids = messages.compactMap(\.id)
        let latest = messages.filter { !$0.isDraft }.last?.id ?? ids.last
        let isGmail = account.provider == .gmail
        switch action {
        case .setRead(true):
            try MailWriter.updateFlags(db, messageIDs: ids, change: FlagChange(read: true))
        case .setRead(false):
            // Like the providers: unread marks the newest message, not the whole thread.
            try MailWriter.updateFlags(db, messageIDs: latest.map { [$0] } ?? [], change: FlagChange(read: false))
        case .setStarred(true):
            try MailWriter.updateFlags(db, messageIDs: latest.map { [$0] } ?? [],
                                       change: isGmail ? FlagChange(starred: true) : FlagChange(starred: true, flagged: true))
        case .setStarred(false):
            try MailWriter.updateFlags(db, messageIDs: ids, change: FlagChange(starred: false, flagged: false))
        case .move(let location):
            try move(db, messageIDs: ids, messages: messages, to: location, account: account)
        case .addLabel(let label):
            guard isGmail else { return } // Outlook categories are not modelled as folders locally.
            let folders = try MailWriter.resolveFolders(db, providerIDs: [label.rawValue], accountID: account.id)
            try MailWriter.changeFolders(db, messageIDs: ids, add: folders, remove: [])
        case .removeLabel(let label):
            guard isGmail else { return }
            let folders = try MailWriter.resolveFolders(db, providerIDs: [label.rawValue], accountID: account.id, createMissing: false)
            try MailWriter.changeFolders(db, messageIDs: ids, add: [], remove: folders)
        case .deletePermanently:
            try MailWriter.delete(db, messageIDs: ids, root: root)
        }
    }

    static func move(_ db: Database, messageIDs ids: [MessageRowID], messages: [Message], to location: MailboxLocation, account: Account) throws {
        if account.provider == .gmail {
            // Locations are system labels; archive is "none of them".
            let exclusive = try [FolderRole.inbox, .trash, .spam].compactMap { try roleFolder(db, role: $0, account: account) }
            var add: [FolderRowID] = []
            switch location {
            case .inbox: add = try roleFolder(db, role: .inbox, account: account).map { [$0] } ?? []
            case .trash: add = try roleFolder(db, role: .trash, account: account).map { [$0] } ?? []
            case .spam: add = try roleFolder(db, role: .spam, account: account).map { [$0] } ?? []
            case .archive: break
            case .folder(let id): add = try MailWriter.resolveFolders(db, providerIDs: [id.rawValue], accountID: account.id)
            }
            try MailWriter.changeFolders(db, messageIDs: ids, add: add, remove: exclusive.filter { !add.contains($0) })
            return
        }
        // Outlook: every message lives in one folder; sent items and drafts stay where they are.
        let protected = Set(try FolderRowID.fetchAll(db, sql: "SELECT id FROM folder WHERE accountId = ? AND role IN ('sent', 'drafts')",
                                                     arguments: [account.id]))
        let target: FolderRowID? = switch location {
        case .inbox: try roleFolder(db, role: .inbox, account: account)
        case .archive: try roleFolder(db, role: .archive, account: account)
        case .trash: try roleFolder(db, role: .trash, account: account)
        case .spam: try roleFolder(db, role: .spam, account: account)
        case .folder(let id): try MailWriter.resolveFolders(db, providerIDs: [id.rawValue], accountID: account.id).first
        }
        guard let target else { return }
        var movable: [MessageRowID] = []
        for message in messages {
            guard let id = message.id else { continue }
            let folders = Set(try FolderRowID.fetchAll(db, sql: "SELECT folderId FROM messageFolder WHERE messageId = ?", arguments: [id]))
            if folders.isDisjoint(with: protected), !message.isDraft { movable.append(id) }
        }
        try MailWriter.setFolders(db, messageIDs: movable, folderIDs: [target])
    }
}
