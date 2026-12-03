import CentralCore
// Seeds a store with synthetic mail and measures search / conversation-fetch latency.
//
//   swift run -c release CentralStoreBenchmark [messageCount] [iterations]
//   swift run -c release CentralStoreBenchmark semantic [vectorCount]
//
// Defaults: 100_000 messages, 50 iterations per query.
import CentralStore
import Foundation

if CommandLine.arguments.dropFirst().first == "semantic" {
    runSemanticBenchmark(vectorCount: CommandLine.arguments.dropFirst(2).first.flatMap { Int($0) } ?? 100_000)
    exit(0)
}

// MARK: - Deterministic RNG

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

// MARK: - Synthetic corpus

let firstNames = ["Alex", "Sam", "Jordan", "Taylor", "Morgan", "Casey", "Riley", "Jamie", "Avery", "Quinn",
                  "Priya", "Wei", "Lukas", "Sofia", "Mateo", "Aisha", "Kenji", "Olga", "Noah", "Emma"]
let lastNames = ["Rivera", "Chen", "Lee", "Patel", "Kim", "Garcia", "Muller", "Rossi", "Silva", "Nguyen",
                 "Smith", "Brown", "Tanaka", "Ivanova", "Haddad", "Okafor", "Novak", "Larsen", "Costa", "Dubois"]
let domains = ["acme.com", "globex.io", "initech.net", "umbrella.org", "hooli.dev", "piedpiper.com",
               "stark.industries", "wayne.co", "gmail.com", "outlook.com"]
let vocabulary = """
    budget quarterly report meeting schedule invoice payment contract review proposal design launch roadmap
    hiring interview offer travel flight hotel itinerary receipt order shipping delivery update release notes
    security password account verification subscription renewal plan internet cheaper discount newsletter
    weekly digest team offsite agenda minutes follow action items deadline friday monday tomorrow project
    alpha beta gamma migration database performance latency benchmark customer feedback support ticket bug
    feature request pricing estimate forecast revenue expense approval signature document draft final
    conference keynote slides presentation demo prototype research analysis summary recommendation partner
    """.split(whereSeparator: \.isWhitespace).map(String.init)
// Real mail text is Zipfian: a few stopwords dominate, content words are spread thin. The
// lexicon is stopwords, then ~6k pseudo-words with the real `vocabulary` words placed at ranks
// 60, 80, 100 ... so e.g. "budget" lands in a few percent of messages, as it would in a real mailbox.
let stopwords = """
    the to and of a in is for you that on it with this be are we have at as your will not
    from can if or our by i me all please thanks so an was do just know let any get would
    """.split(whereSeparator: \.isWhitespace).map(String.init)
