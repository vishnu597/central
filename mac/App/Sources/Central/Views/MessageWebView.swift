import AppKit
import CentralDesign
import SwiftUI
import WebKit

/// Builds the document a message is rendered in.
///
/// Email HTML is untrusted. It is rendered with page JavaScript disabled, a
/// Content-Security-Policy that forbids scripts, frames, forms and (until the
/// user asks) every remote load, and a WebKit content-blocking rule list as a
/// second, independent wall. Links open in the user's browser, never inline.
enum EmailHTML {
    static func document(body: String, dark: Bool, designed: Bool, allowRemote: Bool) -> String {
        let remote = allowRemote ? " https: http:" : ""
        let csp = "default-src 'none'; style-src 'unsafe-inline'; img-src data: cid:\(remote); font-src data:\(remote); media-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'"
        // Designed (marketing) mail brings its own colours, so it sits on a
        // light sheet in both appearances. Plain mail takes Central's theme.
        let themed = !designed
        let isDark = dark && themed
        let ink = Tones.ink.css(dark: isDark)
        let secondary = Tones.inkSecondary.css(dark: isDark)
        let rule = Tones.ruleStrong.css(dark: isDark)
        let link = Tones.marigoldInk.css(dark: isDark)
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="viewport" content="width=device-width">
        <style>
        :root { color-scheme: \(isDark ? "dark" : "light"); }
        html, body { margin: 0; padding: 0; overflow: hidden; background: transparent; }
        body { font: \(Int(TypeScale.readingCSSSize))px/\(TypeScale.readingCSSLineHeight) -apple-system, BlinkMacSystemFont, sans-serif;
               color: \(themed ? ink : "#1d1b17"); -webkit-font-smoothing: antialiased; overflow-wrap: anywhere; display: flow-root; }
        \(themed ? "p { margin: 0 0 0.85em; } a { color: \(link); text-underline-offset: 2px; }" : "")
        blockquote { margin: 0.6em 0; padding-left: 12px; border-left: 2px solid \(rule); color: \(secondary); }
        img { max-width: 100%; height: auto; }
        table { max-width: 100% !important; }
        pre, code { font: 12px ui-monospace, Menlo, monospace; white-space: pre-wrap; }
        </style></head><body>\(sanitize(body))</body></html>
        """
    }

    /// Defence in depth on top of CSP + disabled JavaScript: strip active
    /// content outright so it never reaches the parser.
    static func sanitize(_ html: String) -> String {
        var s = html
        let patterns = [
            #"<script\b[\s\S]*?</script\s*>"#, #"<(iframe|object|embed|frame|frameset|applet|form)\b[\s\S]*?(</\1\s*>|/?>)"#,
            #"<meta\b[^>]*>"#, #"<base\b[^>]*>"#, #"<link\b[^>]*>"#,
            #"\son[a-z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#, #"javascript:"#,
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s
    }
}

/// The content-blocking rule list, compiled once and shared.
@MainActor
enum RemoteContentBlocker {
    private static var compiled: WKContentRuleList?
    private static var compiling: Task<WKContentRuleList?, Never>?

    static func ruleList() async -> WKContentRuleList? {
        if let compiled { return compiled }
        if let compiling { return await compiling.value }
        let task = Task<WKContentRuleList?, Never> {
            let rules = """
            [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^(about|data|cid):"},"action":{"type":"ignore-previous-rules"}}]
            """
            return try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "central.block-remote", encodedContentRuleList: rules)
        }
        compiling = task
        let list = await task.value
        compiled = list
        return list
    }
}

/// A WKWebView that never scrolls itself: the reader's scroll view owns
/// scrolling, so wheel events go up the responder chain.
final class EmailWebView: WKWebView {
    var onWidthChange: ((CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if changed { onWidthChange?(newSize.width) }
    }
}

struct MessageWebView: NSViewRepresentable {
    let html: String
    let allowRemote: Bool
    let designed: Bool
    let dark: Bool
    @Binding var height: CGFloat
    /// Called each time a body finishes loading (ends the `OpenConversation` signpost).
    var onLoad: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> EmailWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.suppressesIncrementalRendering = true
        let view = EmailWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        view.allowsMagnification = false
        view.allowsBackForwardNavigationGestures = false
        view.onWidthChange = { [weak coordinator = context.coordinator, weak view] _ in
            guard let coordinator, let view else { return }
            coordinator.scheduleMeasure(view)
        }
        view.setAccessibilityLabel("Message body")
        return view
    }

    func updateNSView(_ view: EmailWebView, context: Context) {
        context.coordinator.height = $height
        context.coordinator.onLoad = onLoad
        let key = "\(html.hashValue)-\(allowRemote)-\(dark)-\(designed)"
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key
        let document = EmailHTML.document(body: html, dark: dark, designed: designed, allowRemote: allowRemote)
        let allowRemote = allowRemote
        Task { @MainActor in
            let controller = view.configuration.userContentController
            controller.removeAllContentRuleLists()
            if !allowRemote, let list = await RemoteContentBlocker.ruleList() {
                controller.add(list)
            }
            view.loadHTMLString(document, baseURL: nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var height: Binding<CGFloat>
        var loadedKey: String?
        var onLoad: (() -> Void)?
        private var measureTask: Task<Void, Never>?

        init(height: Binding<CGFloat>) { self.height = height }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // Only the initial document load is allowed. Links leave the app.
            if action.navigationType == .linkActivated, let url = action.request.url,
               let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
                return .cancel
            }
            if action.navigationType == .other, action.request.url?.absoluteString == "about:blank" { return .allow }
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoad?()
            measure(webView)
        }

        func scheduleMeasure(_ webView: WKWebView) {
            measureTask?.cancel()
            measureTask = Task { [weak self, weak webView] in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, let self, let webView else { return }
                self.measure(webView)
            }
        }

        private func measure(_ webView: WKWebView) {
            // App-injected script still runs with page JavaScript disabled.
            webView.evaluateJavaScript("Math.ceil(document.body.getBoundingClientRect().height)") { [weak self] result, _ in
                MainActor.assumeIsolated {
                    guard let self, let value = result as? Double, value > 0 else { return }
                    let h = CGFloat(value) + 2
                    if abs(self.height.wrappedValue - h) > 1 { self.height.wrappedValue = h }
                }
            }
        }
    }
}
