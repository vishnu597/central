import Darwin
import Foundation

/// Launches the built `Central.app` on the synthetic store with `-CentralBenchmarkLaunch YES`
/// and reads the lines it prints (see `BenchmarkLaunch` in the app).
enum AppLaunch {
    struct Result {
        /// Process start → first conversation list rendered, as the app measured it.
        var firstListMs: Double
        /// Launch call → first-list line read here (includes `posix_spawn` and pipe latency).
        var wallMs: Double
        var rows: Int
        var appFootprint: UInt64
        /// WebKit helper processes (reader web content, networking, GPU) that appeared
        /// during the launch.
        var helperFootprint: UInt64
        var helperCount: Int
    }

    enum Failure: Error, CustomStringConvertible {
        case missingExecutable(String), timedOut, exited(Int32, String)
        var description: String {
            switch self {
            case .missingExecutable(let path): "no executable at \(path)"
            case .timedOut: "the app didn't report a first list within 60 s"
            case .exited(let status, let output): "the app exited (\(status)) before reporting: \(output.suffix(400))"
            }
        }
    }

    static func run(app: URL, dataDirectory: URL, idleSeconds: Double) throws -> Result {
        let executable = app.appendingPathComponent("Contents/MacOS/Central")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.missingExecutable(executable.path) }
        let helpersBefore = Set(webKitHelpers())

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-CentralBenchmarkLaunch", "YES",
            "-CentralDataDirectory", dataDirectory.path,
            "-CentralOnboarded", "YES",
            "-CentralBenchmarkIdleSeconds", String(idleSeconds),
            "-ApplePersistenceIgnoreState", "YES",
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let reader = LineReader(pipe.fileHandleForReading)

        let start = DispatchTime.now().uptimeNanoseconds
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        var result = Result(firstListMs: -1, wallMs: -1, rows: 0, appFootprint: 0, helperFootprint: 0, helperCount: 0)
        let deadline = Date().addingTimeInterval(60 + idleSeconds)
        while Date() < deadline {
            guard let line = reader.next(timeout: deadline.timeIntervalSinceNow) else {
                if !process.isRunning { throw Failure.exited(process.terminationStatus, reader.all) }
                continue
            }
            let fields = parse(line)
            if let ms = fields["first_list_ms"].flatMap(Double.init) {
                result.wallMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                result.firstListMs = ms
                result.rows = fields["rows"].flatMap(Int.init) ?? 0
            }
            if let bytes = fields["idle_footprint_bytes"].flatMap(UInt64.init) {
                result.appFootprint = bytes
                // The app lingers briefly after this line so its helpers can be sampled.
                let helpers = webKitHelpers().filter { !helpersBefore.contains($0) }
                result.helperCount = helpers.count
                result.helperFootprint = helpers.compactMap(footprint).reduce(0, +)
                process.waitUntilExit()
                return result
            }
        }
        throw Failure.timedOut
    }

    private static func parse(_ line: String) -> [String: String] {
        guard line.hasPrefix("CENTRAL_BENCH ") else { return [:] }
        var fields: [String: String] = [:]
        for pair in line.dropFirst("CENTRAL_BENCH ".count).split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        return fields
    }

    /// PIDs of running WebKit helper processes (WebContent, Networking, GPU).
    static func webKitHelpers() -> [pid_t] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(count, 0)).filter { pid in
            guard pid > 0 else { return false }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).contains("com.apple.WebKit.")
        }
    }

    /// `phys_footprint` of another process owned by this user.
    static func footprint(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? info.ri_phys_footprint : nil
    }
}

/// Reads newline-separated output from a pipe with a timeout.
final class LineReader: @unchecked Sendable {
    private let lock = NSCondition()
    private var buffer = Data()
    private var lines: [String] = []
    private(set) var all = ""

    init(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            self.lock.lock()
            if chunk.isEmpty { h.readabilityHandler = nil }
            self.buffer.append(chunk)
            while let newline = self.buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: self.buffer[..<newline], as: UTF8.self)
                self.buffer.removeSubrange(...newline)
                self.lines.append(line)
                self.all += line + "\n"
            }
            self.lock.signal()
            self.lock.unlock()
        }
    }

    func next(timeout: TimeInterval) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(min(timeout, 1))
        while lines.isEmpty {
            if !lock.wait(until: deadline) { return nil }
        }
        return lines.removeFirst()
    }
}
