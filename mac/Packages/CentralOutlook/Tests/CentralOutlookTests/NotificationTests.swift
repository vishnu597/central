import Foundation
import Testing
@testable import CentralOutlook

private let subscriptionJSON = #"{"id":"sub","expirationDateTime":"2099-01-01T00:00:00Z","resource":"me/messages","clientState":"client-state-secret"}"#
private let emptyDelta = #"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=done"}"#

actor SyncStoreSpy: GraphFolderSyncStore {
    var current: GraphSyncCheckpoint?
    var events: [GraphSyncEvent] = []
    func checkpoint(folderID: String) -> GraphSyncCheckpoint? { current }
    func apply(_ event: GraphSyncEvent) {
        events.append(event)
        if case .page(let page) = event { current = page.checkpoint }
    }
}
actor SubscriptionStoreSpy: SubscriptionStore {
    var current: GraphSubscription?
    var saves = 0
    init(_ current: GraphSubscription? = nil) { self.current = current }
    func load() -> GraphSubscription? { current }
    func save(_ subscription: GraphSubscription?) { current = subscription; saves += 1 }
}
actor PollClock {
    var calls = 0
    func sleep(_ delay: TimeInterval) throws {
        calls += 1
        if calls > 1 { throw CancellationError() }
    }
}
struct DummyRelay: NotificationRelayChannel {
    func events() -> AsyncThrowingStream<RelayEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

struct NotificationTests {
    func config() throws -> RelayConfiguration {
        try .init(notificationURL: #require(URL(string: "https://relay.example.test/notifications")),
                  lifecycleURL: #require(URL(string: "https://relay.example.test/lifecycle")), clientState: "client-state-secret")
    }
    @Test func subscriptionAPIsTrackExpiry() async throws {
        let h = try await Harness.make([
            .init(subscriptionJSON, status: 201) {
                #expect($0.url?.path == "/v1.0/subscriptions")
                #expect(jsonBody($0)["changeType"] == .string("created,updated,deleted"))
                #expect(jsonBody($0)["includeResourceData"] == .bool(false))
                #expect(jsonBody($0)["lifecycleNotificationUrl"] == .string("https://relay.example.test/lifecycle"))
            }, .init(subscriptionJSON) { #expect($0.httpMethod == "PATCH") },
            .init("", status: 204) { #expect($0.url?.path.hasSuffix("/reauthorize") == true) },
            .init("", status: 204) { #expect($0.httpMethod == "DELETE") }
        ])
        let sub = try await h.provider.createSubscription(relay: config())
        #expect(!sub.needsRenewal()); #expect(sub.needsRenewal(now: sub.expirationDateTime))
        _ = try await h.provider.renewSubscription(id: sub.id)
        try await h.provider.reauthorizeSubscription(id: sub.id)
        try await h.provider.deleteSubscription(id: sub.id)
        await #expect(throws: OutlookError.self) { try await h.provider.renewSubscription(id: sub.id, expiration: .now.addingTimeInterval(8 * 86400)) }
        await h.done()
    }
    @Test func lifecycleEventsValidateSecretAndRecoverWithDelta() async throws {
        let h = try await Harness.make([
            .init(subscriptionJSON, status: 201), .init(emptyDelta),
            .init(emptyDelta) { #expect(query($0, "$deltatoken") == "done") },
            .init("", status: 204), .init(subscriptionJSON), .init(emptyDelta),
            .init(subscriptionJSON, status: 201), .init(emptyDelta), .init("", status: 204)
        ])
        let store = SyncStoreSpy(); let subscriptions = SubscriptionStoreSpy()
        let controller = try MailRecoveryController(provider: h.provider, folderIDs: ["inbox"], syncStore: store,
            subscriptionStore: subscriptions, relay: DummyRelay(), relayConfiguration: config())
        await controller.recoverAfterWake()
        #expect(await h.scenario.requests.count == 2)
        await controller.receive(.init(subscriptionId: "sub", clientState: "wrong", lifecycleEvent: "missed"))
        await controller.receive(.init(subscriptionId: "other-account", clientState: "client-state-secret", lifecycleEvent: "missed"))
        #expect(await h.scenario.requests.count == 2)
        await controller.receive(.init(subscriptionId: "sub", clientState: "client-state-secret", lifecycleEvent: "missed"))
        await controller.receive(.init(subscriptionId: "sub", clientState: "client-state-secret", lifecycleEvent: "reauthorizationRequired"))
        await controller.receive(.init(subscriptionId: "sub", clientState: "client-state-secret", lifecycleEvent: "subscriptionRemoved"))
        #expect(await store.events.filter { if case .page = $0 { true } else { false } }.count == 4)
        try await controller.disconnect()
        #expect(await subscriptions.current == nil)
        await h.done()
    }
    @Test func pollingWorksWithoutRelayAndRecoversAfterWake() async throws {
        let h = try await Harness.make([.init(emptyDelta), .init(emptyDelta), .init(emptyDelta)])
        let store = SyncStoreSpy(); let clock = PollClock(); let reported = Recorder<RecoveryEvent>()
        let controller = try MailRecoveryController(provider: h.provider, folderIDs: ["inbox"], syncStore: store,
            sleep: { try await clock.sleep($0) }, onEvent: { await reported.add($0) })
        await #expect(throws: CancellationError.self) { try await controller.run() }
        #expect(await store.events.count == 3) // begin + initial page + incremental page
        await controller.recoverAfterWake()
        #expect(await store.events.count == 4)
        #expect(await reported.values.contains { if case .polling = $0 { true } else { false } })
        await h.done()
    }
    @Test func notificationEnvelopeAndSecureConfiguration() throws {
        let data = Data(#"{"value":[{"subscriptionId":"sub","clientState":"client-state-secret","lifecycleEvent":"missed"}]}"#.utf8)
        #expect(try GraphNotification.decodeEnvelope(data).first?.lifecycleEvent == "missed")
        #expect(try RelayConfiguration.randomClientState().count >= 32)
        #expect(throws: OutlookError.self) {
            try RelayConfiguration(notificationURL: #require(URL(string: "http://relay.example.test")), lifecycleURL: #require(URL(string: "https://relay.example.test")), clientState: "secret")
        }
    }
}
