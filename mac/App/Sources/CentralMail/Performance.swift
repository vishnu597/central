import Darwin
import Foundation
import os

/// Performance instrumentation for the brief's latency targets.
///
/// Every interval is an `os_signpost` under subsystem `studio.central.mac`, category
/// `Performance`, so Instruments (Points of Interest / os_signpost) and `log stream` show them:
///
/// | Interval        | Begins                                   | Ends                                      | Target  |
/// |-----------------|------------------------------------------|-------------------------------------------|---------|
/// | `Launch`        | app `init`                               | first conversation list rows rendered     | < 1 s   |
/// | `OpenConversation` | cursor lands on a conversation        | reader body finished loading              | < 100 ms|
/// | `Search`        | search keystroke                         | first results on screen                   | < 100 ms|
/// | `MailboxAction` | archive/star/read… requested             | optimistic change applied to the list     | < 50 ms |
///
/// Idle memory (`phys_footprint`, what Activity Monitor calls "Memory") is logged a few
/// seconds after the first list renders, as a `IdleMemory` signpost event and a log line.
public enum Perf {
    public static let subsystem = "studio.central.mac"
    public static let signposter = OSSignposter(subsystem: subsystem, category: "Performance")
    public static let log = Logger(subsystem: subsystem, category: "Performance")

    /// The current process's physical footprint in bytes (`task_vm_info.phys_footprint`),
    /// the number Activity Monitor and `footprint(1)` report. `nil` if the kernel call fails.
    public static func physFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// When the kernel started this process (before dyld and static initializers), so
    /// launch time can include everything the user waits through.
    public static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    /// Milliseconds since the process started, or `nil` if the start time is unavailable.
    public static func millisecondsSinceProcessStart(now: Date = Date()) -> Double? {
        processStartDate().map { now.timeIntervalSince($0) * 1_000 }
    }

    public static func megabytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }
}

/// One in-flight signpost interval that a later event may replace (a newer keystroke, a
/// different conversation). Starting a new one ends the previous one as superseded, so
/// Instruments never shows dangling intervals.
@MainActor
public final class PerfInterval {
    private let name: StaticString
    private var state: OSSignpostIntervalState?
    private var subject: AnyHashable?
    private var started: ContinuousClock.Instant?

    public init(_ name: StaticString) { self.name = name }

    public var isRunning: Bool { state != nil }

    /// Whether an interval for `subject` is running.
    public func isTiming(_ subject: AnyHashable) -> Bool { state != nil && self.subject == subject }

    /// Starts timing `subject`, ending (as superseded) any interval still running.
    public func begin(_ subject: AnyHashable? = nil) {
        if state != nil { end() }
        state = Perf.signposter.beginInterval(name, id: Perf.signposter.makeSignpostID())
        self.subject = subject
        started = .now
    }

    /// Ends the interval if it is timing `subject` (or any subject when `nil`). Returns the
    /// elapsed time, or `nil` when nothing matching was running.
    @discardableResult
    public func end(_ subject: AnyHashable? = nil) -> Duration? {
        guard let state else { return nil }
        if let subject, let current = self.subject, current != subject { return nil }
        Perf.signposter.endInterval(name, state)
        self.state = nil
        self.subject = nil
        defer { started = nil }
        return started.map { $0.duration(to: .now) }
    }
}

extension Duration {
    /// Whole and fractional milliseconds.
    public var milliseconds: Double {
        Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
}
