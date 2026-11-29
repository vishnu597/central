import Foundation

/// How often incoming sync polls an account. Pure, so the schedule is unit-tested directly;
/// `MailSyncCoordinator` asks it which accounts are due on each tick.
///
/// | App state | Push (Gmail IDLE) connected | Interval |
/// | --- | --- | --- |
/// | active | no | `activeInterval` (20 s, 15–30) |
/// | active | yes | `pushSafetyNet` (2 min) |
/// | inactive / background | either | `inactiveInterval` (3 min, 2–5 min) |
///
/// Polling never runs before a provider's `Retry-After` (`notBefore`). Wake, reconnect and
/// app activation sync immediately; push hints sync immediately unless backing off.
public struct PollingPolicy: Sendable, Equatable {
    public static let activeRange: ClosedRange<TimeInterval> = 15...30
    public static let inactiveRange: ClosedRange<TimeInterval> = 120...300

    public let activeInterval: TimeInterval
    public let inactiveInterval: TimeInterval
    public let pushSafetyNet: TimeInterval

    public init(activeInterval: TimeInterval = 20, inactiveInterval: TimeInterval = 180, pushSafetyNet: TimeInterval = 120) {
        self.activeInterval = activeInterval.clamped(to: Self.activeRange)
        self.inactiveInterval = inactiveInterval.clamped(to: Self.inactiveRange)
        self.pushSafetyNet = max(pushSafetyNet, self.activeInterval)
    }

    /// Reads `CentralPollingInterval` (seconds while active) from user defaults, if set.
    public static func load(defaults: UserDefaults = .standard) -> PollingPolicy {
        let active = defaults.double(forKey: "CentralPollingInterval")
        return active > 0 ? PollingPolicy(activeInterval: active) : PollingPolicy()
    }

    public func interval(appActive: Bool, pushConnected: Bool) -> TimeInterval {
        guard appActive else { return inactiveInterval }
        return pushConnected ? pushSafetyNet : activeInterval
    }

    /// When the next poll is due. An account that never synced is due immediately.
    public func nextPoll(lastSync: Date?, appActive: Bool, pushConnected: Bool, notBefore: Date? = nil) -> Date {
        let due = lastSync.map { $0.addingTimeInterval(interval(appActive: appActive, pushConnected: pushConnected)) }
            ?? .distantPast
        guard let notBefore else { return due }
        return max(due, notBefore)
    }

    public func isDue(now: Date, lastSync: Date?, appActive: Bool, pushConnected: Bool, notBefore: Date? = nil) -> Bool {
        nextPoll(lastSync: lastSync, appActive: appActive, pushConnected: pushConnected, notBefore: notBefore) <= now
    }

    /// How often the coordinator re-checks which accounts are due: often enough that an
    /// active-interval poll is at most a few seconds late.
    public var tick: Duration { .seconds(max(1, min(5, activeInterval / 4))) }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
