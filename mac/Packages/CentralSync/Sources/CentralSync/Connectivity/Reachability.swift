import CentralCore
import Foundation
import Network
import Synchronization

/// Network reachability as seen by the sync engine.
public protocol ReachabilityMonitoring: Sendable {
    var isOnline: Bool { get }
    /// Emits on every change (deduplicated). New subscribers don't get a replay;
    /// read `isOnline` for the current value.
    func updates() -> AsyncStream<Bool>
}

/// `NWPathMonitor`-backed reachability. A path counts as online when its status is
/// `.satisfied` (constrained/expensive paths are still online).
public final class NetworkPathReachability: ReachabilityMonitoring, @unchecked Sendable {
    // NWPathMonitor is thread-safe; it is only touched in init/deinit.
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "app.central.sync.reachability")
    private let state: Mutex<Bool>
    private let broadcaster = Broadcaster<Bool>()

    public init(requiredInterfaceType: NWInterface.InterfaceType? = nil) {
        if let requiredInterfaceType {
            monitor = NWPathMonitor(requiredInterfaceType: requiredInterfaceType)
        } else {
            monitor = NWPathMonitor()
        }
        // Optimistic until the first path arrives (which happens almost immediately):
        // being wrong just means one request fails with `.offline`.
        state = Mutex(true)
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
        broadcaster.finish()
    }

    public var isOnline: Bool { state.withLock { $0 } }

    public func updates() -> AsyncStream<Bool> { broadcaster.stream() }

    private func update(_ online: Bool) {
        let changed = state.withLock { current -> Bool in
            defer { current = online }
            return current != online
        }
        if changed { broadcaster.yield(online) }
    }
}

/// Test/preview reachability you flip by hand.
public final class FakeReachability: ReachabilityMonitoring {
    private let state: Mutex<Bool>
    private let broadcaster = Broadcaster<Bool>()

    public init(isOnline: Bool = true) {
        state = Mutex(isOnline)
    }

    public var isOnline: Bool { state.withLock { $0 } }

    public func updates() -> AsyncStream<Bool> { broadcaster.stream() }

    /// Changes the current state without publishing an update (simulates a lost path event).
    public func setOnlineSilently(_ online: Bool) {
        state.withLock { $0 = online }
    }

    public func setOnline(_ online: Bool) {
        let changed = state.withLock { current -> Bool in
            defer { current = online }
            return current != online
        }
        if changed { broadcaster.yield(online) }
    }
}
