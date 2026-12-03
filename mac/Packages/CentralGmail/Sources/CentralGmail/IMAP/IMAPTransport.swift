// Portions adapted from Postline's IMAPClient (MIT, Copyright (c) 2026 Harshit Maurya),
// itself adapted from OpenOTP (MIT, Copyright (c) 2026 jeninh). See mac/THIRD_PARTY_NOTICES.md.

import Foundation
import Network
import Synchronization

/// A byte stream to an IMAP server. The IDLE session frames lines on top of it, so tests can
/// substitute a scripted server without any networking.
public protocol IMAPTransport: Sendable {
    /// Opens the connection (TCP + TLS for the network transport).
    func open() async throws
    func send(_ data: Data) async throws
    /// The next chunk of bytes from the server. Throws `IMAPError.connectionClosed` at end of stream.
    func receive() async throws -> Data
    /// Closes the connection. A pending `receive()` then throws. Safe to call more than once.
    func close() async
}

public enum IMAPError: Error, Sendable, Equatable {
    case connectionFailed(String)
    case connectionClosed
    /// The server greeted with something other than `* OK`/`* PREAUTH`.
    case unexpectedGreeting(String)
    /// `AUTHENTICATE XOAUTH2` was refused. `failure` is Gmail's decoded error challenge, if any.
    case authenticationFailed(XOAuth2Failure?)
    case commandFailed(String)
    /// The server didn't finish IDLE after DONE (a silently dead connection).
    case timedOut
}

/// TLS over `NWConnection` (Network.framework). Cancelling the task awaiting `receive()`
/// cancels the connection, so a watcher stops promptly.
public final class NetworkIMAPTransport: IMAPTransport, Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "studio.central.gmail.imap")
    private let connectTimeout: Duration

    public init(host: String = "imap.gmail.com", port: UInt16 = 993, connectTimeout: Duration = .seconds(15)) {
        let parameters = NWParameters(tls: NWProtocolTLS.Options())
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        self.connectTimeout = connectTimeout
    }

    public func open() async throws {
        let connection = connection
        let once = ResumeOnce()
        let timeout = connectTimeout
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { continuation.resume() }
                    case .failed(let error):
                        once.run { continuation.resume(throwing: IMAPError.connectionFailed(error.localizedDescription)) }
                        connection.cancel()
                    case .waiting(let error):
                        // No route right now (offline). Fail fast; the watcher backs off and retries.
                        once.run { continuation.resume(throwing: IMAPError.connectionFailed(error.localizedDescription)) }
                        connection.cancel()
                    case .cancelled:
                        once.run { continuation.resume(throwing: IMAPError.connectionClosed) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + seconds) {
                    // Only a connect that never became ready times out. Cancelling unconditionally
                    // here tore down every healthy IDLE connection `connectTimeout` after it opened.
                    once.run {
                        continuation.resume(throwing: IMAPError.connectionFailed("timed out"))
                        connection.cancel()
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
        // After setup, a later failure (network change) just tears the connection down so
        // the pending receive throws and the watcher reconnects.
        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        // Network change: a path that stops being viable, or a better one appearing (Wi-Fi ↔
        // Ethernet, VPN up/down), ends this connection so the watcher reconnects on the new path.
        connection.viabilityUpdateHandler = { viable in
            if !viable { connection.cancel() }
        }
        connection.betterPathUpdateHandler = { better in
            if better { connection.cancel() }
        }
    }

    public func send(_ data: Data) async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: IMAPError.connectionFailed(error.localizedDescription)) }
                else { continuation.resume() }
            })
        }
    }

    public func receive() async throws -> Data {
        let connection = connection
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let error { continuation.resume(throwing: IMAPError.connectionFailed(error.localizedDescription)) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if isComplete { continuation.resume(throwing: IMAPError.connectionClosed) }
                    else { continuation.resume(returning: Data()) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    public func close() async {
        connection.stateUpdateHandler = nil
        connection.viabilityUpdateHandler = nil
        connection.betterPathUpdateHandler = nil
        connection.cancel()
    }
}

/// Runs a continuation-resuming closure at most once (the state handler and the timeout race).
private final class ResumeOnce: Sendable {
    private let done = Mutex(false)
    func run(_ body: () -> Void) {
        let first = done.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { body() }
    }
}
