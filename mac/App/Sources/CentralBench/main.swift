// Central performance benchmark: seeds a realistic synthetic store and measures the
// brief's targets (section 4) with p50/p95.
//
//   swift run -c release CentralBench [options]          (or scripts/bench.sh)
//
//   --messages N      synthetic messages (default 100000, across two accounts)
//   --iterations N    samples per metric (default 50)
//   --launches N      app launches for cold-launch/idle-memory rows (default 10)
//   --app PATH        built Central.app to launch; without it, launch is measured in process
//   --dir PATH        where to put the synthetic store (default: a temp dir, deleted after)
//   --reuse           reuse an existing store in --dir instead of seeding
//   --idle SECONDS    settle time before sampling idle memory (default 5)
import CentralMail
import CentralMailLive
import Foundation

// MARK: - Options

struct Options {
    var messages = 100_000
    var iterations = 50
    var launches = 10
    var app: URL?
    var directory: URL?
    var reuse = false
    var idle = 5.0

    init(_ args: [String]) {
        var i = 1
        func value() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--messages": messages = value().flatMap(Int.init) ?? messages
            case "--iterations": iterations = value().flatMap(Int.init) ?? iterations
            case "--launches": launches = value().flatMap(Int.init) ?? launches
            case "--app": app = value().map { URL(fileURLWithPath: $0) }
            case "--dir": directory = value().map { URL(fileURLWithPath: $0, isDirectory: true) }
            case "--reuse": reuse = true
            case "--idle": idle = value().flatMap(Double.init) ?? idle
            case "-h", "--help":
                print("usage: CentralBench [--messages N] [--iterations N] [--launches N] [--app Central.app] [--dir PATH] [--reuse] [--idle S]")
                exit(0)
            default:
                FileHandle.standardError.write(Data("unknown option \(args[i])\n".utf8))
                exit(2)
            }
            i += 1
        }
    }
}

// MARK: - Stats

struct Stats {
    var samples: [Double]
    func percentile(_ p: Double) -> Double {
        guard !samples.isEmpty else { return .nan }
        let s = samples.sorted()
        return s[min(s.count - 1, max(0, Int((p * Double(s.count)).rounded(.up)) - 1))]
    }
    var p50: Double { percentile(0.5) }
    var p95: Double { percentile(0.95) }
}

