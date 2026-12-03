import CentralCore
import Foundation

/// Seam for local semantic retrieval (section 5 of the brief): an embedding index that
/// returns messages matching the *meaning* of the free text, e.g. "the email offering me a
/// cheaper internet plan". Candidates are re-checked against the query's deterministic
/// filters (`from:`, `is:unread`, dates, labels, account) before they are shown.
///
/// CentralStore ships no implementation; core search never depends on one.
public protocol SemanticCandidateProvider: Sendable {
    /// Best-first candidates for `text` (the query's free text). `query` is supplied for
    /// providers that want to use structured hints. Return only ids from this store.
    func candidates(for query: SearchQuery, text: String, limit: Int) async throws -> [SemanticCandidate]
}

public struct SemanticCandidate: Sendable, Hashable {
    public var messageID: MessageRowID
    /// Provider-defined similarity; higher is better.
    public var similarity: Double
    public init(messageID: MessageRowID, similarity: Double) {
        self.messageID = messageID
        self.similarity = similarity
    }
}

/// Optional reranker over a *small* candidate set (e.g. the evaluated Jev model, or a local
/// cross-encoder). It refines order; it is never a replacement for the index.
public protocol SearchReranker: Sendable {
    /// Returns candidate message ids in the preferred order. Ids omitted keep their
    /// relative order after the returned ones; unknown ids are ignored.
    func rerank(query: SearchQuery, candidates: [RerankCandidate]) async throws -> [MessageRowID]
}

/// Lightweight message view handed to a reranker.
public struct RerankCandidate: Sendable, Hashable {
    public var hit: SearchHit
    public var subject: String
    public var snippet: String
    public var from: EmailAddress?
    public var date: Date
}

/// How a refinement may reorder results that are already on screen.
public enum RefinementPolicy: Sendable, Hashable {
    /// Replace the whole order.
    case reorderAll
    /// Keep the first `n` initial hits fixed (the user may be looking at / selecting them)
    /// and only refine what follows — "refine relevance without disruptive reordering".
    case preserveTop(Int)
    /// Never move a shown result: keyword hits keep their order and semantic-only
    /// matches are appended below them (a reranker only reorders the appended part).
    case appendOnly
}

public enum SearchUpdate: Sendable {
    /// Keyword + filter results, available immediately.
    case initial(SearchResults)
    /// Results after semantic merge and/or reranking. Emitted only when the order changed.
    case refined(SearchResults)
}

/// Conversation-level counterpart of `SearchUpdate` (`searchConversationUpdates`).
public enum ConversationSearchUpdate: Sendable {
    case initial([ConversationSearchHit])
    /// The initial list, unchanged, followed by semantic-only conversations.
    case refined([ConversationSearchHit])
}
