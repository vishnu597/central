import Foundation
import Testing
@testable import CentralGmail

@Test func historyPaginatesRefetchesLabelsAndCommitsOnlyFinalCursor() async throws {
    let server = MockServer { request in
        if request.url!.path.hasSuffix("/history") {
            #expect(query(request, "startHistoryId") == "100")
            return try .fixture(query(request, "pageToken") == "h2" ? "history-2" : "history-1")
        }
        let id = request.url!.lastPathComponent
        if id == "m2" { return .init(404) }
        return .json("{\"id\":\"\(id)\",\"threadId\":\"t1\",\"labelIds\":[\"STARRED\"]}")
    }
    let sink = RecordingSink()
    try await server.client().sync(from: .init(accountID: "account-a", historyID: "100")) { await sink.receive($0, accountID: "account-a") }
    let events = await sink.events
    #expect(events.contains(.deleted(messageIDs: ["gone", "m2"])))
    let checkpoints = events.compactMap { event -> GmailHistoryCursor? in if case let .checkpoint(cursor) = event { return cursor }; return nil }
    #expect(checkpoints == [.init(accountID: "account-a", historyID: "200")])
    #expect(events.last == .completed)
    #expect(!events.contains(.snapshotStarted))
    #expect(server.requests.filter { $0.url!.path.hasSuffix("/history") }.count == 2)
}

@Test func expiredHistoryFallsBackToInboxFirstThenBackfillAndCatchesRaces() async throws {
    let server = MockServer { request in
        let path = request.url!.path
        if path.hasSuffix("/history") {
            if query(request, "startHistoryId") == "too-old" { return .init(404) }
            #expect(query(request, "startHistoryId") == "100")
            return .json(#"{"history":[{"id":"190","messagesAdded":[{"message":{"id":"raced"}}]}],"historyId":"200"}"#)
        }
        if path.hasSuffix("/profile") { return try .fixture("profile") }
        if path.hasSuffix("/messages") {
            if query(request, "labelIds") == "INBOX" { return .json(#"{"messages":[{"id":"newest"}],"resultSizeEstimate":1}"#) }
            #expect(query(request, "includeSpamTrash") == "true")
            if query(request, "pageToken") == "older" { return .json(#"{"messages":[{"id":"old"}],"resultSizeEstimate":2}"#) }
            return .json(#"{"messages":[{"id":"newest"}],"nextPageToken":"older","resultSizeEstimate":2}"#)
        }
        return .json("{\"id\":\"\(request.url!.lastPathComponent)\"}")
    }
    let sink = RecordingSink()
    try await server.client().sync(from: .init(accountID: "account-a", historyID: "too-old")) { await sink.receive($0, accountID: "account-a") }
    let events = await sink.events
    #expect(events[0] == .historyExpired)
    #expect(events[1] == .snapshotStarted)
    let phases = events.compactMap { event -> GmailSyncPhase? in if case let .upsert(_, phase, _, _) = event { return phase }; return nil }
    #expect(phases == [.inbox, .backfill, .backfill, .incremental])
    let requests = server.requests
    let inboxIndex = try #require(requests.firstIndex { query($0, "labelIds") == "INBOX" })
    let backfillIndex = try #require(requests.firstIndex { $0.url!.path.hasSuffix("/messages") && query($0, "labelIds") == nil })
    #expect(inboxIndex < backfillIndex)
    #expect(events.contains(.snapshotCompleted))
    #expect(await sink.cursor(for: "account-a") == .init(accountID: "account-a", historyID: "200"))
}

private struct ClosedRelay: PushNotificationRelay {
    func notifications(for accountID: AccountID) async -> AsyncThrowingStream<MailPushNotification, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

@Test func closedRelayFallsBackToPollingAndRunCanBeCancelled() async throws {
    let counter = RequestCount()
    let server = MockServer { _ in
        let value = counter.next()
        return .json("{\"historyId\":\"\(100 + value)\"}")
    }
    let sink = RecordingSink(cursor: .init(accountID: "account-a", historyID: "100"))
    let coordinator = GmailSyncCoordinator(client: server.client(), sink: sink, pollingInterval: 1)
    let task = Task { try await coordinator.run(relay: ClosedRelay()) }
    defer { task.cancel() }
    for _ in 0..<150 {
        if server.requests.count >= 2 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(server.requests.count >= 2)
    task.cancel()
    do { try await task.value }
    catch is CancellationError { }
    #expect(await sink.cursor(for: "account-a")?.historyID != "100")
}

private enum SinkFailure: Error { case diskFull }

@Test func sinkFailureDoesNotAdvanceHistoryAndCursorCannotCrossAccounts() async throws {
    let server = MockServer { request in
        if request.url!.path.hasSuffix("/history") { return try .fixture("history-2") }
        return try .fixture("message-full")
    }
    let client = server.client()
    await #expect(throws: SinkFailure.self) {
        try await client.sync(from: .init(accountID: "account-a", historyID: "100")) { _ in throw SinkFailure.diskFull }
    }
    let before = server.requests.count
    await #expect(throws: GmailError.self) {
        try await client.sync(from: .init(accountID: "account-b", historyID: "100")) { _ in }
    }
    #expect(server.requests.count == before)
}

@Test func wakingAndMissedPushHintsAlwaysReplayDurableHistory() async throws {
    let server = MockServer { request in
        #expect(request.url!.path.hasSuffix("/history"))
        let previous = query(request, "startHistoryId")
        if previous == "100" { return .json(#"{"historyId":"200"}"#) }
        #expect(previous == "200")
        return .json(#"{"historyId":"300"}"#)
    }
    let sink = RecordingSink(cursor: .init(accountID: "account-a", historyID: "100"))
    let coordinator = GmailSyncCoordinator(client: server.client(), sink: sink)
    try await coordinator.recoverAfterWake()
    try await coordinator.recoverAfterWake()
    #expect(await sink.cursor(for: "account-a")?.historyID == "300")
    #expect(server.requests.count == 2)
}
