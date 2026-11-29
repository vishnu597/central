import CentralCore
import Foundation
import GRDB
import Synchronization

/// Local semantic retrieval: one on-device embedding per message, stored in
/// `messageEmbedding` (Float16 BLOBs) and scored by brute-force cosine in memory.
///
/// `SemanticIndexer` fills it in the background. Queries embed the query's free text with the
/// same `TextEmbedder` and return the nearest messages. CentralStore's search then re-checks
/// every candidate against the query's deterministic filters (`from:`, `is:unreplied`, dates,
/// account, trash/spam), so this type never decides what a filter means.
///
/// Thread-safe. The vector matrix loads lazily on first use (or when the indexer starts) and
/// the indexer keeps it current. Rows of deleted messages may linger in memory until the next
/// `reload()`; they're harmless because filtering drops ids that no longer exist.
public final class SemanticIndex: SemanticCandidateProvider {
    public let embedder: any TextEmbedder
    let store: CentralStore
    /// Candidates scoring this far below the best one are dropped.
    public let relativeCutoff: Float

    private let matrix: Mutex<VectorMatrix>
    private let loading = Mutex<Task<Void, any Error>?>(nil)

    public init(store: CentralStore, embedder: any TextEmbedder, relativeCutoff: Float = 0.2) {
        self.store = store
        self.embedder = embedder
        self.relativeCutoff = relativeCutoff
        self.matrix = Mutex(VectorMatrix(dimension: embedder.dimension))
    }

    /// Vectors currently in memory.
    public var count: Int { matrix.withLock { $0.count } }

    // MARK: SemanticCandidateProvider

    public func candidates(for query: SearchQuery, text: String, limit: Int) async throws -> [SemanticCandidate] {
        guard limit > 0, !EmbeddingText.contentWords(text).isEmpty else { return [] }
        try await loadIfNeeded()
        try Task.checkCancellation()
        let vector = VectorCodec.normalized(embedder.embed([text]).first ?? [])
        guard vector.count == embedder.dimension, vector.contains(where: { $0 != 0 }) else { return [] }
        let top = matrix.withLock { $0.topK(vector, k: limit, minimum: embedder.minimumSimilarity) }
        guard let best = top.first?.score else { return [] }
        return top.filter { $0.score >= best - relativeCutoff }
            .map { SemanticCandidate(messageID: $0.id, similarity: Double($0.score)) }
    }

    /// Embeds `text` the way queries are embedded (normalized). For diagnostics and tests.
    public func queryVector(_ text: String) -> [Float] {
        VectorCodec.normalized(embedder.embed([text]).first ?? [])
    }

    // MARK: Loading

    /// Reads stored vectors for the current model into memory, once.
    public func loadIfNeeded() async throws {
        let task = loading.withLock { current -> Task<Void, any Error> in
            if let current { return current }
            let task = Task { try await self.loadFromDatabase() }
            current = task
            return task
        }
        do {
            try await task.value
        } catch {
            loading.withLock { if $0 == task { $0 = nil } }
            throw error
        }
    }

    /// Drops the in-memory matrix and reads it again (after account removal, say).
    public func reload() async throws {
        matrix.withLock { $0 = VectorMatrix(dimension: embedder.dimension) }
        loading.withLock { $0 = nil }
        try await loadIfNeeded()
    }

    private func loadFromDatabase() async throws {
        let modelID = embedder.modelID
        let dimension = embedder.dimension
        let loaded = try await store.dbPool.read { db -> VectorMatrix in
            var m = VectorMatrix(dimension: dimension)
            let rows = try Row.fetchCursor(db, sql: "SELECT messageId, vector FROM messageEmbedding WHERE modelId = ?",
                                           arguments: [modelID])
            while let row = try rows.next() {
                m.upsert(id: row[0], packed: row[1])
            }
            return m
        }
        // Vectors the indexer stored while we were reading are newer: keep them.
        matrix.withLock { current in
            var merged = loaded
            for id in current.ids { if let v = current.vector(for: id) { merged.upsert(id: id, vector: v) } }
            current = merged
        }
    }

    // MARK: Indexer hooks

    func didStore(_ vectors: [(MessageRowID, [Float])]) {
        matrix.withLock { m in for (id, v) in vectors where v.count == m.dimension { m.upsert(id: id, vector: v) } }
    }

