import CentralCore
import Foundation
import Synchronization

/// Fan-out of values to any number of `AsyncStream` subscribers.
public final class Broadcaster<Element: Sendable>: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Element>.Continuation]>([:])

    public init() {}

    public func stream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(256))
        -> AsyncStream<Element>
    {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }

    public func yield(_ element: Element) {
        let targets = continuations.withLock { Array($0.values) }
        for continuation in targets { continuation.yield(element) }
    }

    public func finish() {
        let targets = continuations.withLock { state in
            let values = Array(state.values)
            state.removeAll()
            return values
        }
        for continuation in targets { continuation.finish() }
    }
}

/// A FIFO async mutex. Used to serialize read-modify-write sequences inside actors
/// that span `await`s (actor reentrancy would otherwise interleave them).
final class AsyncLock: Sendable {
    private struct State {
        var locked = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func lock() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let acquired = state.withLock { state -> Bool in
                if state.locked {
                    state.waiters.append(continuation)
                    return false
                }
                state.locked = true
                return true
            }
            if acquired { continuation.resume() }
        }
    }

    func unlock() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.locked = false
                return nil
            }
            return state.waiters.removeFirst()  // ownership passes directly to the next waiter
        }
        next?.resume()
    }
}

/// An auto-reset event: `signal()` wakes one pending `wait()`, or the next one if
/// nobody is waiting yet. Used to nudge the engine's run loop.
final class WakeSignal: Sendable {
    private struct State {
        var pending = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.pending = true
            return nil
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.pending {
                    state.pending = false
                    return true
                }
                if let previous = state.waiter {
                    // Only one waiter is supported; release a stale one rather than leak it.
                    previous.resume()
                }
                state.waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}
