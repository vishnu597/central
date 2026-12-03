import CentralCore
import Foundation
import GRDB
import Testing
@testable import CentralStore

/// Maps words to hand-picked concepts so tests can show meaning-based matches that share no
/// words with the query (FTS would miss them). Unknown words land in a hashed tail.
struct ConceptEmbedder: TextEmbedder {
    var modelID = "concept-v1"
    let dimension = 12
    var minimumSimilarity: Float { 0.3 }
    static let concepts: [String: Int] = [
        "recruiter": 0, "recruiters": 0, "recruiting": 0, "talent": 0, "hiring": 0, "role": 0, "job": 0, "position": 0, "interview": 0,
        "internet": 1, "broadband": 1, "fiber": 1, "wifi": 1, "isp": 1,
        "cheaper": 2, "discount": 2, "save": 2, "lower": 2, "deal": 2,
        "budget": 3, "spreadsheet": 3, "finance": 3,
        "dinner": 4, "family": 4, "mom": 4,
    ]
    func embed(_ texts: [String]) -> [[Float]] {
        texts.map { text in
            var v = [Float](repeating: 0, count: dimension)
            for w in EmbeddingText.contentWords(text) {
                if let c = Self.concepts[w] { v[c] += 1 } else { v[6 + Int(EmbeddingText.fnv1a(w) % 6)] += 0.2 }
            }
            return v
        }
    }
}

private func semanticFixture(embedder: any TextEmbedder = ConceptEmbedder()) async throws -> (Fixture, SemanticIndexer, [String: MessageRowID]) {
    let f = try await Fixture.make()
    let messages: [RemoteMessage] = [
        msg("talent", thread: "t-talent", from: EmailAddress(name: "Priya", address: "priya@initech.com"),
            subject: "Talent acquisition at Initech", body: "We'd love to interview you for a staff position.", date: daysAgo(3)),
        msg("hiring", thread: "t-hiring", from: jordan, subject: "Hiring for a senior role", body: "Open to a chat about the job?", date: daysAgo(6)),
        msg("hiring-re", thread: "t-hiring", from: meAddr, to: [jordan], subject: "Re: Hiring for a senior role", body: "Sure, Tuesday works.", date: daysAgo(5), labels: ["SENT"]),
        msg("fiber", thread: "t-fiber", from: EmailAddress(name: "Comcast", address: "offers@isp.net"),
            subject: "Switch to fiber broadband", body: "Save with our discount plan.", date: daysAgo(20)),
        msg("budget", thread: "t-budget", from: alex, subject: "Q3 budget", body: "Spreadsheet attached for finance.", date: daysAgo(2)),
        msg("dinner", thread: "t-dinner", from: sam, subject: "Dinner Saturday", body: "Mom asks if you're bringing dessert.", date: daysAgo(1)),
        msg("trashed-job", thread: "t-trash", from: jordan, subject: "Recruiting", body: "Another job", date: daysAgo(1), labels: ["TRASH"]),
        msg("draft", thread: "t-draft", from: meAddr, subject: "Draft about hiring", body: "draft", date: daysAgo(1), labels: ["DRAFT"], draft: true),
    ]
    let ids = try await f.store.upsertMessages(messages, accountID: f.me.id)
    let byName = Dictionary(uniqueKeysWithValues: zip(messages.map(\.providerMessageId), ids))
    let indexer = SemanticIndexer(index: SemanticIndex(store: f.store, embedder: embedder), batchSize: 3)
    return (f, indexer, byName)
}

