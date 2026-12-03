import CentralCore
import Foundation
import Testing
@testable import CentralGmail

private func draftRequest(attach: URL? = nil) -> SendRequest {
    SendRequest(accountID: "account-a", messageIDHeader: "<draft.abc@example.com>", from: EmailAddress("me@example.com", name: "Me"),
                to: [EmailAddress("you@example.com")], bcc: [EmailAddress("hidden@example.com")], subject: "Plan",
                body: MessageBody(plainText: "Draft body"),
                attachments: attach.map { [OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", fileURL: $0, byteCount: 5)] } ?? [],
                inReplyTo: "<parent@example.com>", references: ["<parent@example.com>"], conversationID: "t7")
}

private func decodedRaw(_ request: URLRequest) throws -> String {
    let body = try jsonBody(request)
    let message = try #require(body["message"] as? [String: Any])
    #expect(message["threadId"] as? String == "t7")
    return String(decoding: try Base64URL.decode(try #require(message["raw"] as? String)), as: UTF8.self)
}

@Test func createsThenUpdatesDraftsWithFullMIME() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("gmail-draft-\(UUID().uuidString).txt")
    try Data("hello".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = MockServer { request in
        let path = request.url!.path
        if request.httpMethod == "POST", path.hasSuffix("/drafts") { return .json(#"{"id":"r-1","message":{"id":"m-1","threadId":"t7"}}"#) }
        if request.httpMethod == "PUT", path.hasSuffix("/drafts/r-1") { return .json(#"{"id":"r-1","message":{"id":"m-2","threadId":"t7"}}"#) }
        return .init(404)
    }
    let provider = GmailMailProvider(client: server.client())
    let created = try await provider.saveDraft(draftRequest(attach: file), replacing: nil)
    #expect(created == RemoteDraftRef(draftID: "r-1", messageID: "m-1", conversationID: "t7", version: "m-1",
                                      messageIDHeader: "<draft.abc@example.com>"))
    let create = try #require(server.requests.first)
    #expect(create.httpMethod == "POST")
    let raw = try decodedRaw(create)
    #expect(raw.contains("Message-ID: <draft.abc@example.com>"))
    #expect(raw.contains("In-Reply-To: <parent@example.com>"))
    #expect(raw.contains("Bcc: hidden@example.com"))
    #expect(raw.contains("multipart/mixed"))
    #expect(raw.contains("aGVsbG8")) // the attachment bytes ride along

    let updated = try await provider.saveDraft(draftRequest(), replacing: created)
    #expect(updated.draftID == "r-1")
    #expect(updated.version == "m-2") // every update is a new Gmail message
    let update = try #require(server.requests.last)
    #expect(update.httpMethod == "PUT")
    #expect(update.url!.path.hasSuffix("/drafts/r-1"))
    #expect(try decodedRaw(update).contains("Message-ID: <draft.abc@example.com>"))
}

@Test func updatingAMissingDraftReportsNotFound() async throws {
    let server = MockServer { _ in .init(404) }
    let provider = GmailMailProvider(client: server.client())
    let gone = RemoteDraftRef(draftID: "r-9", messageID: "m-9", version: "m-9")
    await #expect(throws: MailProviderError.notFound) { try await provider.saveDraft(draftRequest(), replacing: gone) }
    await #expect(throws: MailProviderError.notFound) { try await provider.deleteDraft("r-9") }
}

@Test func listsPagesGetsFindsAndDeletesDrafts() async throws {
    let server = MockServer { request in
        let path = request.url!.path
        if request.httpMethod == "DELETE" { return .init(204, data: Data()) }
        if path.hasSuffix("/drafts/r-1") {
            #expect(query(request, "format") == "full")
            return .json(#"{"id":"r-1","message":{"id":"m-1","threadId":"t1","labelIds":["DRAFT"],"payload":{"mimeType":"text/plain","headers":[{"name":"Subject","value":"Hi"},{"name":"To","value":"you@example.com"},{"name":"Message-ID","value":"<web@mail.gmail.com>"}],"body":{"size":5,"data":"SGVsbG8"}}}}"#)
        }
        if let q = query(request, "q") {
            #expect(q == "rfc822msgid:<draft.abc@example.com>")
            return .json(#"{"drafts":[{"id":"r-5","message":{"id":"m-5","threadId":"t5"}}]}"#)
        }
        if query(request, "pageToken") == "p2" { return .json(#"{"drafts":[{"id":"r-2","message":{"id":"m-2","threadId":"t2"}}]}"#) }
        return .json(#"{"drafts":[{"id":"r-1","message":{"id":"m-1","threadId":"t1"}}],"nextPageToken":"p2"}"#)
    }
    let provider = GmailMailProvider(client: server.client())
    #expect(try await provider.drafts().map(\.draftID) == ["r-1", "r-2"])
    let draft = try await provider.draft(id: "r-1")
    #expect(draft.ref.version == "m-1")
    #expect(draft.ref.messageIDHeader == "<web@mail.gmail.com>")
    #expect(draft.message.subject == "Hi")
    #expect(draft.message.isDraft)
    #expect(draft.message.bodyText == "Hello")
    #expect(try await provider.findDraft(messageIDHeader: "<draft.abc@example.com>")?.draftID == "r-5")
    try await provider.deleteDraft("r-1")
    let delete = try #require(server.requests.last)
    #expect(delete.httpMethod == "DELETE")
    #expect(delete.url!.path.hasSuffix("/drafts/r-1"))
}
