import Foundation

/// HTML bodies for mock messages. Deliberately varied: plain personal notes
/// that should take on Central's theme, and "designed" marketing mail that
/// brings its own colours, layout, remote images and a tracking pixel.
enum MockBodies {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func personal(greeting: String, opening: String, extra: [String], signoff: String) -> String {
        var html = "<p>\(escape(greeting))</p><p>\(escape(opening))</p>"
        for p in extra { html += "<p>\(escape(p))</p>" }
        html += "<p>\(escape(signoff))</p>"
        return html
    }

    static func quoted(_ html: String, from: Person, date: Date) -> String {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return html + "<blockquote><p class=\"attribution\">On \(when), \(escape(from.displayName)) wrote:</p>…</blockquote>"
    }

    static func newsletter(id: Int, title: String, dek: String, sender: Person) -> String {
        """
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f1efe9;padding:24px 0;font-family:Georgia,serif;">
        <tr><td align="center">
          <table role="presentation" width="600" cellpadding="0" cellspacing="0" style="background:#ffffff;max-width:600px;width:100%;">
            <tr><td style="padding:28px 36px 8px 36px;font:600 12px -apple-system,Helvetica,sans-serif;letter-spacing:.08em;text-transform:uppercase;color:#7a6f5d;">\(escape(sender.name))</td></tr>
            <tr><td><img src="https://picsum.photos/seed/central\(id)/1200/520" width="600" alt="" style="display:block;width:100%;height:auto;background:#e6e2d8;min-height:180px;"></td></tr>
            <tr><td style="padding:24px 36px 4px 36px;font:700 28px/1.2 Georgia,serif;color:#1d1b17;">\(escape(title))</td></tr>
            <tr><td style="padding:8px 36px 16px 36px;font:16px/1.6 Georgia,serif;color:#3b372f;">\(escape(dek))</td></tr>
            <tr><td style="padding:0 36px 24px 36px;font:16px/1.6 Georgia,serif;color:#3b372f;">The long table is back. Across a dozen cities, libraries are reversing a decade of open-plan renovations and reinstalling the shared reading desk — and finding that people stay longer, talk less, and come back more often.</td></tr>
            <tr><td style="padding:0 36px 32px 36px;"><a href="https://example.com/read/\(id)" style="display:inline-block;background:#1d1b17;color:#ffffff;font:600 14px -apple-system,Helvetica,sans-serif;padding:12px 18px;text-decoration:none;border-radius:4px;">Read the full issue</a></td></tr>
            <tr><td style="padding:20px 36px;border-top:1px solid #ece8de;font:12px/1.5 -apple-system,Helvetica,sans-serif;color:#8d8576;">You're receiving this because you subscribed. <a href="https://example.com/unsubscribe" style="color:#8d8576;">Unsubscribe</a></td></tr>
          </table>
        </td></tr></table>
        <img src="https://t.example-mail.com/open.gif?u=\(id)" width="1" height="1" alt="">
        """
    }

    static func receipt(id: Int, vendor: Person, lines: [(String, String)], total: String) -> String {
        let rows = lines.map { "<tr><td style=\"padding:6px 0;color:#333;\">\(escape($0.0))</td><td align=\"right\" style=\"padding:6px 0;color:#333;\">\(escape($0.1))</td></tr>" }.joined()
        return """
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#ffffff;font-family:-apple-system,Helvetica,sans-serif;font-size:14px;">
          <tr><td style="padding:24px 28px 8px;"><img src="https://picsum.photos/seed/logo\(id)/96/96" width="40" height="40" alt="\(escape(vendor.name))" style="border-radius:8px;background:#eee;"></td></tr>
          <tr><td style="padding:4px 28px 12px;font-size:20px;font-weight:600;color:#111;">\(escape(vendor.name))</td></tr>
          <tr><td style="padding:0 28px;"><table width="100%" style="border-top:1px solid #eee;border-bottom:1px solid #eee;">\(rows)
            <tr><td style="padding:10px 0;font-weight:600;color:#111;">Total</td><td align="right" style="padding:10px 0;font-weight:600;color:#111;">\(escape(total))</td></tr></table></td></tr>
          <tr><td style="padding:16px 28px 28px;color:#777;font-size:12px;">Questions? Reply to this email. Order #\(10_000 + id)</td></tr>
        </table>
        <img src="https://t.example-mail.com/r.gif?o=\(id)" width="1" height="1" alt="">
        """
    }

    static func invite(title: String, when: String, organizer: Person, agenda: String) -> String {
        """
        <div style="border:1px solid rgba(127,127,127,.3);border-radius:10px;padding:16px 18px;max-width:520px;">
          <div style="font-size:12px;text-transform:uppercase;letter-spacing:.06em;opacity:.7;">Invitation</div>
          <div style="font-size:18px;font-weight:600;margin:6px 0 4px;">\(escape(title))</div>
          <div>\(escape(when))</div>
          <div style="opacity:.75;margin-top:2px;">Organizer: \(escape(organizer.displayName))</div>
          <p style="margin-top:12px;">\(escape(agenda))</p>
          <p><a href="https://example.com/rsvp?yes">Yes</a> · <a href="https://example.com/rsvp?maybe">Maybe</a> · <a href="https://example.com/rsvp?no">No</a></p>
        </div>
        """
    }

    static func notification(text: String, link: String) -> String {
        "<p>\(escape(text))</p><p><a href=\"\(link)\">Open in browser</a></p><p class=\"muted\">You can change how often you get these in your notification settings.</p>"
    }
}