@Suite struct VectorStoreTests {
    @Test func codecRoundTripsThroughSQLite() async throws {
        let (f, indexer, ids) = try await semanticFixture()
        await indexer.runUntilIdle()
        let embedder = indexer.index.embedder
        let blob = try await f.store.dbPool.read { db in
            try Data.fetchOne(db, sql: "SELECT vector FROM messageEmbedding WHERE messageId = ?", arguments: [ids["fiber"]!])
        }
        let data = try #require(blob)
        #expect(data.count == embedder.dimension * 2)
        let decoded = try #require(VectorCodec.unpack(data))
        let expected = VectorCodec.normalized(embedder.embed([EmbeddingText.document(
            subject: "Switch to fiber broadband", fromName: "Comcast", fromAddress: "offers@isp.net",
            snippet: "Save with our discount plan.", body: "Save with our discount plan.")])[0])
        for (a, b) in zip(decoded, expected) { #expect(abs(a - b) < 1e-3) }
        // Reloading from disk gives the same matrix.
        let before = indexer.index.count
        try await indexer.index.reload()
        #expect(indexer.index.count == before)
        #expect(VectorCodec.unpack(Data([1, 2, 3])) == nil)
    }

    @Test func cosineRankingIsBestFirstAndDeterministic() {
        var m = VectorMatrix(dimension: 3)
        m.upsert(id: 1, vector: VectorCodec.normalized([1, 0, 0]))
        m.upsert(id: 2, vector: VectorCodec.normalized([1, 1, 0]))
        m.upsert(id: 3, vector: VectorCodec.normalized([0, 1, 0]))
        m.upsert(id: 4, vector: VectorCodec.normalized([1, 0, 0])) // tie with 1
        m.upsert(id: 5, vector: VectorCodec.normalized([-1, 0, 0]))
        let q = VectorCodec.normalized([1, 0.1, 0])
        let top = m.topK(q, k: 3)
        #expect(top.map(\.id) == [4, 1, 2]) // tie → larger id first
        #expect(m.topK(q, k: 10, minimum: 0.5).map(\.id) == [4, 1, 2])
        #expect(m.topK(q, k: 10).count == 5)
        m.remove(ids: [4, 99])
        #expect(m.topK(q, k: 1).map(\.id) == [1])
        m.upsert(id: 1, vector: VectorCodec.normalized([0, 0, 1])) // replace in place
        #expect(m.topK(q, k: 1).map(\.id) == [2])
        #expect(m.count == 4)
    }

    @Test func topKMatchesFullSortOnRandomData() {
        var rng = SplitMix(seed: 7)
        var m = VectorMatrix(dimension: 16)
        for id in 0 ..< 5_000 { m.upsert(id: Int64(id), vector: VectorCodec.normalized((0 ..< 16).map { _ in rng.nextFloat() })) }
        let q = VectorCodec.normalized((0 ..< 16).map { _ in rng.nextFloat() })
        let scores = m.scoreAll(q)
        let expected = zip(m.ids, scores).sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 > $1.0 }.prefix(25).map(\.0)
        #expect(m.topK(q, k: 25).map(\.id) == Array(expected))
    }
}

@Suite struct SemanticIndexingTests {
    @Test func indexesIncrementallyAndSkipsDrafts() async throws {
        let (f, indexer, ids) = try await semanticFixture()
        let modelID = indexer.index.embedder.modelID
        await indexer.runUntilIdle()
        var embedded = try await f.store.embeddedMessageIDs(modelID: modelID)
        #expect(embedded.count == 7)
        #expect(!embedded.contains(ids["draft"]!))
        #expect(await indexer.latestProgress == SemanticIndexProgress(indexed: 7, total: 7))

        // New mail: only it gets embedded on the next pass.
        let newIDs = try await f.store.upsertMessages([
            msg("new", thread: "t-new", from: alex, subject: "Broadband outage", body: "Internet is down", date: daysAgo(0)),
        ], accountID: f.me.id)
        #expect(try await f.store.pendingEmbeddings(modelID: modelID, before: nil, limit: 10).map(\.messageID) == newIDs)
        await indexer.runUntilIdle()
        embedded = try await f.store.embeddedMessageIDs(modelID: modelID)
        #expect(embedded.count == 8)

        // Editing embedded text drops the vector (trigger) and the next pass redoes it;
        // a flag change doesn't.
        try await f.store.updateFlags(messageIDs: [ids["budget"]!], FlagChange(read: true))
        #expect(try await f.store.embeddedMessageIDs(modelID: modelID).contains(ids["budget"]!))
        try await f.store.upsertMessages([
            msg("budget", thread: "t-budget", from: alex, subject: "Dinner plans instead", body: "Family dinner", date: daysAgo(2)),
        ], accountID: f.me.id)
        #expect(try await !f.store.embeddedMessageIDs(modelID: modelID).contains(ids["budget"]!))
        await indexer.runUntilIdle()
        #expect(try await f.store.embeddedMessageIDs(modelID: modelID).contains(ids["budget"]!))
        let hits = try await indexer.index.candidates(for: f.store.parseQuery("family"), text: "family", limit: 3)
        #expect(hits.map(\.messageID).contains(ids["budget"]!))

        // Deleting messages and removing the account remove their vectors.
        try await f.store.deleteMessages(providerIDs: ["fiber"], accountID: f.me.id)
        #expect(try await !f.store.embeddedMessageIDs(modelID: modelID).contains(ids["fiber"]!))
        try await f.store.removeAccount(id: f.me.id)
        #expect(try await f.store.embeddedMessageIDs(modelID: modelID).isEmpty)
        try await indexer.index.reload()
        #expect(indexer.index.count == 0)
    }

