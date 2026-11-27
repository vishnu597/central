import CentralCore
import Foundation

/// Small, deterministic fuzzy scorer for the command palette. Higher is better; `nil`
/// means no match. Tiers: exact > prefix > word prefix > substring > subsequence.
enum FuzzyMatcher {
    static func score(_ query: String, in candidate: String) -> Int? {
        let query = query.lowercased().trimmingCharacters(in: .whitespaces)
        let text = candidate.lowercased()
        guard !query.isEmpty else { return 0 }
        guard !text.isEmpty else { return nil }
        let lengthPenalty = min(text.count, 99)

        if text == query { return 1_000 }
        if text.hasPrefix(query) { return 900 - lengthPenalty }
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0.hasPrefix(query) }) { return 700 - lengthPenalty }
        if text.contains(query) { return 500 - lengthPenalty }

        // Subsequence with bonuses for word starts and consecutive runs ("mr" → "Mark as Read").
        let q = Array(query.filter { !$0.isWhitespace })
        let c = Array(text)
        var score = 0
        var cursor = 0
        var previous = -2
        for character in q {
            guard let index = (cursor..<c.count).first(where: { c[$0] == character }) else { return nil }
            var gain = 10
            if index == 0 || !(c[index - 1].isLetter || c[index - 1].isNumber) { gain += 20 }
            if index == previous + 1 { gain += 15 }
            score += gain
            previous = index
            cursor = index + 1
        }
        return min(450, 100 + score - lengthPenalty)
    }

    /// Best score of `query` across weighted fields; multi-word queries require every word
    /// to match some field.
    static func score(_ query: String, fields: [(text: String, weight: Int)]) -> Int? {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }

        let whole = fields.compactMap { field in score(trimmed, in: field.text).map { $0 + field.weight } }.max()
        let tokens = trimmed.split(separator: " ").map(String.init)
        guard tokens.count > 1 else { return whole }

        var total = 0
        for token in tokens {
            guard
                let best = fields.compactMap({ field in score(token, in: field.text).map { $0 + field.weight } })
                    .max()
            else { return whole }
            total += best
        }
        let perToken = total / tokens.count
        return max(whole ?? .min, perToken)
    }
}