func ms(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

struct Row {
    var metric: String
    var unit: String // "ms" or "MB"
    var stats: Stats
    var target: Double
    var note: String
    var pass: Bool { stats.p95 < target }
}

func line(_ text: String = "") { print(text); fflush(stdout) }

// MARK: - Run

let options = Options(CommandLine.arguments)
let directory = options.directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("central-bench-\(UUID().uuidString)")
let ownsDirectory = options.directory == nil
defer { if ownsDirectory { try? FileManager.default.removeItem(at: directory) } }

let storeFile = directory.appendingPathComponent("Mail/central.sqlite")
if !(options.reuse && FileManager.default.fileExists(atPath: storeFile.path)) {
    try? FileManager.default.removeItem(at: directory)
    line("Seeding \(options.messages) messages into \(directory.path) …")
    let seeded = try await Corpus.seed(into: directory, messageCount: options.messages) { n in
        if n % 20_000 == 0 { line("  \(n)") }
    }
    let bytes = (try? FileManager.default.attributesOfItem(atPath: storeFile.path)[.size] as? Int) ?? 0
    line(String(format: "Seeded %d messages in %d threads in %.1f s; database %.0f MB", options.messages, seeded.threads,
                seeded.seconds, Double(bytes) / 1_048_576))
} else {
    line("Reusing store at \(directory.path)")
}

var rows: [Row] = []
let listPageSize = 200 // AppModel.pageSize

func describe(_ query: SearchQuery) -> String {
    (query.tokens.map { "\($0.key.rawValue):\($0.value)" } + (query.text.isEmpty ? [] : [query.text])).joined(separator: " ")
}
let n = options.iterations

// 1. Cold launch with a populated cache.
if let app = options.app {
    line("\nLaunching \(app.lastPathComponent) \(options.launches)× (+1 warm-up) …")
    var firstList: [Double] = [], wall: [Double] = [], appMemory: [Double] = [], totalMemory: [Double] = []
    var helperCounts: [Int] = []
    for i in 0 ... options.launches {
        do {
            let r = try AppLaunch.run(app: app, dataDirectory: directory, idleSeconds: options.idle)
            line(String(format: "  #%d first list %.0f ms (wall %.0f ms, %d rows) · app %.0f MB + %d helpers %.0f MB", i,
                        r.firstListMs, r.wallMs, r.rows, Perf.megabytes(r.appFootprint), r.helperCount, Perf.megabytes(r.helperFootprint)))
            guard i > 0 else { continue } // first launch warms dyld caches and code-signature checks
            firstList.append(r.firstListMs)
            wall.append(r.wallMs)
            appMemory.append(Perf.megabytes(r.appFootprint))
            totalMemory.append(Perf.megabytes(r.appFootprint + r.helperFootprint))
            helperCounts.append(r.helperCount)
        } catch {
            line("  #\(i) failed: \(error)")
        }
    }
    if !firstList.isEmpty {
        rows.append(Row(metric: "Cold launch → first list (app)", unit: "ms", stats: Stats(samples: firstList), target: 1_000,
                        note: "process start → list rows rendered, \(firstList.count) launches"))
        rows.append(Row(metric: "Idle memory, app + helpers", unit: "MB", stats: Stats(samples: totalMemory), target: 150,
                        note: String(format: "app alone p50 %.0f MB; %d WebKit helpers", Stats(samples: appMemory).p50,
                                     helperCounts.max() ?? 0)))
    }
}

// In-process equivalent of the launch data path (always measured; it's the part the store owns).
do {
    _ = try await DataPath.launch(directory) // warm-up
    var samples: [Double] = []
    for _ in 0 ..< n {
        let t = now()
        _ = try await DataPath.launch(directory)
        samples.append(ms(since: t))
    }
    rows.append(Row(metric: "Launch data path (open store → first page)", unit: "ms", stats: Stats(samples: samples), target: 1_000,
                    note: "in process: open DBs, accounts, mailboxes, 200 inbox rows"))
}

let env = try DataPath.environment(directory)
let data = env.data
let keys = await DataPath.sampleKeys(data, pages: 30)
guard keys.count >= 2 else { fatalError("the synthetic inbox is empty") }
var rng = SplitMix64(state: 99)

// 2. Open a cached conversation.
do {
    _ = try await data.conversation(keys[0])
    var samples: [Double] = []
    for _ in 0 ..< n {
        let key = keys.randomElement(using: &rng)!
        let t = now()
        _ = try await data.conversation(key)
        samples.append(ms(since: t))
    }
    rows.append(Row(metric: "Open cached conversation", unit: "ms", stats: Stats(samples: samples), target: 100,
                    note: "store → ConversationDetail (headers, bodies, attachments); excludes WebKit paint"))
}

// 3. First local search results on the whole store.
do {
    let keystrokes = DataPath.keystrokes
    _ = await data.search(keystrokes[0], in: nil)
    var samples: [Double] = []
    var perQuery: [String: [Double]] = [:]
    var i = 0
    while samples.count < max(n, keystrokes.count) {
        let query = keystrokes[i % keystrokes.count]
        i += 1
        let t = now()
        _ = await data.search(query, in: nil)
        let elapsed = ms(since: t)
        samples.append(elapsed)
        perQuery[describe(query), default: []].append(elapsed)
    }
    let debounce = 30.0 // AppModel waits 30 ms after a keystroke before searching
    rows.append(Row(metric: "Search keystroke → first results", unit: "ms",
                    stats: Stats(samples: samples.map { $0 + debounce }), target: 100,
                    note: String(format: "%d keystroke queries; includes the 30 ms debounce (data path p95 %.1f ms)",
                                 keystrokes.count, Stats(samples: samples).p95)))
    let slowest = perQuery.map { ($0.key, Stats(samples: $0.value).p95) }.sorted { $0.1 > $1.1 }.prefix(5)
    line("\nSlowest search keystrokes (data path p95):")
    for (q, p95) in slowest { line(String(format: "  %-32@ %7.1f ms", q as NSString, p95)) }
}

// 4. Mailbox action: the optimistic change the list shows, and the durable local commit.
do {
    let first = await data.conversations(in: .unified(.inbox), after: nil, limit: listPageSize)
    var ui: [Double] = []
    for i in 0 ..< n {
        var window = ConversationWindow(pageSize: listPageSize)
        window.reset(with: first)
        let id = first.items[i % first.items.count].id
        let t = now()
        if i.isMultiple(of: 2) {
            window.remove([id])
        } else {
            window.update([id]) { $0.isStarred.toggle() }
        }
        _ = window.items
        ui.append(ms(since: t))
    }
    rows.append(Row(metric: "Action → optimistic UI applied", unit: "ms", stats: Stats(samples: ui), target: 50,
                    note: "archive/star on the loaded list window (what AppModel.perform does before any I/O)"))

    var durable: [Double] = []
    var j = 0
    while durable.count < n {
        let key = keys[(j / 2) % keys.count]
        let action: MailAction = j.isMultiple(of: 2) ? .archive : .unarchive
        j += 1
        let t = now()
        await data.enqueue(MailOperation(action: action, conversationIDs: [key]))
        durable.append(ms(since: t))
    }
    rows.append(Row(metric: "Action → durable local commit", unit: "ms", stats: Stats(samples: durable), target: 50,
                    note: "enqueue: optimistic store write + persisted queue entry (archive/unarchive pairs)"))
}

if options.app == nil {
    let bytes = Perf.physFootprint() ?? 0
    rows.append(Row(metric: "Memory, benchmark process", unit: "MB", stats: Stats(samples: [Perf.megabytes(bytes)]), target: 150,
                    note: "no UI; pass --app to measure the app and its helpers"))
}
await env.stop()

// MARK: - Report

let host = MachineInfo.current()
line("\nMachine: \(host.model) · \(host.chip) · \(host.memory) · macOS \(host.os)")
line("Store:   \(options.messages) messages, 2 accounts · \(n) iterations per row\n")
let header = "| Metric | p50 | p95 | Target | Result | Notes |"
line(header)
line("|---|---:|---:|---:|:---:|---|")
for row in rows {
    let fmt = row.unit == "MB" ? "%.0f %@" : (row.stats.p95 < 10 ? "%.2f %@" : "%.1f %@")
    func v(_ x: Double) -> String { String(format: fmt, x, row.unit as NSString) }
    let target = row.unit == "MB" ? "< \(Int(row.target)) MB" : (row.target >= 1_000 ? "< \(Int(row.target / 1_000)) s" : "< \(Int(row.target)) ms")
    line("| \(row.metric) | \(v(row.stats.p50)) | \(v(row.stats.p95)) | \(target) | \(row.pass ? "PASS" : "FAIL") | \(row.note) |")
}
line()
exit(rows.allSatisfy(\.pass) ? 0 : 1)
