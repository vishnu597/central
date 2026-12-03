import CentralCore
import Foundation
import GRDB

public struct SearchOptions: Sendable {
    public var limit: Int
    /// Restrict to these accounts (in addition to any `account:` operator). nil = all accounts.
    public var accountIDs: Set<AccountID>?
    public var prefixMatching: PrefixMatching
    /// Strength of the recency boost blended into bm25. 0 = pure relevance.
    public var recencyWeight: Double
    /// Age (days) at which the recency boost has halved.
    public var recencyHalfLifeDays: Double
    /// Gmail semantics: trash and spam are excluded unless `in:trash`/`in:spam`/`in:anywhere`.
    public var includeTrashAndSpam: Bool
    /// Above this many full-text matches, bm25 is skipped and matches are ordered newest
    /// first via the date index. Such queries (stopwords, 1–2 letter prefixes while typing)
    /// barely discriminate, and scoring every match would blow the latency budget.
    public var maxRankedMatches: Int
    /// Map everyday phrases ("I haven't replied to", "with attachments", "last week") to
    /// operators before parsing. See `NaturalLanguageQuery`.
    public var naturalLanguage: Bool
    public var now: Date
    public var calendar: Calendar

    public init(
        limit: Int = 50, accountIDs: Set<AccountID>? = nil, prefixMatching: PrefixMatching = .lastTerm,
        recencyWeight: Double = 1.0, recencyHalfLifeDays: Double = 30, includeTrashAndSpam: Bool = false,
        maxRankedMatches: Int = 20_000, naturalLanguage: Bool = true, now: Date = Date(), calendar: Calendar = .current
    ) {
        self.maxRankedMatches = maxRankedMatches
        self.naturalLanguage = naturalLanguage
        self.limit = limit
        self.accountIDs = accountIDs
        self.prefixMatching = prefixMatching
        self.recencyWeight = recencyWeight
        self.recencyHalfLifeDays = recencyHalfLifeDays
        self.includeTrashAndSpam = includeTrashAndSpam
        self.now = now
        self.calendar = calendar
    }
}

public struct SearchHit: Sendable, Hashable, Identifiable {
    public enum Source: String, Sendable, Hashable { case keyword, filter, semantic }

    public var messageID: MessageRowID
    public var conversationID: ConversationRowID
    public var accountID: AccountID
    public var date: Date
    /// Higher is better. Comparable only within one result set.
    public var score: Double
    public var source: Source

    public var id: MessageRowID { messageID }
}

/// How a result set was ordered.
public enum SearchRanking: String, Sendable, Hashable {
    /// bm25 (column-weighted) blended with recency.
    case relevance
    /// Newest first: pure-filter queries, or text matching more than `maxRankedMatches` messages.
    case recency
}

public struct SearchResults: Sendable {
    public var query: SearchQuery
    public var hits: [SearchHit]
    public var ranking: SearchRanking = .relevance
}

public struct ConversationSearchHit: Sendable, Hashable, Identifiable {
    public var conversation: Conversation
    /// Matching messages in this conversation (unordered). Under `.recency` ranking this lists
    /// only matches among the newest candidates scanned, so it may be incomplete for long threads.
    public var matchedMessageIDs: [MessageRowID]
    public var score: Double
    /// `.semantic` for conversations found only by the semantic index (appended below keyword hits).
    public var source: SearchHit.Source = .keyword
    public var id: ConversationRowID { conversation.id! }
}

extension CentralStore {
    /// Parses Gmail-style syntax, e.g. `from:alex has:attachment budget`.
    public func parseQuery(_ text: String, options: SearchOptions = SearchOptions()) -> SearchQuery {
        let input = options.naturalLanguage ? NaturalLanguageQuery.rewrite(text) : text
        var query = SearchQueryParser(prefixMatching: options.prefixMatching, calendar: options.calendar).parse(input)
        query.raw = text
        return query
    }

