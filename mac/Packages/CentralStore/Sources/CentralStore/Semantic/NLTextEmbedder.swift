import Foundation
import NaturalLanguage

/// On-device embeddings from Apple's NaturalLanguage framework. Nothing leaves the machine:
/// it only uses models already on disk and never asks the system to download assets.
///
/// Strategies, measured on a small hand-labelled mail set (16 messages, 8 queries such as
/// "the email offering me a cheaper internet plan" or "recruiters"):
///
/// | Strategy | Dim | MRR | Recall@3 | ms/text |
/// |---|---:|---:|---:|---:|
/// | `hybrid` (word average ⊕ ½ contextual) | 812 | 1.00 | 0.81 | ≈8 |
/// | `wordAverage` (content words) | 300 | 0.94 | 0.88 | <1 |
/// | `contextual` (mean of content tokens) | 512 | 0.74 | 0.56 | ≈8 |
/// | `sentence` (content words) | 512 | 0.78 | 0.56 | ≈4 |
///
/// Mean-pooling every `NLContextualEmbedding` token (stopwords included) scored 0.59 MRR: the
/// pooled vectors all point the same way. Dropping stopwords and pairing it with averaged
/// word vectors fixes most of that, so `automatic()` picks `hybrid` when the contextual
/// model's assets are already installed, else `wordAverage`, else `sentence`.
///
/// English only for now: word and sentence models are per language and their vector spaces
/// don't line up, so mixed-language mail would need one index per language.
public final class NLTextEmbedder: TextEmbedder, @unchecked Sendable {
    public enum Strategy: String, Sendable, CaseIterable {
        case hybrid, wordAverage, contextual, sentence
    }

    public let strategy: Strategy
    public let modelID: String
    public let dimension: Int
    public var minimumSimilarity: Float {
        switch strategy {
        case .hybrid, .wordAverage: 0.45
        case .contextual, .sentence: 0.3
        }
    }

    // NaturalLanguage objects aren't documented as thread-safe: every use holds `lock`.
    private let lock = NSLock()
    private let word: NLEmbedding?
    private let sentence: NLEmbedding?
    private let contextual: NLContextualEmbedding?

    /// The best strategy whose models are on this Mac, or nil if none is.
    public static func automatic() -> NLTextEmbedder? {
        for strategy in [Strategy.hybrid, .wordAverage, .sentence] {
            if let embedder = NLTextEmbedder(strategy: strategy) { return embedder }
        }
        return nil
    }

    /// nil if the strategy's models aren't available on device.
    public init?(strategy: Strategy) {
        self.strategy = strategy
        let needsWord = strategy == .hybrid || strategy == .wordAverage
        let needsContextual = strategy == .hybrid || strategy == .contextual
        word = needsWord ? NLEmbedding.wordEmbedding(for: .english) : nil
        sentence = strategy == .sentence ? NLEmbedding.sentenceEmbedding(for: .english) : nil
        var contextual: NLContextualEmbedding?
        if needsContextual {
            // Only use assets already on disk: `requestAssets` would download from Apple.
            guard let model = NLContextualEmbedding(language: .english), model.hasAvailableAssets,
                  (try? model.load()) != nil else { return nil }
            contextual = model
        }
        self.contextual = contextual
        if needsWord, word == nil { return nil }
        if strategy == .sentence, sentence == nil { return nil }

        var parts = ["nl", strategy.rawValue, "p\(EmbeddingText.pipelineVersion)"]
        var dimension = 0
        if let word { parts.append("w\(word.revision)"); dimension += word.dimension }
        if let sentence { parts.append("s\(sentence.revision)"); dimension += sentence.dimension }
        if let contextual { parts.append("c\(contextual.modelIdentifier).\(contextual.revision)"); dimension += contextual.dimension }
        self.dimension = dimension
        self.modelID = parts.joined(separator: ":")
    }

    public func embed(_ texts: [String]) -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        return texts.map(embedLocked)
    }

    private func embedLocked(_ text: String) -> [Float] {
        let words = EmbeddingText.contentWords(text)
        switch strategy {
        case .wordAverage:
            return wordAverage(words)
        case .sentence:
            guard let sentence, !words.isEmpty,
                  let v = sentence.vector(for: words.prefix(200).joined(separator: " ")) else {
                return [Float](repeating: 0, count: dimension)
            }
            return v.map { Float($0) }
        case .contextual:
            return contextualMean(text)
        case .hybrid:
            let w = VectorCodec.normalized(wordAverage(words))
            let c = VectorCodec.normalized(contextualMean(text)).map { $0 * 0.5 }
            return w + c
        }
    }

    private func wordAverage(_ words: [String]) -> [Float] {
        guard let word else { return [] }
        var sum = [Double](repeating: 0, count: word.dimension)
        for w in words {
            guard let v = word.vector(for: w) else { continue }
            for i in 0 ..< v.count { sum[i] += v[i] }
        }
        return sum.map { Float($0) }
    }

    /// Mean of the contextual token vectors, skipping stopwords and punctuation.
    private func contextualMean(_ text: String) -> [Float] {
        guard let contextual else { return [] }
        var sum = [Double](repeating: 0, count: contextual.dimension)
        // ~256-token window: keep the input comfortably inside it.
        let input = String(text.prefix(900))
        guard !input.isEmpty, let result = try? contextual.embeddingResult(for: input, language: .english) else {
            return sum.map { Float($0) }
        }
        result.enumerateTokenVectors(in: input.startIndex ..< input.endIndex) { vector, range in
            let token = input[range].lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            guard token.count > 1, !EmbeddingText.stopwords.contains(token) else { return true }
            for i in 0 ..< min(vector.count, sum.count) { sum[i] += vector[i] }
            return true
        }
        return sum.map { Float($0) }
    }
}
