import CentralCore
import Foundation

public enum LifecycleEvent: String, Sendable, Hashable {
    case willSleep
    case didWake
    /// Fast user switching / screen lock: optional pause.
    case sessionDidResignActive
    case sessionDidBecomeActive
}

public protocol LifecycleMonitoring: Sendable {
    func events() -> AsyncStream<LifecycleEvent>
}

/// Test/preview lifecycle source.
public final class FakeLifecycleMonitor: LifecycleMonitoring {
    private let broadcaster = Broadcaster<LifecycleEvent>()

    public init() {}

    public func events() -> AsyncStream<LifecycleEvent> { broadcaster.stream() }

    public func send(_ event: LifecycleEvent) { broadcaster.yield(event) }
}

#if canImport(AppKit)
import AppKit

/// Sleep/wake from `NSWorkspace` notifications.
public final class WorkspaceLifecycleMonitor: LifecycleMonitoring, @unchecked Sendable {
    // Observer tokens are only touched in init/deinit.
    private var observers: [NSObjectProtocol] = []
    private let center: NotificationCenter
    private let broadcaster = Broadcaster<LifecycleEvent>()

    @MainActor
    public init() {
        center = NSWorkspace.shared.notificationCenter
        let mapping: [(Notification.Name, LifecycleEvent)] = [
            (NSWorkspace.willSleepNotification, .willSleep),
            (NSWorkspace.didWakeNotification, .didWake),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionDidResignActive),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionDidBecomeActive),
        ]
        let broadcaster = self.broadcaster
        observers = mapping.map { name, event in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                broadcaster.yield(event)
            }
        }
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
        broadcaster.finish()
    }

    public func events() -> AsyncStream<LifecycleEvent> { broadcaster.stream() }
}
#endif
