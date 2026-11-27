import CentralCore
import Foundation
import Testing
@testable import CentralGmail

@Test func providerMapsFullMessagesAndSnapshotEvents() async throws {
    let server = MockServer { request in
        let path = request.url!.path
        if path.hasSuffix("/profile") { return try .fixture("profile") }
        if path.hasSuffix("/history") { return .json(#"{"historyId":"300"}"#) }
        if path.hasSuffix("/messages") {
            if query(request, "labelIds") == "INBOX" { return .json(#"{"messages":[{"id":"m1"}],"resultSizeEstimate":1}"#) }
            return .json(#"{"messages":[{"id":"m1"}],"resultSizeEstimate":1}"#)
        }
        return try .fixture("message-full")
    }
    let provider = GmailMailProvider(client: server.client())
    let events = Recorder()
    try await provider.sync(from: []) { await events.add($0) }
    let recorded = await events.values
    #expect(recorded.first == .snapshotStarted(scope: ""))
    #expect(recorded.contains(.snapshotCompleted(scope: "")))
    let batches = recorded.compactMap { event -> SyncBatch? in if case .batch(let batch) = event { return batch }; return nil }
    #expect(batches.map(\.phase) == [.initial, .backfill, .incremental])
    let first = try #require(batches.first?.upserts.first)
    #expect(first.providerThreadId == "t1")
    #expect(first.subject == "Hello ✓")
    #expect(first.isStarred && first.isRead)
    #expect(first.folderProviderIds == ["INBOX", "STARRED"])
    #expect(first.bodyText == "Price = 3D" || first.bodyText?.hasPrefix("Price") == true)
    #expect(first.bodyHTML == "<p>Hello</p>")
    #expect(first.attachments.map(\.providerAttachmentId) == ["remote-inline", "remote-pdf"])
    #expect(first.attachments.first?.isInline == true)
    #expect(batches.last?.cursor == SyncCursor(kind: .gmailHistoryId, value: "300"))
}

@Test func providerArchivesThreadsAndMapsErrors() async throws {
    let server = MockServer { request in
        if request.url!.path.contains("/threads/gone/") { return .init(404) }
        if request.url!.path.contains("/threads/busy/") { return .init(503, headers: ["Retry-After": "7"]) }
        return .json(#"{"id":"t1"}"#)
    }
    let provider = GmailMailProvider(client: server.client(retryPolicy: .init(maximumRetries: 0)))
    try await provider.apply(.archive, to: ["t1"])
    let request = try #require(server.requests.last)
    #expect(request.url!.path.hasSuffix("/threads/t1/modify"))
    #expect(try jsonBody(request)["removeLabelIds"] as? [String] == ["INBOX", "SPAM", "TRASH"])
    try await provider.apply(.trash, to: ["t2"])
    #expect(server.requests.last!.url!.path.hasSuffix("/threads/t2/trash"))
    await #expect(throws: MailProviderError.notFound) { try await provider.apply(.markRead, to: ["gone"]) }
    await #expect(throws: MailProviderError.transient("Gmail returned HTTP 503", retryAfter: 7)) {
        try await provider.apply(.markRead, to: ["busy"])
    }
    await #expect(throws: MailProviderError.self) { try await provider.apply(.deletePermanently, to: ["t1"]) }
}

@Test func providerSendsWithStableMessageIDAndFindsSentCopies() async throws {
    let server = MockServer { request in
        if request.url!.path.hasSuffix("/messages/send") { return .json(#"{"id":"sent-1","threadId":"t9"}"#) }
        #expect(query(request, "q") == "in:sent rfc822msgid:<abc@example.com>")
        return .json(#"{"messages":[{"id":"sent-1","threadId":"t9"}]}"#)
    }
    let provider = GmailMailProvider(client: server.client())
    let receipt = try await provider.send(SendRequest(
        accountID: "account-a", messageIDHeader: "<abc@example.com>", from: EmailAddress("me@example.com"),
        to: [EmailAddress("you@example.com", name: "You")], subject: "Hi", body: MessageBody(plainText: "Hello")))
    #expect(receipt == SentMessageReceipt(remoteMessageID: "sent-1", conversationID: "t9"))
    let raw = try #require(try jsonBody(server.requests[0])["raw"] as? String)
    let wire = String(decoding: try Base64URL.decode(raw), as: UTF8.self)
    #expect(wire.contains("Message-ID: <abc@example.com>"))
    #expect(try await provider.findSentMessage(messageIDHeader: "<abc@example.com>")?.remoteMessageID == "sent-1")
}

private actor Recorder {
    var values: [ProviderSyncEvent] = []
    func add(_ value: ProviderSyncEvent) { values.append(value) }
}