let lexicon: [String] = {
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
let zipf = Zipf(count: lexicon.count, s: 1.0)

let phrases = ["action items from the meeting", "let me know if you have questions", "quarterly report attached",
               "see you on friday", "the invoice is overdue", "your order has shipped"]
let attachmentNames = ["report.pdf", "budget.xlsx", "slides.key", "invoice.pdf", "contract.docx", "photo.jpg", "notes.txt"]

struct Person { let name: String; let address: String }

func makePeople(_ rng: inout SplitMix64, count: Int) -> [Person] {
    (0 ..< count).map { i in
        let f = firstNames.randomElement(using: &rng)!
        let l = lastNames.randomElement(using: &rng)!
        let d = domains.randomElement(using: &rng)!
        return Person(name: "\(f) \(l)", address: "\(f.lowercased()).\(l.lowercased())\(i)@\(d)")
    }
}

func words(_ rng: inout SplitMix64, _ n: Int, skipStopwords: Bool = false) -> String {
    (0 ..< n).map { _ in
        var w = zipf.sample(&rng)
        while skipStopwords, w < stopwords.count { w = zipf.sample(&rng) }
        return lexicon[w]
    }.joined(separator: " ")
}

// MARK: - Timing helpers

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

struct Stats {
    var samples: [Double] // milliseconds
    func percentile(_ p: Double) -> Double {
        let s = samples.sorted()
        let idx = Swift.min(s.count - 1, Swift.max(0, Int((p * Double(s.count)).rounded(.up)) - 1))
        return s[idx]
    }
    var p50: Double { percentile(0.5) }
    var p95: Double { percentile(0.95) }
    var maximum: Double { samples.max() ?? 0 }
}

func measure(_ iterations: Int, _ body: () async throws -> Int) async rethrows -> (Stats, Int) {
    _ = try await body() // warm-up (statement cache, page cache)
    var samples: [Double] = []
    var lastCount = 0
    for _ in 0 ..< iterations {
        let t0 = now()
        lastCount = try await body()
        samples.append(Double(now() - t0) / 1_000_000)
    }
    return (Stats(samples: samples), lastCount)
}

func fmt(_ v: Double) -> String { String(format: "%7.2f", v) }

// MARK: - Main

let args = CommandLine.arguments
let messageCount = args.count > 1 ? Int(args[1]) ?? 100_000 : 100_000
let iterations = args.count > 2 ? Int(args[2]) ?? 50 : 50

// CENTRAL_BENCH_DIR=/path keeps the seeded database for inspection.
let keepDir = ProcessInfo.processInfo.environment["CENTRAL_BENCH_DIR"].map { URL(fileURLWithPath: $0) }
if let keepDir { try? FileManager.default.removeItem(at: keepDir) }
let store = try keepDir.map { try CentralStore(directory: $0) } ?? CentralStore.temporary()
defer { if keepDir == nil { try? FileManager.default.removeItem(at: store.rootURL) } }

var rng = SplitMix64(state: 42)
let gmail = try await store.addAccount(Account(provider: .gmail, emailAddress: "me@gmail.com", displayName: "Me"))
let outlook = try await store.addAccount(Account(provider: .outlook, emailAddress: "me@work.com", displayName: "Me (Work)", sortOrder: 1))
try await store.upsertFolders([
    RemoteFolder(providerId: "INBOX", name: "Inbox", kind: .label, role: .inbox, isSystem: true),
    RemoteFolder(providerId: "SENT", name: "Sent", kind: .label, role: .sent, isSystem: true),
    RemoteFolder(providerId: "TRASH", name: "Trash", kind: .label, role: .trash, isSystem: true),
    RemoteFolder(providerId: "Label_1", name: "Projects", kind: .label),
    RemoteFolder(providerId: "Label_2", name: "Receipts", kind: .label),
], accountID: gmail.id)
try await store.upsertFolders([
    RemoteFolder(providerId: "inbox", name: "Inbox", kind: .folder, role: .inbox, isSystem: true),
    RemoteFolder(providerId: "sentitems", name: "Sent Items", kind: .folder, role: .sent, isSystem: true),
    RemoteFolder(providerId: "archive", name: "Archive", kind: .folder, role: .archive, isSystem: true),
], accountID: outlook.id)

let people = makePeople(&rng, count: 2_000)
let referenceDate = Date()
let span: TimeInterval = 3 * 365 * 86400 // three years of mail
let batchSize = 1_000

print("Seeding \(messageCount) messages…")
let seedStart = now()
var seeded = 0
var threadCounter = 0
while seeded < messageCount {
    var batches: [AccountID: [RemoteMessage]] = [:]
    var inBatch = 0
    while inBatch < batchSize, seeded + inBatch < messageCount {
        let isGmail = Bool.random(using: &rng) || Bool.random(using: &rng) // ~75% Gmail
        let account = isGmail ? gmail : outlook
        threadCounter += 1
        let threadLen = Int.random(in: 1 ... 5, using: &rng)
        let subject = words(&rng, Int.random(in: 3 ... 8, using: &rng), skipStopwords: true).capitalized
        let base = referenceDate.addingTimeInterval(-Double.random(in: 0 ..< span, using: &rng))
        for j in 0 ..< threadLen where seeded + inBatch < messageCount {
            let sender = people.randomElement(using: &rng)!
            let fromMe = j > 0 && Int.random(in: 0 ..< 3, using: &rng) == 0
            let from = fromMe ? EmailAddress(name: "Me", address: account.emailAddress) : EmailAddress(name: sender.name, address: sender.address)
            let to = fromMe ? [EmailAddress(name: sender.name, address: sender.address)] : [EmailAddress(name: "Me", address: account.emailAddress)]
            var body = words(&rng, Int.random(in: 40 ... 200, using: &rng))
            if Int.random(in: 0 ..< 5, using: &rng) == 0 { body += " " + phrases.randomElement(using: &rng)! }
            let attachments: [RemoteAttachment] = Int.random(in: 0 ..< 6, using: &rng) == 0
                ? [RemoteAttachment(providerAttachmentId: "a\(threadCounter)-\(j)", filename: attachmentNames.randomElement(using: &rng)!, sizeBytes: 50_000)]
                : []
            let labels: [String]
            if isGmail {
                var l = fromMe ? ["SENT"] : ["INBOX"]
                if Int.random(in: 0 ..< 8, using: &rng) == 0 { l.append("Label_1") }
                if Int.random(in: 0 ..< 10, using: &rng) == 0 { l.append("Label_2") }
                if Int.random(in: 0 ..< 50, using: &rng) == 0 { l = ["TRASH"] }
                labels = l
            } else {
                labels = [fromMe ? "sentitems" : (Bool.random(using: &rng) ? "inbox" : "archive")]
            }
            batches[account.id, default: []].append(RemoteMessage(
                providerMessageId: "m\(threadCounter)-\(j)", providerThreadId: "t\(threadCounter)",
                from: from, to: to, subject: j == 0 ? subject : "Re: \(subject)",
                snippet: String(body.prefix(120)), bodyText: body,
                internalDate: base.addingTimeInterval(Double(j) * 3600),
                isRead: Int.random(in: 0 ..< 4, using: &rng) != 0,
                isStarred: Int.random(in: 0 ..< 30, using: &rng) == 0,
                folderProviderIds: labels, attachments: attachments))
            inBatch += 1
        }
    }
    for (accountID, batch) in batches {
        try await store.upsertMessages(batch, accountID: accountID)
    }
    seeded += inBatch
}
let seedSeconds = Double(now() - seedStart) / 1_000_000_000
print(String(format: "Seeded %d messages in %d threads in %.1f s (%.0f msg/s)", seeded, threadCounter, seedSeconds, Double(seeded) / seedSeconds))
try await store.optimize()

let dbBytes = (try? FileManager.default.attributesOfItem(atPath: store.rootURL.appendingPathComponent("central.sqlite").path)[.size] as? Int) ?? 0
print(String(format: "Database size: %.1f MB", Double(dbBytes) / 1_048_576))

// MARK: Search

let searchQueries: [(String, String)] = [
    ("single term (frequent)", "budget"),
    ("single term (mid-frequency)", "invoice"),
    ("two terms", "quarterly report"),
    ("as-you-type prefix", "invo"),
    ("phrase", "\"action items\""),
    ("from: + has:attachment + text", "from:alex has:attachment budget"),
    ("subject: + is:unread", "subject:roadmap is:unread"),
    ("OR + negation", "invoice OR receipt -newsletter"),
    ("label + date", "label:projects after:2024/01/01 proposal"),
    ("in:inbox + older_than", "in:inbox older_than:1y contract"),
    ("account: + is:starred", "account:me@work.com is:starred"),
    ("filters only", "is:unread has:attachment"),
    ("three terms", "budget review deadline"),
    ("stress: stopword in ~every message", "the"),
    ("stress: common prefix", "th"),
]

print("\nSearch (limit 50, \(iterations) iterations, ms)")
print("query                                        p50      p95      max   hits  ranking")
var searchP95s: [Double] = []
var rows: [String] = []
for (label, q) in searchQueries {
    let (stats, count) = try await measure(iterations) {
        try await store.searchConversations(q, options: SearchOptions(limit: 50)).count
    }
    searchP95s.append(stats.p95)
    let ranking = try await store.search(q, options: SearchOptions(limit: 1)).ranking.rawValue
    let line = "\(label.padding(toLength: 40, withPad: " ", startingAt: 0)) \(fmt(stats.p50))  \(fmt(stats.p95))  \(fmt(stats.maximum))  \(count)  \(ranking)"
    print(line)
    rows.append("| \(label) | `\(q.replacingOccurrences(of: "|", with: "\\|"))` | \(String(format: "%.2f", stats.p50)) | \(String(format: "%.2f", stats.p95)) | \(count) | \(ranking) |")
}

// As-you-type: every prefix of a word, first result only.
let typing = "from:alex budg"
var typingSamples: [Double] = []
for i in 1 ... typing.count {
    let prefix = String(typing.prefix(i))
    let (s, _) = try await measure(max(5, iterations / 5)) {
        try await store.search(prefix, options: SearchOptions(limit: 1)).hits.count
    }
    typingSamples += s.samples
}
let typingStats = Stats(samples: typingSamples)
print("as-you-type (each prefix of \"\(typing)\", limit 1)  \(fmt(typingStats.p50))  \(fmt(typingStats.p95))  \(fmt(typingStats.maximum))")

// MARK: Conversation fetch

print("\nConversation fetch (\(iterations) iterations, ms)")
let fetches: [(String, () async throws -> Int)] = [
    ("unified inbox, first 100", { try await store.conversations(in: .role(.inbox, account: nil), limit: 100).count }),
    ("gmail inbox, first 100", { try await store.conversations(in: .role(.inbox, account: gmail.id), limit: 100).count }),
    ("label, first 100", {
        let folder = try await store.folders(accountID: gmail.id).first { $0.providerId == "Label_1" }!
        return try await store.conversations(in: .folder(folder.id!), limit: 100).count
    }),
    ("all mail, first 100", { try await store.conversations(in: .allMail(account: nil), limit: 100).count }),
    ("inbox page 10 (keyset)", {
        var cursor: ConversationCursor?
        var n = 0
        for _ in 0 ..< 10 {
            let page = try await store.conversations(in: .role(.inbox, account: nil), limit: 100, after: cursor)
            n = page.count
            cursor = page.last.flatMap(ConversationCursor.init(after:))
        }
        return n
    }),
    ("unread counts (sidebar)", { try await store.unreadConversationCounts().count }),
]
var fetchRows: [String] = []
for (label, body) in fetches {
    let (stats, count) = try await measure(iterations, body)
    print("\(label.padding(toLength: 40, withPad: " ", startingAt: 0)) \(fmt(stats.p50))  \(fmt(stats.p95))  \(fmt(stats.maximum))  \(count)")
    fetchRows.append("| \(label) | \(String(format: "%.2f", stats.p50)) | \(String(format: "%.2f", stats.p95)) |")
}
let inbox = try await store.conversations(in: .role(.inbox, account: nil), limit: 200)
var openIndex = 0
let (openStats, _) = try await measure(iterations) {
    openIndex = (openIndex + 1) % inbox.count
    return try await store.messages(conversationID: inbox[openIndex].id!).count
}
print("open conversation (messages)              \(fmt(openStats.p50))  \(fmt(openStats.p95))  \(fmt(openStats.maximum))")
fetchRows.append("| open conversation (all messages) | \(String(format: "%.2f", openStats.p50)) | \(String(format: "%.2f", openStats.p95)) |")

print("\nMarkdown:\n")
print("| Case | Query | p50 ms | p95 ms | hits | ranking |\n|---|---|---:|---:|---:|---|")
rows.forEach { print($0) }
print("| as-you-type, every prefix (limit 1) | `\(typing)` | \(String(format: "%.2f", typingStats.p50)) | \(String(format: "%.2f", typingStats.p95)) | | |")
print("\n| Fetch | p50 ms | p95 ms |\n|---|---:|---:|")
fetchRows.forEach { print($0) }

let worst = searchP95s.max() ?? 0
let worstAll = max(worst, typingStats.p95)
print(String(format: "\nWorst search p95: %.2f ms (target < 100 ms) — %@", worstAll, worstAll < 100 ? "PASS" : "FAIL"))