    /// Message-level keyword search: FTS5 MATCH + SQL filters, ranked by bm25 blended with
    /// recency (pure-filter queries are ordered newest first).
    public func search(_ text: String, options: SearchOptions = SearchOptions()) async throws -> SearchResults {
        let query = parseQuery(text, options: options)
        return try await search(query, options: options)
    }

    public func search(_ query: SearchQuery, options: SearchOptions = SearchOptions()) async throws -> SearchResults {
        let (hits, ranking) = try await dbPool.read { db in
            let executor = SearchExecutor(db: db, options: options)
            let plan = try executor.plan(query.root, restrictTo: nil)
            return (try executor.messageHits(plan, limit: options.limit), plan.ranking)
        }
        return SearchResults(query: query, hits: hits, ranking: ranking)
    }

    /// Conversation-level results (what a mail list shows): each conversation ranked by its
    /// best matching message.
    public func searchConversations(_ text: String, options: SearchOptions = SearchOptions()) async throws -> [ConversationSearchHit] {
        let query = parseQuery(text, options: options)
        return try await dbPool.read { db in
            try SearchExecutor(db: db, options: options).conversationHits(query.root, limit: options.limit)
        }
    }

    /// Immediate keyword results, then (optionally) a refined order from a semantic
    /// candidate provider and/or reranker. Core search works with both set to nil.
    public func searchUpdates(
        _ text: String,
        options: SearchOptions = SearchOptions(),
        semantic: (any SemanticCandidateProvider)? = nil,
        reranker: (any SearchReranker)? = nil,
        rerankDepth: Int = 30,
        refinement: RefinementPolicy = .preserveTop(5)
    ) -> AsyncThrowingStream<SearchUpdate, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let initial = try await self.search(text, options: options)
                    continuation.yield(.initial(initial))
                    guard semantic != nil || reranker != nil else { continuation.finish(); return }
                    let refined = try await self.refine(initial, options: options, semantic: semantic,
                                                        reranker: reranker, rerankDepth: rerankDepth, policy: refinement)
                    try Task.checkCancellation()
                    if refined.hits.map(\.messageID) != initial.hits.map(\.messageID) {
                        continuation.yield(.refined(refined))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func refine(
        _ initial: SearchResults, options: SearchOptions, semantic: (any SemanticCandidateProvider)?,
        reranker: (any SearchReranker)?, rerankDepth: Int, policy: RefinementPolicy
    ) async throws -> SearchResults {
        var merged = initial.hits
        let query = initial.query
        var appendFrom = merged.count

        if let semantic, !query.freeText.isEmpty {
            let allowed = try await filteredSemanticHits(query, options: options, semantic: semantic,
                                                         limit: Self.semanticFetchLimit(query, limit: options.limit))
            if !allowed.isEmpty, policy == .appendOnly {
                let shown = Set(merged.map(\.messageID))
                merged += allowed.filter { !shown.contains($0.messageID) }
            } else if !allowed.isEmpty {
                let candidates = allowed
                let allowedByID = Dictionary(allowed.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
                // Reciprocal rank fusion of keyword and semantic rankings.
                let k = 60.0
                var fused: [MessageRowID: Double] = [:]
                var hitByID: [MessageRowID: SearchHit] = [:]
                for (rank, hit) in merged.enumerated() {
                    fused[hit.messageID, default: 0] += 1 / (k + Double(rank + 1))
                    hitByID[hit.messageID] = hit
                }
                for (rank, c) in candidates.enumerated() {
                    guard let hit = allowedByID[c.messageID] else { continue }
                    fused[c.messageID, default: 0] += 1 / (k + Double(rank + 1))
                    if hitByID[c.messageID] == nil { hitByID[c.messageID] = hit }
                }
                merged = fused.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }
                    .prefix(options.limit)
                    .compactMap { id, score in hitByID[id].map { var h = $0; h.score = score; return h } }
                appendFrom = 0
            }
        }

        if let reranker, !merged.isEmpty {
            // Append-only never moves what's on screen: rerank just the appended tail.
            let start = policy == .appendOnly ? min(appendFrom, merged.count) : 0
            let fixed = Array(merged.prefix(start))
            merged = Array(merged.dropFirst(start))
            let head = Array(merged.prefix(rerankDepth))
            let ids = head.map(\.messageID)
            let rows = try await dbPool.read { db in
                try Message.filter(ids.contains(Column("id"))).fetchAll(db)
            }
            let byID = Dictionary(rows.compactMap { m in m.id.map { ($0, m) } }, uniquingKeysWith: { a, _ in a })
            let candidates = head.compactMap { hit -> RerankCandidate? in
                guard let m = byID[hit.messageID] else { return nil }
                return RerankCandidate(hit: hit, subject: m.subject, snippet: m.snippet, from: m.from, date: m.internalDate)
            }
            let order = try await reranker.rerank(query: query, candidates: candidates)
            merged = fixed + Self.apply(order: order, to: head) + merged.dropFirst(head.count)
        }

        if case .preserveTop(let n) = policy, n > 0 {
            let pinned = Array(initial.hits.prefix(n))
            let pinnedIDs = Set(pinned.map(\.messageID))
            merged = pinned + merged.filter { !pinnedIDs.contains($0.messageID) }
        }
        return SearchResults(query: query, hits: Array(merged.prefix(options.limit)), ranking: initial.ranking)
    }

    /// More candidates when filters will discard most of them (`recruiters is:unreplied`).
    static func semanticFetchLimit(_ query: SearchQuery, limit: Int) -> Int {
        query.structuredFilters == nil ? max(limit * 2, 100) : max(limit * 8, 400)
    }

    /// Semantic candidates that pass the query's deterministic filters (and the options'
    /// account scope, trash/spam rule), best first, as `.semantic` hits.
    func filteredSemanticHits(
        _ query: SearchQuery, options: SearchOptions, semantic: any SemanticCandidateProvider, limit: Int
    ) async throws -> [SearchHit] {
        let candidates = try await semantic.candidates(for: query, text: query.freeText, limit: limit)
        guard !candidates.isEmpty else { return [] }
        try Task.checkCancellation()
        let ids = candidates.map(\.messageID)
        let allowed = try await dbPool.read { db in
            try SearchExecutor(db: db, options: options).messageHits(query.structuredFilters, restrictTo: ids, limit: ids.count)
        }
        let allowedByID = Dictionary(allowed.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<MessageRowID>()
        return candidates.compactMap { c in
            guard seen.insert(c.messageID).inserted, var hit = allowedByID[c.messageID] else { return nil }
            hit.source = .semantic
            hit.score = c.similarity
            return hit
        }
    }

    /// Conversation results right away (keyword + filters), then — if a semantic provider is
    /// given — the same list with semantic-only matches appended below it.
    ///
    /// The refined list always starts with the initial list, unchanged and in the same order,
    /// so a row the user is looking at or has selected never moves. At most `semanticLimit`
    /// conversations are appended, each passing every deterministic filter in the query.
    /// A `.refined` update is emitted only when something was appended.
    public func searchConversationUpdates(
        _ text: String, options: SearchOptions = SearchOptions(),
        semantic: (any SemanticCandidateProvider)? = nil, semanticLimit: Int = 25
    ) -> AsyncThrowingStream<ConversationSearchUpdate, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let query = self.parseQuery(text, options: options)
                    let initial = try await self.dbPool.read { db in
                        try SearchExecutor(db: db, options: options).conversationHits(query.root, limit: options.limit)
                    }
                    continuation.yield(.initial(initial))
                    guard let semantic, semanticLimit > 0, !query.freeText.isEmpty else { continuation.finish(); return }
                    let appended = try await self.semanticConversations(
                        query, options: options, semantic: semantic, excluding: Set(initial.map(\.id)), limit: semanticLimit)
                    try Task.checkCancellation()
                    if !appended.isEmpty { continuation.yield(.refined(initial + appended)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func semanticConversations(
        _ query: SearchQuery, options: SearchOptions, semantic: any SemanticCandidateProvider,
        excluding shown: Set<ConversationRowID>, limit: Int
    ) async throws -> [ConversationSearchHit] {
        let hits = try await filteredSemanticHits(query, options: options, semantic: semantic,
                                                  limit: Self.semanticFetchLimit(query, limit: limit + shown.count))
        // Best message per conversation, in similarity order.
        var order: [ConversationRowID] = []
        var grouped: [ConversationRowID: (score: Double, ids: [MessageRowID])] = [:]
        for hit in hits where !shown.contains(hit.conversationID) {
            if grouped[hit.conversationID] == nil {
                guard order.count < limit else { continue }
                order.append(hit.conversationID)
                grouped[hit.conversationID] = (hit.score, [hit.messageID])
            } else {
                grouped[hit.conversationID]!.ids.append(hit.messageID)
            }
        }
        guard !order.isEmpty else { return [] }
        let wanted = order
        let rows = try await dbPool.read { db in try Conversation.filter(wanted.contains(Column("id"))).fetchAll(db) }
        let byID = Dictionary(rows.compactMap { c in c.id.map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        return order.compactMap { id in
            guard let c = byID[id], let g = grouped[id] else { return nil }
            return ConversationSearchHit(conversation: c, matchedMessageIDs: g.ids, score: g.score, source: .semantic)
        }
    }

    static func apply(order: [MessageRowID], to hits: [SearchHit]) -> [SearchHit] {
        let byID = Dictionary(hits.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<MessageRowID>()
        var result: [SearchHit] = []
        for id in order where !seen.contains(id) {
            if let hit = byID[id] { result.append(hit); seen.insert(id) }
        }
        result += hits.filter { !seen.contains($0.messageID) }
        return result
    }
}

/// Runs compiled queries. Internal; one per read transaction.
struct SearchExecutor {
    let db: Database
    let options: SearchOptions

    struct Plan {
        var from: String
        var whereSQL: String
        var rank: String
        var arguments: [any DatabaseValueConvertible & Sendable]
        var usesFTS: Bool
        var ranking: SearchRanking
        /// Written against the raw columns (not the `r` alias) so newest-first plans can
        /// stream from the date index instead of sorting every match.
        var orderBy: String {
            ranking == .recency ? "m.internalDate DESC, m.id DESC" : "r, m.id DESC"
        }
    }

    func plan(_ node: SearchNode?, restrictTo ids: [MessageRowID]?) throws -> Plan {
        let compiler = SearchCompiler(db: db, now: options.now, calendar: options.calendar,
                                      includeTrashAndSpam: options.includeTrashAndSpam)
        var out = try compiler.compile(node)
        if let accounts = options.accountIDs {
            out.predicates.append("m.accountId IN (\(databaseQuestionMarks(count: accounts.count)))")
            out.arguments.append(contentsOf: accounts.sorted())
        }
        if let ids {
            out.predicates.append("m.id IN (\(ids.map(String.init).joined(separator: ",")))")
        }
        guard let match = out.match else {
            return Plan(from: "message m", whereSQL: out.whereClause, rank: "-m.internalDate",
                        arguments: out.arguments, usesFTS: false, ranking: .recency)
        }
        if ids == nil, try matchCountExceeds(match, options.maxRankedMatches) {
            // Huge match set: walk the date index newest-first and probe an in-memory set of
            // matching rowids, stopping at `limit`. Cost is ~linear in the match count but with
            // a tiny constant (no bm25, no per-match join).
            return Plan(
                from: "message m INDEXED BY message_on_date",
                whereSQL: "m.id IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?) AND " + out.whereClause,
                rank: "-m.internalDate",
                arguments: [match] + out.arguments,
                usesFTS: true, ranking: .recency)
        }
        // bm25 is negative (lower = better). Multiplying by (1 + w * decay) makes recent
        // messages more negative, i.e. better, with decay halving every half-life.
        let halfLife = max(options.recencyHalfLifeDays, 0.001) * 86400
        let rank = "bm25(message_fts, \(SearchIndex.bm25Weights)) * (1.0 + ? / (1.0 + max(0.0, ? - m.internalDate) / ?))"
        return Plan(
            from: "message_fts CROSS JOIN message m ON m.id = message_fts.rowid",
            whereSQL: "message_fts MATCH ? AND " + out.whereClause,
            rank: rank,
            arguments: [options.recencyWeight, options.now.timeIntervalSince1970, halfLife, match] + out.arguments,
            usesFTS: true, ranking: .relevance)
    }

    /// Cheap probe: walks at most `threshold + 1` doclist entries.
    func matchCountExceeds(_ match: String, _ threshold: Int) throws -> Bool {
        let n = try Int.fetchOne(db.cachedStatement(sql: """
            SELECT count(*) FROM (SELECT rowid FROM message_fts WHERE message_fts MATCH ? LIMIT ?)
            """), arguments: [match, threshold + 1]) ?? 0
        return n > threshold
    }

    func messageHits(_ node: SearchNode?, restrictTo ids: [MessageRowID]?, limit: Int) throws -> [SearchHit] {
        if let ids, ids.isEmpty { return [] }
        return try messageHits(plan(node, restrictTo: ids), limit: limit)
    }

    func messageHits(_ plan: Plan, limit: Int) throws -> [SearchHit] {
        // The rank expression's placeholders come first in SELECT, then the WHERE ones.
        let sql = """
            SELECT m.id, m.conversationId, m.accountId, m.internalDate, \(plan.rank) AS r
            FROM \(plan.from) WHERE \(plan.whereSQL)
            ORDER BY \(plan.orderBy) LIMIT ?
            """
        let source: SearchHit.Source = plan.usesFTS ? .keyword : .filter
        return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(plan.arguments + [limit])).map { row in
            SearchHit(messageID: row[0], conversationID: row[1], accountID: row[2],
                      date: Date(timeIntervalSince1970: row[3]), score: -(row[4] as Double), source: source)
        }
    }

    func conversationHits(_ node: SearchNode?, limit: Int) throws -> [ConversationSearchHit] {
        let plan = try plan(node, restrictTo: nil)
        let rows: [(cid: ConversationRowID, score: Double, ids: [MessageRowID])]
        switch plan.ranking {
        case .relevance:
            // bm25() can't be used inside an aggregate, so rank per message in a
            // materialized CTE first, then pick each conversation's best message.
            let sql = """
                WITH hits AS MATERIALIZED (
                    SELECT m.id AS id, m.conversationId AS cid, \(plan.rank) AS r
                    FROM \(plan.from) WHERE \(plan.whereSQL)
                )
                SELECT cid, MIN(r) AS r, group_concat(id) AS ids FROM hits
                GROUP BY cid ORDER BY r, cid DESC LIMIT ?
                """
            rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(plan.arguments + [limit])).map { row in
                (row["cid"], -(row["r"] as Double),
                 (row["ids"] as String? ?? "").split(separator: ",").compactMap { MessageRowID($0) })
            }
        case .recency:
            // Newest matching message per conversation, without aggregating the whole match
            // set: over-fetch message hits in date order and dedupe, growing until satisfied.
            var fetch = limit * 4
            var ordered: [(cid: ConversationRowID, score: Double, ids: [MessageRowID])] = []
            while true {
                let hits = try messageHits(plan, limit: fetch)
                var index: [ConversationRowID: Int] = [:]
                ordered = []
                for hit in hits {
                    if let i = index[hit.conversationID] {
                        ordered[i].ids.append(hit.messageID)
                    } else {
                        index[hit.conversationID] = ordered.count
                        ordered.append((hit.conversationID, hit.score, [hit.messageID]))
                    }
                }
                if ordered.count >= limit || hits.count < fetch { break }
                fetch *= 4
            }
            rows = Array(ordered.prefix(limit))
        }
        let ids = rows.map(\.cid)
        let conversations = try Conversation.filter(ids.contains(Column("id"))).fetchAll(db)
        let byID = Dictionary(conversations.map { ($0.id!, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.compactMap { row in
            byID[row.cid].map { ConversationSearchHit(conversation: $0, matchedMessageIDs: row.ids, score: row.score) }
        }
    }
}
