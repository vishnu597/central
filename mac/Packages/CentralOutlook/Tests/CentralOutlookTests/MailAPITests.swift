import Foundation
import Testing
@testable import CentralOutlook

struct MailAPITests {
    @Test func pagingAndConversationGrouping() async throws {
        let h = try await Harness.make([
            .fixture("messages-page1") { request in
                #expect(query(request, "$top") == "2")
                #expect(query(request, "$orderby") == "receivedDateTime desc")
                #expect(query(request, "$select")?.contains("bodyPreview") == true)
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-token")
                #expect(request.value(forHTTPHeaderField: "Prefer")?.contains("ImmutableId") == true)
            },
            .fixture("messages-page2") { request in
                #expect(query(request, "$skiptoken") == "opaque+token")
                #expect(query(request, "$orderby") == nil)
            }
        ])
        let first = try await h.provider.messages(pageSize: 2)
        let link = try #require(first.nextLink)
        let second = try await h.provider.messages(continuation: link)
        let groups = GraphConversation.group(first.value + second.value)
        #expect(groups.map(\.id) == ["thread", "other-thread"])
        #expect(groups.first?.messages.map(\.id) == ["old", "new"])
        await h.done()
    }
    @Test func hierarchyWellKnownFoldersAndCategories() async throws {
        let h = try await Harness.make([
            .init(##"{"id":"user","displayName":"Central","mail":"mail@example.test"}"##) { #expect($0.url?.path == "/v1.0/me") },
            .init(##"{"value":[{"id":"parent","displayName":"Projects","childFolderCount":1}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/mailFolders?$skiptoken=more"}"##),
            .init(##"{"value":[{"id":"inbox-id","displayName":"Inbox"}]}"##),
            .init(##"{"value":[{"id":"child","parentFolderId":"parent","displayName":"Central"}]}"##) {
                #expect($0.url?.path == "/v1.0/me/mailFolders/parent/childFolders")
            },
            .init(##"{"id":"trash-id","displayName":"Localized Trash"}"##) { #expect($0.url?.path == "/v1.0/me/mailFolders/deleteditems") },
            .init(##"{"value":[{"id":"category","displayName":"Work","color":"preset0"}]}"##)
        ])
        #expect(try await h.provider.profile().id == "user")
        #expect(try await h.provider.folders().map(\.id) == ["parent", "inbox-id", "child"])
        #expect(try await h.provider.folder(.deleteditems).id == "trash-id")
        #expect(try await h.provider.categories().first?.displayName == "Work")
        await h.done()
    }
    @Test func bodyAndInlineAttachmentsAreLazy() async throws {
        let h = try await Harness.make([
            .init(##"{"id":"m","hasAttachments":false,"body":{"contentType":"HTML","content":"<img src='cid:image@central'>"},"uniqueBody":{"contentType":"text","content":"New reply"}}"##) {
                #expect(query($0, "$select")?.contains("uniqueBody") == true)
                #expect($0.value(forHTTPHeaderField: "Prefer")?.contains("body-content-type=\"text\"") == true)
            },
            .fixture("attachments") { #expect(query($0, "$select")?.contains("contentBytes") == false) },
            .init(##"{"@odata.type":"#microsoft.graph.fileAttachment","id":"image","contentBytes":"aGVsbG8="}"##),
            .init(##"{"@odata.type":"#microsoft.graph.itemAttachment","id":"attached-mail","item":{"@odata.type":"#microsoft.graph.message","subject":"Nested"}}"##) {
                #expect(query($0, "$expand") == "microsoft.graph.itemAttachment/item")
            }
        ])
        let message = try await h.provider.message(id: "m", format: .text)
        #expect(message.body?.contentType == .html)
        #expect(message.uniqueBody?.content == "New reply")
        let attachments = try await h.provider.attachments(messageID: "m")
        #expect(attachments.first?.contentBytes == nil)
        #expect(GraphAttachment.inlineAttachment(forCID: "cid:image%40central", in: attachments)?.id == "image")
        #expect(try await h.provider.attachment(messageID: "m", attachmentID: "image").contentBytes == Data("hello".utf8))
        #expect(try await h.provider.attachment(messageID: "m", attachmentID: "attached-mail", expandItem: true).item?["subject"] == .string("Nested"))
        await h.done()
    }
    @Test func attachmentListSelectsContentIdByTypeCastAndFallsBackWhenRejected() async throws {
        let h = try await Harness.make([
            .init(##"{"error":{"code":"BadRequest","message":"Parsing OData Select and Expand failed"}}"##, status: 400) {
                #expect(query($0, "$select") == "id,name,contentType,size,isInline,microsoft.graph.fileAttachment/contentId")
            },
            .init(##"{"value":[{"@odata.type":"#microsoft.graph.fileAttachment","id":"a","isInline":true,"contentId":"img@x"}]}"##) {
                #expect(query($0, "$select") == nil)
            },
        ])
        let attachments = try await h.provider.attachments(messageID: "m")
        #expect(attachments.first?.contentId == "img@x")
        await h.done()
    }
    @Test func mutationsAndRestore() async throws {
        let h = try await Harness.make([
            .init(##"{"id":"m","isRead":true}"##) { #expect(jsonBody($0)["isRead"] == .bool(true)); #expect($0.httpMethod == "PATCH") },
            .init(##"{"id":"m"}"##) { #expect(jsonBody($0)["flag"]?["flagStatus"] == .string("flagged")) },
            .init(##"{"id":"m"}"##) { #expect(jsonBody($0)["categories"] == .array([.string("Work")])) },
            .init(##"{"id":"copy"}"##) { #expect($0.url?.path.hasSuffix("/copy") == true) },
            .init(##"{"id":"m","parentFolderId":"trash"}"##) { #expect(jsonBody($0)["destinationId"] == .string("deleteditems")) },
            .init(##"{"id":"trash"}"##),
            .init(##"{"id":"m","parentFolderId":"trash"}"##),
            .init(##"{"id":"m","parentFolderId":"original"}"##) { #expect(jsonBody($0)["destinationId"] == .string("original")) },
            .init("", status: 204) { #expect($0.url?.path.hasSuffix("/permanentDelete") == true); #expect($0.httpMethod == "POST") }
        ])
        _ = try await h.provider.mutate(messageID: "m", mutation: .read(true))
        _ = try await h.provider.mutate(messageID: "m", mutation: .flag(.flagged))
        _ = try await h.provider.mutate(messageID: "m", mutation: .categories(["Work"]))
        #expect(try await h.provider.mutate(messageID: "m", mutation: .copy(to: "archive"))?.id == "copy")
        _ = try await h.provider.mutate(messageID: "m", mutation: .softDelete)
        #expect(try await h.provider.restoreFromDeletedItems(messageID: "m", destinationID: "original")?.parentFolderId == "original")
        #expect(try await h.provider.mutate(messageID: "m", mutation: .permanentDelete) == nil)
        await h.done()
    }
    @Test func batchReportsPartialFailuresWithoutReplay() async throws {
        let h = try await Harness.make([.fixture("batch-partial") { request in
            #expect(request.url?.path == "/v1.0/$batch")
            guard case .array(let requests) = jsonBody(request)["requests"] else { Issue.record("Missing batch requests"); return }
            #expect(requests.count == 3)
            #expect(requests[0]["headers"]?["Prefer"] == .string("IdType=\"ImmutableId\""))
        }])
        let results = try await h.provider.batch([
            .init(id: "1", messageID: "new", mutation: .read(true)),
            .init(id: "2", messageID: "old", mutation: .move(to: "archive")),
            .init(id: "3", messageID: "denied", mutation: .permanentDelete)
        ])
        #expect(results.map(\.id) == ["1", "2", "3"])
        #expect(results[0].succeeded)
        #expect(results[1].error?.retryAfter == 7)
        #expect(results[2].error?.status == 403)
        #expect(await h.scenario.requests.count == 1)
        await h.done()
    }
    @Test func batchChunksAtTwentyAndRejectsMissingResults() async throws {
        let response = JSONValue.object(["responses": .array((0..<20).map { .object(["id": .string(String($0)), "status": .number(204)]) })])
        let h = try await Harness.make([
            .init(String(decoding: try Wire.encoder().encode(response), as: UTF8.self)),
            .init(##"{"responses":[{"id":"20","status":204}]}"##)
        ])
        #expect(try await h.provider.batch((0..<21).map { .init(id: String($0), messageID: String($0), mutation: .read(true)) }).count == 21)
        await h.done()
        let bad = try await Harness.make([.init(##"{"responses":[]}"##)])
        await #expect(throws: BulkExecutionError.self) {
            try await bad.provider.batch([.init(id: "a", messageID: "a", mutation: .read(true))])
        }
        await bad.done()
    }
    @Test func batchPreservesEarlierChunkResultsWhenLaterChunkFails() async throws {
        let first = JSONValue.object(["responses": .array((0..<20).map { .object(["id": .string(String($0)), "status": .number(204)]) })])
        let h = try await Harness.make([
            .init(String(decoding: try Wire.encoder().encode(first), as: UTF8.self)),
            .init("{}", status: 503)
        ])
        do {
            _ = try await h.provider.batch((0..<45).map { .init(id: String($0), messageID: String($0), mutation: .move(to: "archive")) })
            Issue.record("Expected partial execution error")
        } catch let error as BulkExecutionError {
            #expect(error.completedResults.map(\.id) == (0..<20).map(String.init))
            #expect(error.indeterminateIDs == (20..<40).map(String.init))
            #expect(error.unattemptedIDs == (40..<45).map(String.init))
            #expect((error.underlyingError as? GraphHTTPError)?.status == 503)
        }
        #expect(await h.scenario.requests.count == 2)
        await h.done()
    }
    @Test func batchPreflightFailureRetainsCompletedResults() async throws {
        let first = JSONValue.object(["responses": .array((0..<20).map { .object(["id": .string(String($0)), "status": .number(204)]) })])
        let h = try await Harness.make([.init(String(decoding: try Wire.encoder().encode(first), as: UTF8.self))])
        var actions = (0..<20).map { BulkAction(id: String($0), messageID: String($0), mutation: .read(true)) }
        actions.append(.init(id: "20", messageID: "20", mutation: .move(to: "")))
        do {
            _ = try await h.provider.batch(actions)
            Issue.record("Expected failed preflight")
        } catch let error as BulkExecutionError {
            #expect(error.completedResults.count == 20)
            #expect(error.indeterminateIDs.isEmpty)
            #expect(error.unattemptedIDs == ["20"])
        }
        await h.done()
    }
    @Test func draftAndResponseDraftLifecycle() async throws {
        let h = try await Harness.make([
            .init(##"{"id":"draft","isDraft":true}"##, status: 201) {
                #expect(jsonBody($0)["internetMessageHeaders"] == .array([.object(["name": .string("x-central-operation-id"), "value": .string("op-1")])]))
            },
            .init(##"{"id":"draft","subject":"Updated","isDraft":true}"##) { #expect($0.httpMethod == "PATCH"); #expect(jsonBody($0)["subject"] == .string("Updated")) },
            .init(##"{"id":"reply","isDraft":true}"##, status: 201) { #expect($0.url?.path.hasSuffix("/createReply") == true) },
            .init(##"{"id":"all","isDraft":true}"##, status: 201) { #expect($0.url?.path.hasSuffix("/createReplyAll") == true) },
            .init(##"{"id":"forward","isDraft":true}"##, status: 201) { #expect($0.url?.path.hasSuffix("/createForward") == true) },
            .init("", status: 202) { #expect($0.url?.path == "/v1.0/me/sendMail"); #expect(jsonBody($0)["saveToSentItems"] == .bool(true)) }
        ])
        #expect(try await h.provider.createDraft(.init(subject: "New", to: [.init("to@example.test")]), correlationID: "op-1").id == "draft")
        #expect(try await h.provider.updateDraft(id: "draft", content: .init(subject: "Updated")).subject == "Updated")
        for kind in [GraphMailProvider.ResponseKind.reply, .replyAll, .forward] {
            _ = try await h.provider.createResponseDraft(messageID: "m", kind: kind, comment: "Hello")
        }
        try await h.provider.sendMail(.init(subject: "One-shot"), correlationID: "op-2")
        await h.done()
    }
}