    @Test func modelChangeRebuildsEverything() async throws {
        let (f, indexer, _) = try await semanticFixture()
        await indexer.runUntilIdle()
        #expect(try await f.store.embeddedMessageIDs(modelID: "concept-v1").count == 7)
        var v2 = ConceptEmbedder()
        v2.modelID = "concept-v2"
        let next = SemanticIndexer(index: SemanticIndex(store: f.store, embedder: v2))
        #expect(try await f.store.pendingEmbeddings(modelID: "concept-v2", before: nil, limit: 100).count == 7)
        await next.runUntilIdle()
        #expect(try await f.store.embeddedMessageIDs(modelID: "concept-v2").count == 7)
        #expect(try await f.store.embeddedMessageIDs(modelID: "concept-v1").isEmpty) // pruned
    }

    @Test func resumesFromDatabaseStateAfterStop() async throws {
        let (f, indexer, _) = try await semanticFixture()
        let modelID = indexer.index.embedder.modelID
        // Pretend a previous run embedded some messages and then the app quit.
        let first = try await f.store.pendingEmbeddings(modelID: modelID, before: nil, limit: 3)
        let vectors = indexer.index.embedder.embed(first.map(\.document)).map(VectorCodec.normalized)
        _ = try await f.store.saveEmbeddings(zip(first, vectors).map { (pending: $0, vector: $1) }, modelID: modelID)
        #expect(try await f.store.embeddingCounts(modelID: modelID) == (3, 7))
        await indexer.runUntilIdle()
        #expect(try await f.store.embeddingCounts(modelID: modelID) == (7, 7))
    }

    @Test func staleTextIsNotSaved() async throws {
        let (f, indexer, ids) = try await semanticFixture()
        let modelID = indexer.index.embedder.modelID
        let pending = try await f.store.pendingEmbeddings(modelID: modelID, before: nil, limit: 100)
        // The message changes between reading and writing: its vector must not be stored.
        try await f.store.upsertMessages([
            msg("dinner", thread: "t-dinner", from: sam, subject: "Dinner moved to Sunday", body: "New plan", date: daysAgo(1)),
        ], accountID: f.me.id)
        let saved = try await f.store.saveEmbeddings(pending.map { (pending: $0, vector: [Float](repeating: 0.1, count: 12)) }, modelID: modelID)
        #expect(saved.count == pending.count - 1)
        #expect(!saved.map(\.0).contains(ids["dinner"]!))
    }
}

@Suite struct SemanticSearchTests {
    func collect(_ stream: AsyncThrowingStream<ConversationSearchUpdate, any Error>) async throws -> (initial: [ConversationSearchHit], refined: [ConversationSearchHit]?) {
        var initial: [ConversationSearchHit] = []
        var refined: [ConversationSearchHit]?
        for try await u in stream {
            switch u {
            case .initial(let r): initial = r
            case .refined(let r): refined = r
            }
        }
        return (initial, refined)
    }

    @Test func recruitersIHaventRepliedTo() async throws {
        let (f, indexer, _) = try await semanticFixture()
        await indexer.runUntilIdle()
        let (initial, refined) = try await collect(f.store.searchConversationUpdates(
            "recruiters I haven't replied to", options: f.searchOptions(), semantic: indexer.index))
        #expect(initial.isEmpty) // no message contains the word "recruiters"
        let threads = try #require(refined).map(\.conversation.providerThreadId)
        // "talent" matches by meaning and is unanswered; "hiring" was answered; the trashed one is hidden.
        #expect(threads == ["t-talent"])
        #expect(refined?.first?.source == .semantic)

        let replied = try await collect(f.store.searchConversationUpdates(
            "recruiters I've replied to", options: f.searchOptions(), semantic: indexer.index))
        #expect(replied.refined?.map(\.conversation.providerThreadId) == ["t-hiring"])
    }

