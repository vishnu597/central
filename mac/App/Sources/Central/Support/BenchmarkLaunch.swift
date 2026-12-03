import AppKit
import CentralMail
import Foundation

/// `-CentralBenchmarkLaunch YES`: a scripted launch for `scripts/bench.sh`.
///
/// The app opens the store in `-CentralDataDirectory` with no OAuth clients (so it never
/// touches the network or the Keychain), prints one line when the first conversation list
/// has rendered and one with idle memory, then quits 1.5 s later:
///
/// ```
/// CENTRAL_BENCH first_list_ms=412.3 rows=200
/// CENTRAL_BENCH idle_footprint_bytes=98765432
/// ```
///
/// `first_list_ms` is measured from the moment the kernel started the process, so it
/// includes dyld, static initializers and window creation.
@MainActor
enum BenchmarkLaunch {
    static let isEnabled = UserDefaults.standard.bool(forKey: "CentralBenchmarkLaunch")

    /// Seconds after the first list renders before idle memory is sampled.
    static var idleDelay: Double {
        let value = UserDefaults.standard.double(forKey: "CentralBenchmarkIdleSeconds")
        return value > 0 ? value : 5
    }

    static func firstListRendered(rows: Int) {
        guard isEnabled else { return }
        let ms = Perf.millisecondsSinceProcessStart() ?? -1
        emit(String(format: "first_list_ms=%.1f rows=%d", ms, rows))
    }

    static func idleMemory(bytes: UInt64) {
        guard isEnabled else { return }
        emit("idle_footprint_bytes=\(bytes)")
        // Linger so the benchmark can sample the WebKit helper processes too.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
    }

    private static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data("CENTRAL_BENCH \(line)\n".utf8))
    }
}
