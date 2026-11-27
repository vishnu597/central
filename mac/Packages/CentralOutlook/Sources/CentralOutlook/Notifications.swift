import Foundation
import Security

public struct GraphSubscription: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let expirationDateTime: Date
    public let resource: String?
    public let clientState: String?
    public let notificationUrl: URL?
    public let lifecycleNotificationUrl: URL?
    public func needsRenewal(now: Date = .now, leadTime: TimeInterval = 3600) -> Bool {
        expirationDateTime.timeIntervalSince(now) <= leadTime
    }
}
public struct RelayConfiguration: Sendable, Equatable {
    public let notificationURL: URL
    public let lifecycleURL: URL
    public let clientState: String
    public init(notificationURL: URL, lifecycleURL: URL, clientState: String) throws {
        for endpoint in [notificationURL, lifecycleURL] {
            guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil else {
                throw OutlookError.invalidArgument("Relay requires HTTPS endpoints")
            }
        }
        guard (16...128).contains(clientState.utf8.count) else {
            throw OutlookError.invalidArgument("Relay requires a 16...128 byte clientState secret")
        }
        self.notificationURL = notificationURL; self.lifecycleURL = lifecycleURL; self.clientState = clientState
    }
    public static func randomClientState() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw OutlookError.invalidResponse("Secure random generation failed") }
        return Data(bytes).base64EncodedString()
    }
}
public struct GraphNotification: Codable, Sendable, Equatable {
    public let subscriptionId: String
    public let clientState: String?
    public let changeType: String?
    public let resource: String?
    public let lifecycleEvent: String?
    public init(subscriptionId: String, clientState: String?, changeType: String? = nil, resource: String? = nil, lifecycleEvent: String? = nil) {
        self.subscriptionId = subscriptionId; self.clientState = clientState; self.changeType = changeType
        self.resource = resource; self.lifecycleEvent = lifecycleEvent
    }
    public static func decodeEnvelope(_ data: Data) throws -> [GraphNotification] {
        try Wire.decoder().decode(Envelope.self, from: data).value
    }
    private struct Envelope: Decodable { let value: [GraphNotification] }
}
public enum RelayEvent: Sendable { case reconnected, notification(GraphNotification) }
/// A host-provided authenticated WebSocket/SSE channel from a webhook relay. No backend is shipped here.
/// The relay answers Graph's validation challenge and authenticates delivery to this account's client.
public protocol NotificationRelayChannel: Sendable {
    func events() async throws -> AsyncThrowingStream<RelayEvent, any Error>
}
public protocol SubscriptionStore: Sendable {
    func load() async throws -> GraphSubscription?
    func save(_ subscription: GraphSubscription?) async throws
}

extension GraphMailProvider {
    public func createSubscription(relay: RelayConfiguration, resource: String = "me/messages",
                                   expiration: Date = Date.now.addingTimeInterval(6 * 86400)) async throws -> GraphSubscription {
        try validateSubscriptionExpiration(expiration)
        guard resource == "me/messages" || resource == "me/mailFolders('inbox')/messages" else { throw OutlookError.invalidArgument("Unsupported mail subscription resource") }
        let date = ISO8601DateFormatter().string(from: expiration)
        return try await post(GraphSubscription.self, path: "subscriptions", body: .object([
            "changeType": .string("created,updated,deleted"), "resource": .string(resource),
            "notificationUrl": .string(relay.notificationURL.absoluteString), "lifecycleNotificationUrl": .string(relay.lifecycleURL.absoluteString),
            "expirationDateTime": .string(date), "clientState": .string(relay.clientState), "includeResourceData": .bool(false)]))
    }
    public func renewSubscription(id: String, expiration: Date = Date.now.addingTimeInterval(6 * 86400)) async throws -> GraphSubscription {
        try validateSubscriptionExpiration(expiration)
        let response = try await transport.request(transport.url("subscriptions/\(GraphTransport.segment(id))"), method: "PATCH",
            body: Wire.encoder().encode(JSONValue.object(["expirationDateTime": .string(ISO8601DateFormatter().string(from: expiration))])))
        return try Wire.decoder().decode(GraphSubscription.self, from: response.data)
    }
    public func reauthorizeSubscription(id: String) async throws {
        _ = try await transport.request(transport.url("subscriptions/\(GraphTransport.segment(id))/reauthorize"), method: "POST", safety: .never)
    }
    public func deleteSubscription(id: String) async throws {
        _ = try await transport.request(transport.url("subscriptions/\(GraphTransport.segment(id))"), method: "DELETE")
    }
    private func validateSubscriptionExpiration(_ expiration: Date) throws {
        guard expiration > .now.addingTimeInterval(60), expiration < .now.addingTimeInterval(7 * 86400) else {
            throw OutlookError.invalidArgument("Mail subscription expiry must be in the future and under seven days")
        }
    }
}

public enum RecoveryEvent: Sendable {
    case polling, relayConnected
    case synchronized(folderID: String)
    case failure(folderID: String?, error: any Error)
}

