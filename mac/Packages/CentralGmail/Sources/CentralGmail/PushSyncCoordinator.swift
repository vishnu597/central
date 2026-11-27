import Foundation

public struct WatchRegistration: Decodable, Sendable, Equatable {
    public let historyID: String
    public let expiration: String
    public var expiresAt: Date? { Double(expiration).map { Date(timeIntervalSince1970: $0 / 1000) } }
    enum CodingKeys: String, CodingKey { case historyID = "historyId", expiration }
}

public struct MailPushNotification: Sendable {
    public let accountID: AccountID
    public let historyID: String?
    public init(accountID: AccountID, historyID: String? = nil) { self.accountID = accountID; self.historyID = historyID }
}

/// A relay carries account-scoped change hints only, never message bodies or OAuth tokens.
/// Authenticate/account-authorize the relay connection in the app's implementation.
public protocol PushNotificationRelay: Sendable {
    func notifications(for accountID: AccountID) async -> AsyncThrowingStream<MailPushNotification, any Error>
}

public protocol GmailSyncSink: Sendable {
    func cursor(for accountID: AccountID) async throws -> GmailHistoryCursor?
    /// A checkpoint must be persisted only once every preceding event is durable.
    func receive(_ event: GmailSyncEvent, accountID: AccountID) async throws
}

/// Run in an app-owned Task. Polling remains active if the relay disconnects or drops hints.
public actor GmailSyncCoordinator {
    private let client: GmailClient
    private let sink: any GmailSyncSink
    private let pollingInterval: TimeInterval
    private let topicName: String?
    private let onError: @Sendable (any Error) async -> Void
    private var activeSync: Task<Void, any Error>?
    private var watch: WatchRegistration?
    private var watchRenewedAt: Date?
    private var isRunning = false

    public init(client: GmailClient, sink: any GmailSyncSink, pollingInterval: TimeInterval = 60,
                topicName: String? = nil, onError: @escaping @Sendable (any Error) async -> Void = { _ in }) {
        self.client = client; self.sink = sink; self.pollingInterval = max(1, pollingInterval)
        self.topicName = topicName; self.onError = onError
    }

    public func synchronize() async throws {
        try Task.checkCancellation()
        if let activeSync { return try await activeSync.value }
        let client = client, sink = sink
        let task = Task {
            let cursor = try await sink.cursor(for: client.accountID)
            try await client.sync(from: cursor) { event in try await sink.receive(event, accountID: client.accountID) }
        }
        activeSync = task
        defer { activeSync = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Call from NSWorkspace.didWakeNotification and network-path restoration. Hints may be missed during sleep.
    public func recoverAfterWake() async throws {
        try await synchronize()
        try await renewWatchIfNeeded()
    }

    public func run(relay: (any PushNotificationRelay)? = nil) async throws {
        guard !isRunning else { throw GmailError.invalidArgument("Coordinator is already running") }
        isRunning = true
        defer { isRunning = false }
        await syncAndRenew()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(self.pollingInterval))
                    await self.syncAndRenew()
                }
            }
            if let relay {
                group.addTask {
                    do {
                        let stream = await relay.notifications(for: self.client.accountID)
                        for try await hint in stream {
                            try Task.checkCancellation()
                            guard hint.accountID == self.client.accountID else { continue }
                            // A hint's history ID is never a replacement for a durable sync checkpoint.
                            await self.syncAndRenew()
                        }
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        await self.onError(error)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func syncAndRenew() async {
        do { try await synchronize() }
        catch { if !Task.isCancelled { await onError(error) } }
        guard !Task.isCancelled else { return }
        do { try await renewWatchIfNeeded() }
        catch { if !Task.isCancelled { await onError(error) } }
    }

    private func renewWatchIfNeeded() async throws {
        guard let topicName else { return }
        // Renew at least daily and before expiry. Polling/history cover renewal failures.
        if let expiration = watch?.expiresAt, expiration.timeIntervalSinceNow > 24 * 60 * 60,
           let renewed = watchRenewedAt, Date().timeIntervalSince(renewed) < 24 * 60 * 60 { return }
        watch = try await client.watch(topicName: topicName)
        watchRenewedAt = Date()
    }
}