    @Test func semanticResultsAppendBelowKeywordResultsWithoutReordering() async throws {
        let (f, indexer, _) = try await semanticFixture()
        await indexer.runUntilIdle()
        // Keyword hits for "hiring" first; meaning-only hits ("talent acquisition") follow.
        let (initial, refined) = try await collect(f.store.searchConversationUpdates(
            "hiring", options: f.searchOptions(), semantic: indexer.index))
        #expect(initial.map(\.conversation.providerThreadId).contains("t-hiring"))
        #expect(refined?.last?.conversation.providerThreadId == "t-talent")
        let all = try #require(refined)
        #expect(Array(all.prefix(initial.count)).map(\.id) == initial.map(\.id))
        #expect(Set(all.dropFirst(initial.count).map(\.id)).isDisjoint(with: initial.map(\.id)))

        // Message level: appendOnly keeps every keyword hit in place, even with a reranker.
        let semantic = FakeSemantic(ids: try await f.store.search("", options: f.searchOptions()).hits.map(\.messageID).reversed())
        var first: [MessageRowID] = []
        var after: [MessageRowID] = []
        for try await u in f.store.searchUpdates("hiring", options: f.searchOptions(), semantic: semantic,
                                                 reranker: ReverseReranker(), refinement: .appendOnly) {
            switch u {
            case .initial(let r): first = r.hits.map(\.messageID)
            case .refined(let r): after = r.hits.map(\.messageID)
            }
        }
        #expect(!first.isEmpty)
        #expect(Array(after.prefix(first.count)) == first)
        #expect(after.count > first.count)
    }

    @Test func deterministicFiltersApplyToSemanticCandidates() async throws {
        let (f, indexer, _) = try await semanticFixture()
        await indexer.runUntilIdle()
        func threads(_ q: String, _ configure: (inout SearchOptions) -> Void = { _ in }) async throws -> [String] {
            try await collect(f.store.searchConversationUpdates(q, options: f.searchOptions(configure), semantic: indexer.index))
                .refined?.map(\.conversation.providerThreadId) ?? []
        }
        #expect(try await threads("job from:priya") == ["t-talent"])
        #expect(try await threads("job after:2025/12/30").isEmpty) // talent is 3 days old (Dec 29)
        #expect(try await threads("job newer_than:4d") == ["t-talent"])
        #expect(try await threads("talent in:trash") == ["t-trash"])
        #expect(try await threads("job") { $0.accountIDs = ["nobody"] }.isEmpty)
        #expect(try await threads("job account:me@example.com").contains("t-talent"))
        #expect(try await threads("job has:attachment").isEmpty)
    }

    @Test(.enabled(if: NLTextEmbedder.automatic() != nil))
    func naturalLanguageEmbedderFindsMeaning() async throws {
        let embedder = try #require(NLTextEmbedder.automatic())
        #expect(embedder.dimension > 0)
        let (f, indexer, _) = try await semanticFixture(embedder: embedder)
        await indexer.runUntilIdle()
        let hits = try await indexer.index.candidates(
            for: f.store.parseQuery("the email offering me a cheaper internet plan"),
            text: "offering cheaper internet plan", limit: 3)
        let threads = try await hits.asyncMap { try await f.store.message(id: $0.messageID)?.providerThreadId }
        #expect(threads.first == "t-fiber")
    }
}

@Suite struct NaturalLanguageQueryTests {
    @Test func phrasesMapToOperators() {
        let r = NaturalLanguageQuery.rewrite
        #expect(r("recruiters I haven't replied to") == "recruiters is:unreplied")
        #expect(r("recruiters I havent responded to yet") == "recruiters is:unreplied")
        #expect(r("emails that I never answered") == "emails is:unreplied")
        #expect(r("invoices I didn’t reply to") == "invoices I didn’t reply to") // "reply" isn't in the list
        #expect(r("threads I've replied to") == "threads is:replied")
        #expect(r("unanswered from:alex") == "is:unreplied from:alex")
        #expect(r("contracts with attachments") == "contracts has:attachment")
        #expect(r("unread budget") == "is:unread budget")
        #expect(r("invoices from last week") == "invoices newer_than:7d")
        #expect(r("invoices in the past 3 days") == "invoices newer_than:3d")
        #expect(r("receipts from the last month") == "receipts newer_than:1m")
        #expect(r("standup today") == "standup newer_than:1d")
        // Quotes and operator values are left alone; plain queries are untouched.
        #expect(r("\"I haven't replied\" budget") == "\"I haven't replied\" budget")
        #expect(r("subject:today is:unread") == "subject:today is:unread")
        #expect(r("from:alex has:attachment budget") == "from:alex has:attachment budget")
    }

