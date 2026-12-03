import Foundation

/// Maps a few everyday phrases onto deterministic search operators before parsing, so
/// "recruiters I haven't replied to" means `recruiters is:unreplied`: the filter comes from
/// conversation data, and only "recruiters" is left for keyword and semantic matching.
///
/// | Phrase (case-insensitive) | Becomes |
/// |---|---|
/// | "(that) I haven't / have not / didn't / never replied / responded / answered (to) (yet)" | `is:unreplied` |
/// | "unanswered", "unreplied", "awaiting my reply", "waiting on me", "needs a reply" | `is:unreplied` |
/// | "(that) I('ve) (already) replied / responded / answered (to)" | `is:replied` |
/// | "with (an) attachment(s)", "that have attachments" | `has:attachment` |
/// | "unread" | `is:unread` |
/// | "today" | `newer_than:1d` |
/// | "yesterday" | `newer_than:2d` |
/// | "(from / in / during) (the) last / past week / month / year" | `newer_than:7d` / `1m` / `1y` |
/// | "(in / within) (the) last / past N days / weeks / months / years" | `newer_than:Nd` … |
///
/// Text inside quotes and operator values (`subject:"last week"`) is left alone. Anything
/// that doesn't match a pattern passes through unchanged, so ordinary queries never change.
public enum NaturalLanguageQuery {
    public static func rewrite(_ input: String) -> String {
        guard input.contains(where: \.isLetter) else { return input }
        // Rewrite only outside double quotes.
        var output = ""
        var segment = ""
        var inQuotes = false
        for ch in input {
            if ch == "\"" {
                if inQuotes { output += segment + "\"" } else { output += rewriteUnquoted(segment) + "\"" }
                segment = ""
                inQuotes.toggle()
            } else {
                segment.append(ch)
            }
        }
        output += inQuotes ? segment : rewriteUnquoted(segment)
        return output
    }

    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let replacement: (NSTextCheckingResult, NSString) -> String
    }

    private static func rule(_ pattern: String, _ replacement: @escaping @Sendable (NSTextCheckingResult, NSString) -> String) -> Rule {
        // Not preceded by ':' so operator values (subject:today) stay put.
        Rule(regex: try! NSRegularExpression(pattern: "(?<![:\\w])" + pattern + "(?!\\w)", options: [.caseInsensitive]),
             replacement: replacement)
    }

    private static func fixed(_ pattern: String, _ text: String) -> Rule { rule(pattern) { _, _ in text } }

    private static let apostrophe = "['’]?"
    private static let negated = "(?:have\\s+not|haven\(apostrophe)t|did\\s+not|didn\(apostrophe)t|never|not)"
    private static let answered = "(?:replied|responded|answered|gotten\\s+back|got\\s+back|written\\s+back|wrote\\s+back)"

    private static let rules: [Rule] = [
        fixed("(?:(?:that|which|who|where)\\s+)?(?:i|we)\\s+\(negated)\\s+(?:yet\\s+)?\(answered)(?:\\s+to)?(?:\\s+yet)?", "is:unreplied"),
        fixed("(?:unanswered|unreplied|awaiting\\s+(?:my\\s+)?(?:reply|response|answer)|waiting\\s+(?:on|for)\\s+(?:me|my\\s+(?:reply|response))|needs?\\s+(?:a\\s+|my\\s+)?(?:reply|response))", "is:unreplied"),
        fixed("(?:(?:that|which|who)\\s+)?(?:i|we)(?:\(apostrophe)ve|\\s+have)?\\s+(?:already\\s+)?\(answered)(?:\\s+to)?", "is:replied"),
        fixed("(?:with|having|that\\s+have|that\\s+has)\\s+(?:an\\s+|the\\s+|some\\s+)?attachments?", "has:attachment"),
        fixed("unread", "is:unread"),
        rule("(?:(?:in|within|from|during|over)\\s+)?(?:the\\s+)?(?:last|past)\\s+(\\d{1,4})\\s+(hour|day|week|month|year)s?") { match, s in
            let n = s.substring(with: match.range(at: 1))
            return "newer_than:\(n)\(unitLetter(s.substring(with: match.range(at: 2))))"
        },
        rule("(?:(?:in|within|from|during|over|since)\\s+)?(?:the\\s+)?(?:last|past)\\s+(week|month|year)") { match, s in
            switch s.substring(with: match.range(at: 1)).lowercased() {
            case "week": "newer_than:7d"
            case "month": "newer_than:1m"
            default: "newer_than:1y"
            }
        },
        fixed("(?:(?:from|since)\\s+)?yesterday", "newer_than:2d"),
        fixed("(?:(?:from|since)\\s+)?today", "newer_than:1d"),
    ]

    private static func unitLetter(_ unit: String) -> String {
        switch unit.lowercased() {
        case "hour": "h"
        case "day": "d"
        case "week": "w"
        case "month": "m"
        default: "y"
        }
    }

    private static func rewriteUnquoted(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for rule in rules {
            let ns = result as NSString
            let matches = rule.regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let mutable = NSMutableString(string: result)
            for match in matches.reversed() {
                mutable.replaceCharacters(in: match.range, with: rule.replacement(match, ns))
            }
            result = mutable as String
        }
        return result
    }
}