    func didRemove(_ ids: [MessageRowID]) {
        matrix.withLock { $0.remove(ids: ids) }
    }
}

// MARK: - Storage

/// A message waiting for (re-)embedding.
struct PendingEmbedding: Sendable {
    var messageID: MessageRowID
    var date: Double
    var document: String
}

extension CentralStore {
    static let embeddingSourceColumns = "m.id, m.internalDate, m.subject, m.fromName, m.fromAddress, m.snippet, substr(m.bodyText, 1, 1200) AS body"

    static func embeddingDocument(_ row: Row) -> String {
        EmbeddingText.document(subject: row["subject"], fromName: row["fromName"], fromAddress: row["fromAddress"],
                               snippet: row["snippet"], body: row["body"])
    }

    /// Non-draft messages with no vector for `modelID`, newest first, strictly older than `cursor`.
    func pendingEmbeddings(modelID: String, before cursor: (date: Double, id: MessageRowID)?, limit: Int) async throws -> [PendingEmbedding] {
        try await dbPool.read { db in
            var sql = """
                SELECT \(Self.embeddingSourceColumns) FROM message m INDEXED BY message_on_date
                WHERE m.isDraft = 0
                  AND NOT EXISTS (SELECT 1 FROM messageEmbedding e WHERE e.messageId = m.id AND e.modelId = ?)
                """
            var args: [any DatabaseValueConvertible] = [modelID]
            if let cursor {
                sql += " AND (m.internalDate < ? OR (m.internalDate = ? AND m.id < ?))"
                args += [cursor.date, cursor.date, cursor.id]
            }
            sql += " ORDER BY m.internalDate DESC, m.id DESC LIMIT ?"
            args.append(limit)
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { row in
                PendingEmbedding(messageID: row["id"], date: row["internalDate"], document: Self.embeddingDocument(row))
            }
        }
    }

    /// Writes vectors for messages whose text is still what was embedded. Messages deleted or
    /// edited since are skipped (the indexer picks edits up on its next pass). Returns what was saved.
    func saveEmbeddings(_ items: [(pending: PendingEmbedding, vector: [Float])], modelID: String) async throws -> [(MessageRowID, [Float])] {
        guard !items.isEmpty else { return [] }
        return try await dbPool.write { db in
            let ids = items.map(\.pending.messageID)
            let current = try Row.fetchAll(db, sql: """
                SELECT \(Self.embeddingSourceColumns) FROM message m WHERE m.id IN (\(ids.map(String.init).joined(separator: ",")))
                """)
            let documents = Dictionary(current.map { ($0["id"] as MessageRowID, Self.embeddingDocument($0)) }, uniquingKeysWith: { a, _ in a })
            var saved: [(MessageRowID, [Float])] = []
            let statement = try db.cachedStatement(sql: "INSERT OR REPLACE INTO messageEmbedding (messageId, modelId, vector) VALUES (?, ?, ?)")
            for item in items where documents[item.pending.messageID] == item.pending.document {
                try statement.execute(arguments: [item.pending.messageID, modelID, VectorCodec.pack(item.vector)])
                saved.append((item.pending.messageID, item.vector))
            }
            return saved
        }
    }

    /// (messages with a vector for `modelID`, all non-draft messages).
    func embeddingCounts(modelID: String) async throws -> (indexed: Int, total: Int) {
        try await dbPool.read { db in
            let total = try Int.fetchOne(db, sql: "SELECT count(*) FROM message WHERE isDraft = 0") ?? 0
            let indexed = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM messageEmbedding e JOIN message m ON m.id = e.messageId
                WHERE e.modelId = ? AND m.isDraft = 0
                """, arguments: [modelID]) ?? 0
            return (indexed, total)
        }
    }

    /// Deletes vectors from other models (after a model or pipeline change). Returns the count.
    @discardableResult
    func deleteEmbeddings(otherThan modelID: String) async throws -> Int {
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM messageEmbedding WHERE modelId <> ?", arguments: [modelID])
            return db.changesCount
        }
    }

    /// Message ids that have a stored vector for `modelID` (tests, diagnostics).
    public func embeddedMessageIDs(modelID: String) async throws -> Set<MessageRowID> {
        try await dbPool.read { db in
            Set(try MessageRowID.fetchAll(db, sql: "SELECT messageId FROM messageEmbedding WHERE modelId = ?", arguments: [modelID]))
        }
    }
}