    @Test func parsedQueriesUseTheOperators() async throws {
        let f = try await Fixture.make()
        let q = f.store.parseQuery("recruiters I haven't replied to", options: f.searchOptions())
        #expect(q.raw == "recruiters I haven't replied to")
        #expect(q.freeText == "recruiters")
        #expect(q.root == .and([.term(.text("recruiters", phrase: false, prefix: false)), .term(.status(.unreplied))]))
        let off = f.store.parseQuery("recruiters I haven't replied to", options: f.searchOptions { $0.naturalLanguage = false })
        #expect(off.freeText.contains("replied"))
    }
}

@Suite struct ReplyStatusSearchTests {
    @Test func repliedMeansAfterTheLatestInboundMessage() async throws {
        let f = try await Fixture.make()
        try await f.store.upsertMessages([
            msg("u1", thread: "unanswered", from: jordan, subject: "Role", body: "Interested?", date: daysAgo(10)),
            msg("a1", thread: "answered", from: alex, subject: "Q", body: "?", date: daysAgo(5)),
            msg("a2", thread: "answered", from: meAddr, to: [alex], subject: "Re: Q", body: "!", date: daysAgo(4), labels: ["SENT"]),
            // I replied once, then they wrote again: unreplied again.
            msg("b1", thread: "back", from: sam, subject: "Plan", body: "1", date: daysAgo(6)),
            msg("b2", thread: "back", from: EmailAddress(address: "me.alias@example.com"), to: [sam], subject: "Re: Plan", body: "2", date: daysAgo(5), labels: ["SENT"]),
            msg("b3", thread: "back", from: sam, subject: "Re: Plan", body: "3", date: daysAgo(1)),
            // Only my own message: neither.
            msg("o1", thread: "outbound", from: meAddr, to: [sam], subject: "Ping", body: "ping", date: daysAgo(3), labels: ["SENT"]),
            // Alias reply counts as me.
            msg("c1", thread: "alias", from: alex, subject: "Hey", body: "hey", date: daysAgo(3)),
            msg("c2", thread: "alias", from: EmailAddress(address: "ME.ALIAS@example.com"), to: [alex], subject: "Re: Hey", body: "yo", date: daysAgo(2), labels: ["SENT"]),
        ], accountID: f.me.id)
        func threads(_ q: String) async throws -> Set<String> {
            Set(try await f.store.searchConversations(q, options: f.searchOptions()).map(\.conversation.providerThreadId))
        }
        #expect(try await threads("is:unreplied") == ["unanswered", "back"])
        #expect(try await threads("is:replied") == ["answered", "alias"])
        #expect(try await threads("I haven't replied to") == ["unanswered", "back"])
        #expect(try await threads("-is:replied is:unreplied") == ["unanswered", "back"])
    }
}

@Suite struct SemanticPerformanceTests {
    /// Brute-force top-50 over 100k × 812-dim Float16 vectors (the hybrid embedder's size).
    @Test func query100kVectors() {
        let n = 100_000, d = 812
        var rng = SplitMix(seed: 42)
        var storage = [Float16](repeating: 0, count: n * d)
        let scale = 1 / Float(d).squareRoot()
        storage.withUnsafeMutableBufferPointer { buffer in
            for i in 0 ..< buffer.count { buffer[i] = Float16(rng.nextFloat() * scale) }
        }
        let m = VectorMatrix(dimension: d, ids: (0 ..< Int64(n)).map { $0 }, storage: storage)
        let q = VectorCodec.normalized((0 ..< d).map { _ in rng.nextFloat() })
        _ = m.topK(q, k: 50) // warm-up
        let clock = ContinuousClock()
        var samples: [Double] = []
        for _ in 0 ..< 10 {
            let start = clock.now
            let top = m.topK(q, k: 50)
            let elapsed = start.duration(to: clock.now)
            samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
            #expect(top.count == 50)
        }
        samples.sort()
        print("semantic topK 100k×\(d): p50 \(String(format: "%.2f", samples[5])) ms, max \(String(format: "%.2f", samples.last!)) ms")
        #expect(samples[5] < 250) // generous: debug build, shared CI machines
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [-1, 1).
    mutating func nextFloat() -> Float { Float(next() >> 40) / Float(1 << 23) - 1 }
}

extension Sequence {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await transform(e)) }
        return out
    }
}
