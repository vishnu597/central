import CentralCore
import Foundation

public struct SemanticIndexProgress: Sendable, Hashable {
    /// Non-draft messages with a vector for the current model.
    public var indexed: Int
    /// Non-draft messages in the store.
    public var total: Int
    public init(indexed: Int, total: Int) {
        self.indexed = indexed
        self.total = total
    }
    public var isComplete: Bool { indexed >= total }
    public var fraction: Double { total == 0 ? 1 : min(1, Double(indexed) / Double(total)) }
}

/// Fills a `SemanticIndex` in the background: finds messages without a vector for the
/// current model (new, edited, or embedded by an older model), embeds them in small batches
/// newest first, and stores the vectors.
///
/// - Off the main actor. Embedding runs on a background-QoS dispatch queue, so it never
///   holds a Swift concurrency thread for long and yields to everything interactive.
/// - Resumable: what's done is what's in `messageEmbedding`, so a relaunch carries on where
///   the last run stopped.
/// - Incremental: call `schedule()` whenever the store changes. A call during a pass makes
///   one more pass afterwards (new mail is newer than the pass's cursor).
/// - Removal: vectors are deleted with their messages (FK cascade, account removal
///   included), and an edit to the embedded text drops the vector (trigger) so it's redone.
public actor SemanticIndexer {
    public nonisolated let index: SemanticIndex
    public let batchSize: Int

    private var pass: Task<Void, Never>?
    private var generation = 0
    private var again = false
    private var prunedOtherModels = false
    private var lastProgress: SemanticIndexProgress?
    private let progressContinuation: AsyncStream<SemanticIndexProgress>.Continuation
    /// Progress after every batch and at the end of each pass. Single consumer.
    public nonisolated let progress: AsyncStream<SemanticIndexProgress>

    private static let embedQueue = DispatchQueue(label: "CentralStore.SemanticIndexer", qos: .background)

    public init(index: SemanticIndex, batchSize: Int = 32) {
        self.index = index
        self.batchSize = max(1, batchSize)
        (progress, progressContinuation) = AsyncStream<SemanticIndexProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public var latestProgress: SemanticIndexProgress? { lastProgress }
    public var isRunning: Bool { pass != nil }

    /// Starts a pass, or queues one more after the current pass.
    public func schedule() {
        if pass != nil { again = true; return }
        generation += 1
        let generation = generation
        pass = Task(priority: .background) { [weak self] in
            await self?.runPasses(generation)
        }
    }

    /// Schedules work and waits until the index is caught up (tests, benchmarks).
    public func runUntilIdle() async {
        schedule()
        while let pass { await pass.value }
    }

    public func stop() {
        pass?.cancel()
        pass = nil
        again = false
    }

    private func runPasses(_ generation: Int) async {
        repeat {
            again = false
            do {
                try await runPass()
            } catch {
                // Store closed, or cancelled; the next `schedule()` retries from the database state.
                break
            }
        } while again && !Task.isCancelled
        if generation == self.generation { pass = nil }
    }

    private func runPass() async throws {
        let store = index.store
        let embedder = index.embedder
        let modelID = embedder.modelID
        if !prunedOtherModels {
            try await store.deleteEmbeddings(otherThan: modelID)
            prunedOtherModels = true
        }
        try await index.loadIfNeeded()
        var (indexed, total) = try await store.embeddingCounts(modelID: modelID)
        report(SemanticIndexProgress(indexed: indexed, total: total))

        var cursor: (date: Double, id: MessageRowID)?
        while true {
            try Task.checkCancellation()
            let batch = try await store.pendingEmbeddings(modelID: modelID, before: cursor, limit: batchSize)
            guard let last = batch.last else { break }
            cursor = (last.date, last.messageID)
            let vectors = await Self.embed(batch.map(\.document), with: embedder)
            let items = zip(batch, vectors).map { (pending: $0, vector: $1) }
            let saved = try await store.saveEmbeddings(items, modelID: modelID)
            index.didStore(saved)
            indexed += saved.count
            report(SemanticIndexProgress(indexed: min(indexed, total), total: total))
            await Task.yield()
        }
        (indexed, total) = try await store.embeddingCounts(modelID: modelID)
        report(SemanticIndexProgress(indexed: indexed, total: total))
    }

    private func report(_ p: SemanticIndexProgress) {
        guard p != lastProgress else { return }
        lastProgress = p
        progressContinuation.yield(p)
    }

    private static func embed(_ texts: [String], with embedder: any TextEmbedder) async -> [[Float]] {
        await withCheckedContinuation { continuation in
            embedQueue.async {
                let dim = embedder.dimension
                let vectors = embedder.embed(texts).map { v in
                    v.count == dim ? VectorCodec.normalized(v) : [Float](repeating: 0, count: dim)
                }
                continuation.resume(returning: vectors)
            }
        }
    }
}
