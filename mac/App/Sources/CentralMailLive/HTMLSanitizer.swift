import Foundation

/// Strips active content from provider HTML before it's cached and rendered.
///
/// Defense in depth: the reader's `WKWebView` also runs with JavaScript disabled, a strict
/// CSP and a content-rule list that blocks remote loads until the user opts in. This pass
/// removes what should never reach the page at all: scripts, frames, plugins, forms,
/// `<base>`/`<meta refresh>`, inline event handlers and `javascript:` URLs.
public enum HTMLSanitizer {
    public static func sanitize(_ html: String) -> String {
        var text = html
        for (pattern, replacement) in rules {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
        }
        return text
    }

    private static let rules: [(NSRegularExpression, String)] = [
        (#"<(script|iframe|frame|frameset|object|embed|applet|form|noscript)\b[\s\S]*?</\1\s*>"#, ""),
        (#"<(script|iframe|frame|object|embed|applet|base|link|meta|form|input|button|textarea|select)\b[^>]*>"#, ""),
        (#"\son[a-z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#, ""),
        (#"(href|src|action|xlink:href|formaction)\s*=\s*(["']?)\s*(javascript|vbscript|data:text/html)[^"'>\s]*\2"#, "$1=\"#\""),
    ].map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }

    /// Plain text → minimal HTML for messages without an HTML part.
    public static func html(fromPlainText text: String) -> String {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return escaped.components(separatedBy: "\n\n").map { "<p>" + $0.replacingOccurrences(of: "\n", with: "<br>") + "</p>" }
            .joined()
    }
}
