import CentralCore
import Foundation

/// Wall-clock abstraction so retry/backoff, grace windows and undo-send delays are
/// deterministic in tests (see `ManualClock` in CentralSyncTesting).
public protocol SyncClock: Sendable {
    var now: Date { get }
    /// Suspends until `deadline`. Throws `CancellationError` if the task is cancelled.
    func sleep(until deadline: Date) async throws
}

public struct SystemClock: SyncClock {
    public init() {}

    public var now: Date { Date() }

    public func sleep(until deadline: Date) async throws {
        let interval = deadline.timeIntervalSinceNow
        if interval > 0 {
            try await Task.sleep(for: .seconds(interval))
        } else {
            try Task.checkCancellation()
        }
    }
}
