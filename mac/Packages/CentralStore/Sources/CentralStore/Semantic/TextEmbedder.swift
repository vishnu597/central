import Foundation

/// Turns text into a fixed-size vector, on device. Implementations must never send text
/// off the machine.
///
/// `embed` is synchronous CPU work: call it from a background actor or task, never the
/// main actor. Implementations must be safe to call from several threads.
public protocol TextEmbedder: Sendable {
    /// Identifies the model *and* the text pipeline (tokenization, stopwords, pooling).
    /// Stored next to every vector; when it changes, everything is re-embedded.
    var modelID: String { get }
    var dimension: Int { get }
    /// Similarity below which a candidate is considered unrelated. Model-specific.
    var minimumSimilarity: Float { get }
    /// One vector per text (`dimension` long, any scale; callers normalize). Return a zero
    /// vector for text the model has nothing to say about.
    func embed(_ texts: [String]) -> [[Float]]
}

/// Deterministic bag-of-words feature hashing (FNV-1a into `dimension` buckets, signed).
/// It carries no meaning beyond shared words, so it's for tests, benchmarks and as a last
/// resort when no NaturalLanguage model is available.
public struct HashingTextEmbedder: TextEmbedder {
    public let dimension: Int
    public var modelID: String { "hashing-v1-\(dimension)" }
    public var minimumSimilarity: Float { 0.05 }

    public init(dimension: Int = 64) { self.dimension = dimension }

    public func embed(_ texts: [String]) -> [[Float]] {
        texts.map { text in
            var v = [Float](repeating: 0, count: dimension)
            for word in EmbeddingText.contentWords(text) {
                let h = EmbeddingText.fnv1a(word)
                v[Int(h % UInt64(dimension))] += (h >> 63) == 0 ? 1 : -1
            }
            return v
        }
    }
}

/// Text preparation shared by the embedders and the indexer.
public enum EmbeddingText {
    /// Bump when `document(...)` or `contentWords` change, so stored vectors are rebuilt.
    static let pipelineVersion = 1

    /// What gets embedded for a message: subject, sender, snippet and the start of the body.
    public static func document(subject: String, fromName: String?, fromAddress: String?, snippet: String, body: String?) -> String {
        var parts: [String] = []
        if !subject.isEmpty { parts.append(subject) }
        let sender = [fromName, fromAddress.map { $0.split(separator: "@").last.map(String.init) ?? $0 }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        if !sender.isEmpty { parts.append(sender) }
        let bodyStart = body.map { String($0.prefix(1_000)) } ?? ""
        // The snippet is usually the body's first line; skip it when the body already has it.
        if !snippet.isEmpty, !bodyStart.hasPrefix(snippet.prefix(40)) { parts.append(snippet) }
        if !bodyStart.isEmpty { parts.append(bodyStart) }
        return String(parts.joined(separator: "\n").prefix(1_400))
    }

    /// Lowercased words with stopwords, numbers and 1-letter tokens dropped.
    public static func contentWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        func flush() {
            if current.count > 1, !stopwords.contains(current), !current.allSatisfy(\.isNumber) { words.append(current) }
            current = ""
        }
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber { current.append(ch) } else if ch == "'" || ch == "’" { continue } else { flush() }
        }
        flush()
        return words
    }

    static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    /// Function words that carry no topic, plus mail boilerplate ("email", "re", "fwd").
    static let stopwords: Set<String> = [
        "a", "about", "after", "again", "all", "am", "an", "and", "any", "are", "as", "at", "be", "been", "before",
        "being", "both", "but", "by", "can", "could", "did", "do", "does", "doing", "dont", "down", "during", "each",
        "few", "for", "from", "further", "had", "has", "have", "having", "he", "her", "here", "hers", "him", "his",
        "how", "i", "if", "im", "in", "into", "is", "it", "its", "ive", "just", "me", "mine", "more", "most", "my", "no",
        "nor", "not", "now", "of", "off", "on", "once", "only", "or", "other", "our", "ours", "out", "over", "own",
        "re", "same", "she", "should", "so", "some", "such", "than", "that", "the", "their", "them", "then", "there",
        "these", "they", "this", "those", "through", "to", "too", "under", "until", "up", "us", "very", "was", "we",
        "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will", "with", "would", "you",
        "your", "yours", "youre", "email", "emails", "mail", "message", "messages", "fwd", "fw", "hi", "hello",
        "thanks", "thank", "regards", "com", "www", "http", "https",
    ]
}