/// One controller per account. Notifications are hints; delta remains the source of truth.
/// Start run() in a host-owned Task, cancel it on disconnect, and call recoverAfterWake() on NSWorkspace wake.
public actor MailRecoveryController {
    private let provider: GraphMailProvider
    private let folders: [String]
    private let syncStore: any GraphFolderSyncStore
    private let subscriptionStore: (any SubscriptionStore)?
    private let relay: (any NotificationRelayChannel)?
    private let relayConfiguration: RelayConfiguration?
    private let pollInterval: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let onEvent: @Sendable (RecoveryEvent) async -> Void
    private var subscription: GraphSubscription?
    private var running = false
    private var recovering = false
    private var pending = false

    public init(provider: GraphMailProvider, folderIDs: [String], syncStore: any GraphFolderSyncStore,
                subscriptionStore: (any SubscriptionStore)? = nil, relay: (any NotificationRelayChannel)? = nil,
                relayConfiguration: RelayConfiguration? = nil, pollInterval: TimeInterval = 60,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                onEvent: @escaping @Sendable (RecoveryEvent) async -> Void = { _ in }) throws {
        guard !folderIDs.isEmpty, pollInterval >= 1, (relay == nil) == (relayConfiguration == nil),
              relay == nil || subscriptionStore != nil else { throw OutlookError.invalidArgument("Relay needs configuration and durable subscription store; polling interval must be positive") }
        var seen = Set<String>()
        self.provider = provider; folders = folderIDs.filter { seen.insert($0).inserted }; self.syncStore = syncStore
        self.subscriptionStore = subscriptionStore; self.relay = relay; self.relayConfiguration = relayConfiguration
        self.pollInterval = pollInterval; self.sleep = sleep; self.onEvent = onEvent
    }
    public func run() async throws {
        guard !running else { throw OutlookError.invalidArgument("Recovery controller is already running") }
        running = true; defer { running = false }
        subscription = try await subscriptionStore?.load()
        await recoverAfterWake()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.pollLoop() }
            if let relay { group.addTask { try await self.relayLoop(relay) } }
            defer { group.cancelAll() }
            try await group.waitForAll()
        }
    }
    /// Coalesces concurrent events; if a notification arrives mid-sync another round runs afterwards.
    public func recoverAfterWake() async {
        pending = true
        guard !recovering else { return }
        recovering = true; defer { recovering = false }
        while pending && !Task.isCancelled {
            pending = false
            do { try await ensureSubscription() }
            catch { await onEvent(.failure(folderID: nil, error: error)) }
            for folderID in folders {
                if Task.isCancelled { return }
                do {
                    let checkpoint = try await syncStore.checkpoint(folderID: folderID)
                    try await provider.sync(folderID: folderID, checkpoint: checkpoint) { [syncStore] event in try await syncStore.apply(event) }
                    await onEvent(.synchronized(folderID: folderID))
                } catch { await onEvent(.failure(folderID: folderID, error: error)) }
            }
        }
    }
    /// Public for hosts whose relay uses callbacks. Invalid or cross-account notification secrets are ignored.
    public func receive(_ notification: GraphNotification) async {
        guard let config = relayConfiguration, let subscription,
              notification.subscriptionId == subscription.id,
              Self.constantTimeEqual(notification.clientState ?? "", config.clientState) else { return }
        do {
            switch notification.lifecycleEvent {
            case "subscriptionRemoved":
                self.subscription = nil; try await subscriptionStore?.save(nil)
            case "reauthorizationRequired":
                try await provider.reauthorizeSubscription(id: subscription.id)
                let renewed = try await provider.renewSubscription(id: subscription.id)
                try await subscriptionStore?.save(renewed); self.subscription = renewed
            case "missed", nil: break
            default: return
            }
        } catch { await onEvent(.failure(folderID: nil, error: error)) }
        await recoverAfterWake()
    }
    public func disconnect() async throws {
        if let subscription {
            do { try await provider.deleteSubscription(id: subscription.id) }
            catch let error as GraphHTTPError where error.status == 404 { /* Already expired or removed. */ }
            try await subscriptionStore?.save(nil); self.subscription = nil
        }
        // The host cancels run() before calling this to avoid recreating a subscription.
    }
    private func pollLoop() async throws {
        while true {
            try await sleep(pollInterval); try Task.checkCancellation()
            await onEvent(.polling); await recoverAfterWake()
        }
    }
    private func relayLoop(_ channel: any NotificationRelayChannel) async throws {
        while !Task.isCancelled {
            do {
                let events = try await channel.events()
                await onEvent(.relayConnected); await recoverAfterWake()
                for try await event in events {
                    try Task.checkCancellation()
                    switch event {
                    case .reconnected: await recoverAfterWake()
                    case .notification(let notification): await receive(notification)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { await onEvent(.failure(folderID: nil, error: error)) }
            // Polling runs independently while reconnecting or when the stream closes.
            try await sleep(min(30, pollInterval))
        }
    }
    private func ensureSubscription() async throws {
        guard let config = relayConfiguration, let store = subscriptionStore else { return }
        if let current = subscription, current.needsRenewal() {
            if current.expirationDateTime > .now {
                do {
                    let renewed = try await provider.renewSubscription(id: current.id)
                    try await store.save(renewed); subscription = renewed; return
                } catch let error as GraphHTTPError where error.status == 404 { /* Recreate below. */ }
            }
            subscription = nil; try await store.save(nil)
        }
        if subscription == nil {
            let created = try await provider.createSubscription(relay: config)
            try await store.save(created); subscription = created
        }
    }
    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8); let right = Array(b.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
