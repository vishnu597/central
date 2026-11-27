import CentralCore
import Foundation
import GRDB

enum AttachmentFiles {
    static func relativePath(for attachment: Attachment) -> String {
        "accounts/\(attachment.accountId)/attachments/\(attachment.id!)/\(sanitizeFilename(attachment.filename))"
    }

    /// Strips path separators and control characters so a provider-supplied filename can
    /// never escape the attachment directory.
    static func sanitizeFilename(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || scalar == "\\" || CharacterSet.controlCharacters.contains(scalar) { return "_" }
            return Character(scalar)
        })
        while cleaned.contains("..") { cleaned = cleaned.replacingOccurrences(of: "..", with: "_") }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { cleaned = "attachment" }
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned }
        return String(cleaned.prefix(200))
    }

    static func removeCachedFile(_ attachment: Attachment, root: URL) {
        guard attachment.localPath != nil else { return }
        let dir = root.appendingPathComponent("accounts/\(attachment.accountId)/attachments/\(attachment.id!)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }
}

extension CentralStore {
    public func attachments(messageID: MessageRowID) async throws -> [Attachment] {
        try await dbPool.read { db in
            try Attachment.filter(Column("messageId") == messageID).order(Column("id")).fetchAll(db)
        }
    }

    public func attachment(id: AttachmentRowID) async throws -> Attachment? {
        try await dbPool.read { db in try Attachment.fetchOne(db, key: id) }
    }

    /// Marks an attachment as downloading (UI shows progress state).
    public func markAttachmentDownloading(id: AttachmentRowID) async throws {
        try await setAttachmentState(id: id, state: .downloading, error: nil)
    }

    public func markAttachmentDownloadFailed(id: AttachmentRowID, error: String) async throws {
        try await setAttachmentState(id: id, state: .failed, error: error)
    }

    private func setAttachmentState(id: AttachmentRowID, state: AttachmentDownloadState, error: String?) async throws {
        try await dbPool.write { db in
            guard var attachment = try Attachment.fetchOne(db, key: id) else { throw CentralStoreError.attachmentNotFound(id) }
            attachment.downloadState = state
            attachment.lastError = error
            try attachment.update(db)
        }
    }

    /// Writes downloaded content to the lazy cache and marks the attachment downloaded.
    @discardableResult
    public func storeAttachmentContent(_ data: Data, id: AttachmentRowID) async throws -> URL {
        let root = rootURL
        return try await dbPool.write { db in
            guard var attachment = try Attachment.fetchOne(db, key: id) else { throw CentralStoreError.attachmentNotFound(id) }
            let relative = AttachmentFiles.relativePath(for: attachment)
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            attachment.localPath = relative
            attachment.downloadState = .downloaded
            attachment.downloadedAt = Date()
            attachment.lastError = nil
            try attachment.update(db)
            return url
        }
    }

    /// Cached file URL if the content is on disk. If the file vanished (cache purge) the
    /// row is reset to `.notDownloaded` and `nil` is returned.
    public func cachedAttachmentURL(id: AttachmentRowID) async throws -> URL? {
        let root = rootURL
        return try await dbPool.write { db -> URL? in
            guard var attachment = try Attachment.fetchOne(db, key: id) else { throw CentralStoreError.attachmentNotFound(id) }
            guard attachment.downloadState == .downloaded, let path = attachment.localPath else { return nil }
            let url = root.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            attachment.downloadState = .notDownloaded
            attachment.localPath = nil
            attachment.downloadedAt = nil
            try attachment.update(db)
            return nil
        }
    }

    /// Drops cached attachment content (metadata stays) for one account or all accounts.
    public func evictAttachmentCache(accountID: AccountID? = nil) async throws {
        let root = rootURL
        try await dbPool.write { db in
            var request = Attachment.filter(Column("localPath") != nil)
            if let accountID { request = request.filter(Column("accountId") == accountID) }
            for var attachment in try request.fetchAll(db) {
                AttachmentFiles.removeCachedFile(attachment, root: root)
                attachment.localPath = nil
                attachment.downloadState = .notDownloaded
                attachment.downloadedAt = nil
                try attachment.update(db)
            }
        }
    }
}

// MARK: - Drafts

extension CentralStore {
    /// Inserts or updates a draft; `updatedAt` is bumped. Returns the stored draft.
    @discardableResult
    public func saveDraft(_ draft: Draft) async throws -> Draft {
        try await dbPool.write { db in
            var draft = draft
            draft.updatedAt = Date()
            try draft.save(db)
            return draft
        }
    }

    public func draft(id: DraftRowID) async throws -> Draft? {
        try await dbPool.read { db in try Draft.fetchOne(db, key: id) }
    }

    public func drafts(accountID: AccountID? = nil, states: Set<DraftSendState>? = nil) async throws -> [Draft] {
        try await dbPool.read { db in
            var request = Draft.order(Column("updatedAt").desc)
            if let accountID { request = request.filter(Column("accountId") == accountID) }
            if let states { request = request.filter(states.map(\.rawValue).contains(Column("sendState"))) }
            return try request.fetchAll(db)
        }
    }

    public func observeDrafts(accountID: AccountID? = nil) -> AsyncThrowingStream<[Draft], any Error> {
        observe { db in
            var request = Draft.order(Column("updatedAt").desc)
            if let accountID { request = request.filter(Column("accountId") == accountID) }
            return try request.fetchAll(db)
        }
    }

    public func updateDraftSendState(id: DraftRowID, _ state: DraftSendState, error: String? = nil) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE draft SET sendState = ?, lastError = ?, updatedAt = ? WHERE id = ?",
                           arguments: [state.rawValue, error, Date().timeIntervalSince1970, id])
        }
    }

    public func deleteDraft(id: DraftRowID) async throws {
        _ = try await dbPool.write { db in try Draft.deleteOne(db, key: id) }
    }
}

// MARK: - Sync cursors

extension CentralStore {
    /// Account-wide (`scope: ""`, Gmail historyId) or per-folder (Graph deltaLink) cursor.
    public func syncState(accountID: AccountID, scope: String = "") async throws -> SyncState? {
        try await dbPool.read { db in
            try SyncState.fetchOne(db, key: ["accountId": accountID, "scope": scope])
        }
    }

    public func syncStates(accountID: AccountID) async throws -> [SyncState] {
        try await dbPool.read { db in try SyncState.filter(Column("accountId") == accountID).fetchAll(db) }
    }

    public func saveSyncState(_ state: SyncState) async throws {
        try await dbPool.write { db in
            var state = state
            try state.upsert(db)
        }
    }

    /// Drops a cursor, forcing a full resync of that scope (e.g. Gmail 404 historyId, Graph 410).
    public func resetSyncState(accountID: AccountID, scope: String = "") async throws {
        _ = try await dbPool.write { db in
            try SyncState.deleteOne(db, key: ["accountId": accountID, "scope": scope])
        }
    }
}
