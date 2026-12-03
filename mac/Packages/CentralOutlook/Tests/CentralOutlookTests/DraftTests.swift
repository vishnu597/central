import CentralCore
import Foundation
import Testing
@testable import CentralOutlook

private func request(_ attachments: [OutgoingAttachment] = []) -> SendRequest {
    SendRequest(accountID: "outlook-test", messageIDHeader: "<draft.abc@example.com>", from: CentralCore.EmailAddress("me@example.com"),
                to: [CentralCore.EmailAddress("you@example.com", name: "You")], bcc: [CentralCore.EmailAddress("hidden@example.com")],
                subject: "Plan", body: MessageBody(plainText: "Draft body"), attachments: attachments)
}

private func first(_ value: JSONValue?) -> JSONValue? {
    if case .array(let items)? = value { return items.first }
    return nil
}

struct OutlookDraftTests {
    @Test func createsDraftWithCorrelationHeaderAndAttachments() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outlook-draft-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let h = try await Harness.make([
            .init(#"{"id":"d1","conversationId":"c1","changeKey":"k1","isDraft":true}"#) { request in
                #expect(request.httpMethod == "POST")
                #expect(request.url?.path == "/v1.0/me/messages")
                let body = jsonBody(request)
                #expect(body["subject"]?.string == "Plan")
                #expect(body["body"]?["contentType"]?.string == "text")
                #expect(first(body["toRecipients"])?["emailAddress"]?["address"]?.string == "you@example.com")
                #expect(first(body["bccRecipients"])?["emailAddress"]?["address"]?.string == "hidden@example.com")
                #expect(first(body["internetMessageHeaders"])?["name"]?.string == "x-central-operation-id")
                #expect(first(body["internetMessageHeaders"])?["value"]?.string == "_draft.abc_example.com_")
            },
            .init(#"{"id":"a1","name":"notes.txt"}"#, status: 201) { request in
                #expect(request.httpMethod == "POST")
                #expect(request.url?.path == "/v1.0/me/messages/d1/attachments")
                #expect(jsonBody(request)["name"]?.string == "notes.txt")
            },
            .init(#"{"id":"d1","conversationId":"c1","changeKey":"k2"}"#) { request in
                #expect(request.httpMethod == "GET")
                #expect(query(request, "$select")?.contains("changeKey") == true)
            },
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        let attachment = OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", fileURL: file, byteCount: 5)
        let ref = try await provider.saveDraft(request([attachment]), replacing: nil)
        #expect(ref == RemoteDraftRef(draftID: "d1", messageID: "d1", conversationID: "c1", version: "k2",
                                      messageIDHeader: "<draft.abc@example.com>"))
        await h.done()
    }

    @Test func updatePatchesContentAndRemovesDroppedAttachments() async throws {
        let h = try await Harness.make([
            .init(#"{"id":"d1","changeKey":"k3","hasAttachments":true}"#) { request in
                #expect(request.httpMethod == "PATCH")
                #expect(request.url?.path == "/v1.0/me/messages/d1")
                #expect(jsonBody(request)["ccRecipients"] == .array([])) // cleared fields are sent explicitly
            },
            .init(##"{"value":[{"@odata.type":"#microsoft.graph.fileAttachment","id":"a1","name":"old.pdf","isInline":false}]}"##) {
                #expect($0.url?.path == "/v1.0/me/messages/d1/attachments")
            },
            .init("", status: 204) { request in
                #expect(request.httpMethod == "DELETE")
                #expect(request.url?.path == "/v1.0/me/messages/d1/attachments/a1")
            },
            .init(#"{"id":"d1","changeKey":"k4"}"#),
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        let ref = try await provider.saveDraft(request(), replacing: RemoteDraftRef(draftID: "d1", messageID: "d1", version: "k2"))
        #expect(ref.version == "k4")
        await h.done()
    }

    @Test func listsFindsGetsAndDeletesDrafts() async throws {
        let page = #"{"value":[{"id":"d1","changeKey":"k1","isDraft":true},{"id":"d2","changeKey":"k9","isDraft":true,"internetMessageHeaders":[{"name":"X-Central-Operation-Id","value":"_draft.abc_example.com_"}]}]}"#
        let h = try await Harness.make([
            .init(page) { request in
                #expect(request.url?.path == "/v1.0/me/mailFolders/drafts/messages")
                #expect(query(request, "$select")?.contains("changeKey") == true)
            },
            .init(page),
            .init("", status: 204) { request in
                #expect(request.httpMethod == "DELETE")
                #expect(request.url?.path == "/v1.0/me/messages/d1")
            },
            .init(#"{"error":{"code":"ErrorItemNotFound"}}"#, status: 404),
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        #expect(try await provider.drafts().map(\.version) == ["k1", "k9"])
        #expect(try await provider.findDraft(messageIDHeader: "<draft.abc@example.com>")?.draftID == "d2")
        try await provider.deleteDraft("d1")
        await #expect(throws: MailProviderError.notFound) { try await provider.deleteDraft("d1") }
        await h.done()
    }
}
