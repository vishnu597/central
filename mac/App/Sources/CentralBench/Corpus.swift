import CentralMailLive
import CentralStore
import Foundation

// A deterministic synthetic mailbox: two accounts (Gmail + Outlook), threads of 1–5 messages
// over three years, 2,000 correspondents, Zipfian body text, HTML bodies (some designed
// newsletters), attachments, labels/folders, unread and starred mail. Written straight into
// the store the app opens (`<dir>/Mail`) through the same `applySyncBatch` path sync uses.

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Corpus {
    static let gmailID = AccountID("bench-gmail")
    static let outlookID = AccountID("bench-outlook")

    static let firstNames = ["Alex", "Sam", "Jordan", "Taylor", "Morgan", "Casey", "Riley", "Jamie", "Avery", "Quinn",
                             "Priya", "Wei", "Lukas", "Sofia", "Mateo", "Aisha", "Kenji", "Olga", "Noah", "Emma"]
    static let lastNames = ["Rivera", "Chen", "Lee", "Patel", "Kim", "Garcia", "Muller", "Rossi", "Silva", "Nguyen",
                            "Smith", "Brown", "Tanaka", "Ivanova", "Haddad", "Okafor", "Novak", "Larsen", "Costa", "Dubois"]
    static let domains = ["acme.com", "globex.io", "initech.net", "umbrella.org", "hooli.dev", "piedpiper.com",
                          "stark.industries", "wayne.co", "gmail.com", "outlook.com"]
    static let newsletters = ["Weekly Digest <digest@news.example>", "Product Updates <updates@saas.example>",
                              "Travel Deals <deals@travel.example>", "The Morning Brief <brief@paper.example>"]
    static let vocabulary = """
        budget quarterly report meeting schedule invoice payment contract review proposal design launch roadmap
        hiring interview offer travel flight hotel itinerary receipt order shipping delivery update release notes
        security password account verification subscription renewal plan internet cheaper discount newsletter
        weekly digest team offsite agenda minutes follow action items deadline friday monday tomorrow project
        alpha beta gamma migration database performance latency benchmark customer feedback support ticket bug
        feature request pricing estimate forecast revenue expense approval signature document draft final
        conference keynote slides presentation demo prototype research analysis summary recommendation partner
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    static let stopwords = """
        the to and of a in is for you that on it with this be are we have at as your will not
        from can if or our by i me all please thanks so an was do just know let any get would
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    /// Stopwords, then ~6k pseudo-words with the real vocabulary at ranks 10, 30, 50 …, so
    /// "budget" lands in a few percent of messages, as in a real mailbox.
    static let lexicon: [String] = {
        var gen = SplitMix64(state: 7)
        let syllables = ["ka", "lo", "mi", "ren", "sto", "va", "der", "pli", "qu", "nor", "zen", "tra",
                         "bel", "cor", "fin", "gal", "hux", "jen", "mor", "pex", "rul", "sab", "tem", "wix"]
        var seen = Set(stopwords + vocabulary)
        var pseudo: [String] = []
        while pseudo.count < 6_000 {
            let w = (0 ..< Int.random(in: 2 ... 4, using: &gen)).map { _ in syllables.randomElement(using: &gen)! }.joined()
            if seen.insert(w).inserted { pseudo.append(w) }
        }
        var content = pseudo
        for (i, w) in vocabulary.enumerated() { content.insert(w, at: min(content.count, 10 + i * 20)) }
        return stopwords + content
    }()
    static let zipf = Zipf(count: lexicon.count, s: 1.0)
    static let phrases = ["action items from the meeting", "let me know if you have questions", "quarterly report attached",
                          "see you on friday", "the invoice is overdue", "your order has shipped"]
    static let attachmentNames = ["report.pdf", "budget.xlsx", "slides.key", "invoice.pdf", "contract.docx", "photo.jpg", "notes.txt"]

    struct Person { let name: String; let address: String }

    static func words(_ rng: inout SplitMix64, _ n: Int, skipStopwords: Bool = false) -> String {
        (0 ..< n).map { _ in
            var w = zipf.sample(&rng)
            while skipStopwords, w < stopwords.count { w = zipf.sample(&rng) }
            return lexicon[w]
        }.joined(separator: " ")
    }

    /// A plain HTML body, or (every fourth) a table-based newsletter with a remote image.
    static func html(_ rng: inout SplitMix64, text: String, designed: Bool) -> String {
        let paragraphs = text.split(separator: " ").chunked(28).map { "<p>" + $0.joined(separator: " ") + "</p>" }.joined()
        guard designed else { return "<div dir=\"ltr\">\(paragraphs)<div>--<br>Sent from my desk</div></div>" }
        let rows = (0 ..< Int.random(in: 3 ... 6, using: &rng)).map { _ in
            "<tr><td width=\"560\" bgcolor=\"#ffffff\" style=\"padding:16px;font-family:Helvetica\"><h2>\(words(&rng, 5, skipStopwords: true))</h2>"
                + "<p>\(words(&rng, 40))</p><a href=\"https://news.example/r\">Read more</a></td></tr>"
        }.joined()
        return """
            <table width="600" align="center" cellpadding="0" cellspacing="0" bgcolor="#f4f4f4">
            <tr><td><img src="https://news.example/banner.png" width="600" alt=""></td></tr>\(rows)
            <tr><td style="font-size:11px;color:#888">\(paragraphs)<a href="https://news.example/unsubscribe">Unsubscribe</a></td></tr></table>
            """
    }

    /// Seeds `messageCount` messages into the store under `directory` (`<directory>/Mail`).
    static func seed(into directory: URL, messageCount: Int, progress: (Int) -> Void) async throws -> (threads: Int, seconds: Double) {
        let start = Date()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try CentralStore(directory: directory.appendingPathComponent("Mail", isDirectory: true))
        var rng = SplitMix64(state: 42)
        let gmail = try await store.addAccount(Account(id: gmailID, provider: .gmail, emailAddress: "me@gmail.example", displayName: "Me"))
        let outlook = try await store.addAccount(Account(id: outlookID, provider: .outlook, emailAddress: "me@work.example",
                                                         displayName: "Me (Work)", sortOrder: 1))
        _ = try await store.upsertFolders([
            RemoteFolder(providerId: "INBOX", name: "Inbox", kind: .label, role: .inbox, isSystem: true),
            RemoteFolder(providerId: "SENT", name: "Sent", kind: .label, role: .sent, isSystem: true),
            RemoteFolder(providerId: "TRASH", name: "Trash", kind: .label, role: .trash, isSystem: true),
            RemoteFolder(providerId: "SPAM", name: "Spam", kind: .label, role: .spam, isSystem: true),
            RemoteFolder(providerId: "STARRED", name: "Starred", kind: .label, role: .starred, isSystem: true),
            RemoteFolder(providerId: "Label_1", name: "Projects", kind: .label),
            RemoteFolder(providerId: "Label_2", name: "Receipts", kind: .label),
            RemoteFolder(providerId: "Label_3", name: "Travel", kind: .label),
        ], accountID: gmail.id)
        _ = try await store.upsertFolders([
            RemoteFolder(providerId: "inbox", name: "Inbox", kind: .folder, role: .inbox, isSystem: true),
            RemoteFolder(providerId: "sentitems", name: "Sent Items", kind: .folder, role: .sent, isSystem: true),
            RemoteFolder(providerId: "archive", name: "Archive", kind: .folder, role: .archive, isSystem: true),
            RemoteFolder(providerId: "deleteditems", name: "Deleted Items", kind: .folder, role: .trash, isSystem: true),
            RemoteFolder(providerId: "f-clients", name: "Clients", kind: .folder),
        ], accountID: outlook.id)

        let people: [Person] = (0 ..< 2_000).map { i in
            let f = firstNames.randomElement(using: &rng)!, l = lastNames.randomElement(using: &rng)!
            return Person(name: "\(f) \(l)", address: "\(f.lowercased()).\(l.lowercased())\(i)@\(domains.randomElement(using: &rng)!)")
        }
        let reference = Date()
        let span: TimeInterval = 3 * 365 * 86_400
        var seeded = 0, thread = 0
        while seeded < messageCount {
            var batches: [AccountID: [RemoteMessage]] = [:]
            var inBatch = 0
            while inBatch < 1_000, seeded + inBatch < messageCount {
                let isGmail = Bool.random(using: &rng) || Bool.random(using: &rng) // ~75 % Gmail
                let account = isGmail ? gmail : outlook
                thread += 1
                let isNewsletter = Int.random(in: 0 ..< 6, using: &rng) == 0
                let length = isNewsletter ? 1 : Int.random(in: 1 ... 5, using: &rng)
                let subject = words(&rng, Int.random(in: 3 ... 9, using: &rng), skipStopwords: true).capitalized
                let base = reference.addingTimeInterval(-Double.random(in: 0 ..< span, using: &rng))
                for j in 0 ..< length where seeded + inBatch < messageCount {
                    let sender = people.randomElement(using: &rng)!
                    let fromMe = j > 0 && Int.random(in: 0 ..< 3, using: &rng) == 0
                    let me = EmailAddress(name: account.displayName, address: account.emailAddress)
                    let other = isNewsletter ? EmailAddress.parse(newsletters.randomElement(using: &rng)!)!
                                             : EmailAddress(name: sender.name, address: sender.address)
                    var body = words(&rng, Int.random(in: 40 ... 260, using: &rng))
                    if Int.random(in: 0 ..< 5, using: &rng) == 0 { body += " " + phrases.randomElement(using: &rng)! }
                    let hasHTML = isNewsletter || Int.random(in: 0 ..< 3, using: &rng) == 0
                    let attachments: [RemoteAttachment] = Int.random(in: 0 ..< 6, using: &rng) == 0
                        ? (0 ..< Int.random(in: 1 ... 3, using: &rng)).map { k in
                            RemoteAttachment(providerAttachmentId: "a\(thread)-\(j)-\(k)", filename: attachmentNames.randomElement(using: &rng)!,
                                             mimeType: "application/pdf", sizeBytes: Int.random(in: 20_000 ... 4_000_000, using: &rng))
                        }
                        : []
                    let labels: [String]
                    if isGmail {
                        var l = fromMe ? ["SENT"] : (Int.random(in: 0 ..< 3, using: &rng) == 0 ? [] : ["INBOX"]) // a third archived
                        if Int.random(in: 0 ..< 8, using: &rng) == 0 { l.append("Label_1") }
                        if Int.random(in: 0 ..< 10, using: &rng) == 0 { l.append("Label_2") }
                        if Int.random(in: 0 ..< 25, using: &rng) == 0 { l.append("Label_3") }
                        if Int.random(in: 0 ..< 60, using: &rng) == 0 { l = ["TRASH"] }
                        if l.isEmpty { l = ["Label_1"] }
                        labels = l
                    } else {
                        let r = Int.random(in: 0 ..< 10, using: &rng)
                        labels = [fromMe ? "sentitems" : (r < 5 ? "inbox" : r < 9 ? "archive" : "f-clients")]
                    }
                    batches[account.id, default: []].append(RemoteMessage(
                        providerMessageId: "m\(thread)-\(j)", providerThreadId: "t\(thread)",
                        rfc822MessageId: "<m\(thread)-\(j)@bench.example>",
                        from: fromMe ? me : other, to: fromMe ? [other] : [me],
                        cc: Int.random(in: 0 ..< 5, using: &rng) == 0 ? [EmailAddress(name: people[thread % people.count].name,
                                                                                    address: people[thread % people.count].address)] : [],
                        subject: j == 0 ? subject : "Re: \(subject)",
                        snippet: String(body.prefix(140)), bodyText: body,
                        bodyHTML: hasHTML ? html(&rng, text: body, designed: isNewsletter) : nil,
                        internalDate: base.addingTimeInterval(Double(j) * 3_600),
                        isRead: Int.random(in: 0 ..< 4, using: &rng) != 0,
                        isStarred: Int.random(in: 0 ..< 30, using: &rng) == 0,
                        folderProviderIds: labels, attachments: attachments))
                    inBatch += 1
                }
            }
            for (accountID, batch) in batches {
                try await store.applySyncBatch(SyncBatch(phase: .initial, upserts: batch), accountID: accountID,
                                               sanitizeHTML: HTMLSanitizer.sanitize)
            }
            seeded += inBatch
            progress(seeded)
        }
        try await store.optimize()
        return (thread, Date().timeIntervalSince(start))
    }
}

struct Zipf {
    let cdf: [Double]
    init(count: Int, s: Double) {
        var acc = 0.0
        var c: [Double] = []
        c.reserveCapacity(count)
        for k in 1 ... count { acc += 1 / pow(Double(k), s); c.append(acc) }
        cdf = c.map { $0 / acc }
    }
    func sample(_ rng: inout SplitMix64) -> Int {
        let u = Double(rng.next() >> 11) / Double(1 << 53)
        var lo = 0, hi = cdf.count - 1
        while lo < hi { let mid = (lo + hi) / 2; if cdf[mid] < u { lo = mid + 1 } else { hi = mid } }
        return lo
    }
}

extension Collection {
    func chunked(_ size: Int) -> [SubSequence] {
        var result: [SubSequence] = []
        var start = startIndex
        while start != endIndex {
            let end = index(start, offsetBy: size, limitedBy: endIndex) ?? endIndex
            result.append(self[start ..< end])
            start = end
        }
        return result
    }
}
