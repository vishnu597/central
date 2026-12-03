import Foundation
import Testing
import CentralAuth
@testable import CentralGmail

private func outgoing() throws -> RFC5322Message {
    try MessageBuilder.build(.init(from: GmailAddress("s@example.com"), to: [GmailAddress("r@example.com")], subject: "Test", plainText: "Body", messageID: "<stable@example.com>"))
}

@Test func profileLabelsListAndGetFormats() async throws {
    let server = MockServer { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
        let path = request.url!.path
        if path.hasSuffix("/profile") { return try .fixture("profile") }
        if path.hasSuffix("/labels") { return try .fixture("labels") }
        if path.hasSuffix("/threads/t1") { return .json(#"{"id":"t1","historyId":"200","messages":[{"id":"m1","threadId":"t1"}]}"#) }
        if path.hasSuffix("/threads") { return .json(#"{"threads":[{"id":"t1","snippet":"Hello"}],"resultSizeEstimate":1}"#) }
        if path.hasSuffix("/messages/m1") {
            if query(request, "format") == "raw" { return .json(#"{"id":"m1","raw":"RnJvbTogYUBiLmNvbQ0KDQpIaQ"}"#) }
            return try .fixture("message-full")
        }
        #expect(query(request, "q") == "from:someone@example.com")
        #expect(query(request, "labelIds") == "INBOX")
        #expect(query(request, "pageToken") == "opaque+/=")
        #expect(query(request, "maxResults") == "500")
        return try .fixture("messages")
    }
    let client = server.client()
    #expect(try await client.profile().emailAddress == "person@example.com")
    #expect(try await client.labels().map(\.id) == ["INBOX", "Label_1"])
    let page = try await client.listMessages(query: "from:someone@example.com", labelIDs: ["INBOX"], pageToken: "opaque+/=", pageSize: 1000)
    #expect(page.items.map(\.id) == ["m1", "m2"])
    #expect(page.nextPageToken == "older")
    #expect(try await client.getMessage(id: "m1", format: .metadata).id == "m1")
    #expect(try await client.getMessage(id: "m1", format: .full).payload != nil)
    #expect(try await client.getMessage(id: "m1", format: .raw).raw != nil)
    #expect(try await client.listThreads().items.count == 1)
    #expect(try await client.getThread(id: "t1").messages?.count == 1)
    await #expect(throws: GmailError.self) { try await client.getThread(id: "t1", format: .raw) }
}

@Test func mutationsAttachmentsDraftsAndWatchUseExpectedWireShape() async throws {
    let message = try outgoing()
    let server = MockServer { request in
        let path = request.url!.path
        if path.contains("/attachments/") { return .json(#"{"size":3,"data":"_wAB"}"#) }
        if path.hasSuffix("/batchModify") {
            #expect(try jsonBody(request)["ids"] as? [String] == ["m1", "m2"])
            #expect(try jsonBody(request)["addLabelIds"] as? [String] == ["STARRED"])
            return .init(204, data: Data())
        }
        if path.hasSuffix("/modify") {
            #expect(try jsonBody(request)["removeLabelIds"] as? [String] == ["UNREAD"])
        }
        if path.hasSuffix("/watch") {
            #expect(try jsonBody(request)["topicName"] as? String == "projects/project/topics/mail")
            return .json(#"{"historyId":"100","expiration":"2000000000000"}"#)
        }
        if path.hasSuffix("/stop") { return .init(204, data: Data()) }
        if path.contains("/drafts"), !path.hasSuffix("/send") {
            let nested = try #require(jsonBody(request)["message"] as? [String: Any])
            #expect(nested["raw"] as? String == message.base64URL)
            #expect(nested["threadId"] as? String == "t1")
            return .json(#"{"id":"d1","message":{"id":"m1","threadId":"t1"}}"#)
        }
        if path.hasSuffix("/messages/send") {
            #expect(try jsonBody(request)["raw"] as? String == message.base64URL)
            #expect(try jsonBody(request)["threadId"] as? String == "t1")
        }
        if path.hasSuffix("/drafts/send") { #expect(try jsonBody(request)["id"] as? String == "d1") }
        return try .fixture("message-full")
    }
    let client = server.client()
    #expect(try await client.attachment(messageID: "m1", attachmentID: "a1") == Data([255, 0, 1]))
    _ = try await client.modifyMessage(id: "m1", mutation: .read(true))
    try await client.batchModify(ids: ["m1", "m2"], mutation: .starred(true))
    _ = try await client.trashMessage(id: "m1")
    _ = try await client.untrashMessage(id: "m1")
    #expect(try await client.createDraft(message, threadID: "t1").id == "d1")
    #expect(try await client.updateDraft(id: "d1", message: message, threadID: "t1").id == "d1")
    _ = try await client.send(message, threadID: "t1")
    _ = try await client.sendDraft(id: "d1", messageID: message.messageID)
    #expect(try await client.watch(topicName: "projects/project/topics/mail").expiresAt != nil)
    try await client.stopWatch()
    await #expect(throws: GmailError.self) { try await client.batchModify(ids: Array(repeating: "m1", count: 1001), mutation: .archive) }
}

@Test func rateLimitsAndServerErrorsBackOffWithRetryAfter() async throws {
    let count = RequestCount(), delays = Delays()
    let server = MockServer { _ in
        switch count.next() {
        case 1: return .init(429, headers: ["Retry-After": "3"])
        case 2: return .init(503)
        default: return try .fixture("profile")
        }
    }
    let client = server.client(retryPolicy: .init(maximumRetries: 3, initialDelay: 1, maximumDelay: 10, jitter: { 1 }), sleep: { await delays.record($0) })
    _ = try await client.profile()
    #expect(await delays.values == [3, 2])
    #expect(server.requests.count == 3)
}

@Test func retryBudgetIsBoundedAnd403QuotaLimitsAreRetried() async throws {
    let server = MockServer { _ in .json(#"{"error":{"message":"Slow down","errors":[{"reason":"userRateLimitExceeded"}]}}"#, status: 403) }
    let client = server.client(retryPolicy: .init(maximumRetries: 2))
    // Normalized to 429 so the provider maps it to a transient (retry later) failure.
    await #expect(throws: GmailError.http(status: 429, message: "Slow down", retryAfter: nil)) { try await client.profile() }
    #expect(server.requests.count == 3)
}

@Test func unauthorizedRefreshesOnceAndSurfacesReauthentication() async throws {
    let tokens = TestTokens()
    let server = MockServer { request in
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" { return try .fixture("profile") }
        return .init(401)
    }
    _ = try await server.client(tokens: tokens).profile()
    #expect(await tokens.refreshCount == 1)
    let rejected = MockServer { _ in .init(401) }
    await #expect(throws: OAuthError.reauthenticationRequired(accountID: "account-a", reason: .rejectedByProvider)) { try await rejected.client().profile() }
    #expect(rejected.requests.count == 2)
}

@Test func sendsNeverAutomaticallyRetryAmbiguousFailures() async throws {
    let message = try outgoing()
    let server = MockServer { _ in .init(503) }
    await #expect(throws: GmailError.deliveryUncertain(messageID: message.messageID, status: 503)) { try await server.client().send(message) }
    #expect(server.requests.count == 1)
    let timedOut = MockServer { _ in throw URLError(.timedOut) }
    await #expect(throws: GmailError.deliveryUncertain(messageID: message.messageID, status: nil)) { try await timedOut.client().sendDraft(id: "d1", messageID: message.messageID) }
    #expect(timedOut.requests.count == 1)
    let malformed = MockServer { _ in .json("not json") }
    await #expect(throws: GmailError.deliveryUncertain(messageID: message.messageID, status: nil)) { try await malformed.client().send(message) }
    #expect(malformed.requests.count == 1)
}

@Test func cancellationStopsAnIndividualRequest() async throws {
    let server = MockServer { _ in nil }
    let task = Task { try await server.client().profile() }
    for _ in 0..<100 {
        if !server.requests.isEmpty { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(server.requests.count == 1)
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled request unexpectedly succeeded") }
    catch let error as URLError { #expect(error.code == .cancelled) }
    catch is CancellationError { }
}

@Test func quotaExceededWithoutReasonIsThrottlingNotPermanent() async throws {
    let body = #"{"error":{"code":403,"message":"Quota exceeded for quota metric 'Queries' and limit 'Queries per minute per user' of service 'gmail.googleapis.com'","status":"PERMISSION_DENIED"}}"#
    let server = MockServer { _ in .json(body, status: 403) }
    let client = server.client(retryPolicy: .init(maximumRetries: 1))
    do { _ = try await client.profile(); Issue.record("expected a throttling error") }
    catch {
        guard case .transient = GmailMailProvider.providerError(error) else { Issue.record("mapped to \(GmailMailProvider.providerError(error))"); return }
    }
    #expect(server.requests.count == 2)
}

@Test func pacerSpacesRequestsAndHonorsPause() async throws {
    let pacer = GmailRequestPacer(requestsPerSecond: 20, burst: 2, interactiveReserve: 0)
    let clock = ContinuousClock()
    let paced = try await clock.measure { for _ in 0..<6 { try await pacer.acquire() } }
    #expect(paced >= .milliseconds(180)) // 2 from the burst, then 4 at 50 ms each.
    await pacer.pause(for: 0.3)
    let paused = try await clock.measure { try await pacer.acquire() }
    #expect(paused >= .milliseconds(280))
}

@Test func pacerAdaptsToThrottlingAndRecovers() async throws {
    let pacer = GmailRequestPacer(requestsPerSecond: 4, minimumRate: 1, maximumRate: 5, minimumPause: 0, successesPerStep: 2)
    await pacer.throttled(pause: 0)
    #expect(await pacer.rate == 2)
    await pacer.throttled(pause: 0)
    await pacer.throttled(pause: 0)
    #expect(await pacer.rate == 1) // never below the floor
    // Several in-flight requests throttled at once halve the rate only once.
    let burst = GmailRequestPacer(requestsPerSecond: 4, minimumRate: 1, minimumPause: 5)
    for _ in 0..<3 { await burst.throttled(pause: 1) }
    #expect(await burst.rate == 2)
    for _ in 0..<4 { await pacer.succeeded() }
    #expect(await pacer.rate == 1.5)
}

@Test func backgroundWorkLeavesTokensForInteractiveRequests() async throws {
    let pacer = GmailRequestPacer(requestsPerSecond: 1, burst: 4, interactiveReserve: 3)
    let clock = ContinuousClock()
    // Background takes the one token above the reserve...
    try await GmailRequestPacer.$isBackground.withValue(true) { try await pacer.acquire() }
    // ...and interactive requests still get the reserved three immediately.
    let interactive = try await clock.measure { for _ in 0..<3 { try await pacer.acquire() } }
    #expect(interactive < .milliseconds(100))
}

@Test func throttledDraftsAndSendsAreRetriedBecauseGmailRejectedThem() async throws {
    let count = RequestCount()
    let server = MockServer { _ in
        count.next() == 1 ? .json(#"{"error":{"message":"Quota exceeded","errors":[{"reason":"rateLimitExceeded"}]}}"#, status: 403)
                          : .json(#"{"id":"d1","message":{"id":"m1","threadId":"t1"}}"#)
    }
    _ = try await server.client().createDraft(try outgoing())
    #expect(server.requests.count == 2)
}
