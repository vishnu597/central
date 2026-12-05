import CentralCore
import Foundation
import Testing
@testable import CentralOutlook

@Suite struct OutlookMailProviderTests {
    static func roleSteps() -> [MockStep] {
        [("inbox", "INBOX-ID"), ("sentitems", "SENT-ID"), ("drafts", "DRAFTS-ID"), ("deleteditems", "TRASH-ID"),
         ("junkemail", "JUNK-ID")].map { name, id in
            MockStep(#"{"id":"\#(id)","displayName":"\#(name)"}"#) { #expect($0.url?.path.hasSuffix("/mailFolders/\(name)") == true) }
        } + [MockStep(#"{"error":{"code":"ErrorItemNotFound"}}"#, status: 404)]
    }

    @Test func archiveMovesConversationMessagesExceptSentItems() async throws {
        let h = try await Harness.make(Self.roleSteps() + [
            MockStep(#"{"value":[{"id":"m1","conversationId":"c1","parentFolderId":"INBOX-ID","isRead":false},{"id":"m2","conversationId":"c1","parentFolderId":"SENT-ID"}]}"#) {
                #expect(query($0, "$filter") == "conversationId eq 'c1'")
            },
            MockStep(#"{"responses":[{"id":"m1","status":201,"body":{"id":"m1"}}]}"#) { request in
                let requests = jsonBody(request)["requests"]
                guard case .array(let items) = requests else { Issue.record("missing requests"); return }
                #expect(items.count == 1)
                #expect(items.first?["url"]?.string == "/me/messages/m1/move")
                #expect(items.first?["body"]?["destinationId"]?.string == "archive")
            },
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        try await provider.apply(.archive, to: ["c1"])
        await h.done()
    }

    /// Items without a conversationId are stored under their message ID; Graph rejects that as a
    /// conversationId filter value (seen live on an Outlook.com mailbox), so the action falls back
    /// to the lone message.
    @Test func trashFallsBackToMessageWhenConversationFilterIsRejected() async throws {
        let h = try await Harness.make(Self.roleSteps() + [
            MockStep(#"{"error":{"code":"ErrorInvalidValueForFilter","message":"The value in the filter is invalid."}}"#, status: 400) {
                #expect(query($0, "$filter") == "conversationId eq 'm9'")
            },
            MockStep(#"{"id":"m9","parentFolderId":"INBOX-ID"}"#) { #expect($0.url?.path == "/v1.0/me/messages/m9") },
            MockStep(#"{"responses":[{"id":"m9","status":201,"body":{"id":"m9"}}]}"#) { request in
                guard case .array(let items) = jsonBody(request)["requests"] else { Issue.record("missing requests"); return }
                #expect(items.first?["url"]?.string == "/me/messages/m9/move")
                #expect(items.first?["body"]?["destinationId"]?.string == "deleteditems")
            },
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        try await provider.apply(.trash, to: ["m9"])
        await h.done()
    }

    /// Outlook.com delta reported a read message as `{"id":…,"isRead":true}`; storing that blanked the
    /// message to "(no subject)". Partial changes are refetched, and ones already gone become removals.
    @Test func partialDeltaChangesAreRefetchedBeforeUpsert() async throws {
        let h = try await Harness.make([
            MockStep(#"{"id":"p1","conversationId":"c1","subject":"Lunch","receivedDateTime":"2026-12-05T14:40:57Z","isRead":true,"from":{"emailAddress":{"address":"sam@example.com"}}}"#) {
                #expect($0.url?.path == "/v1.0/me/messages/p1")
            },
            MockStep(#"{"error":{"code":"ErrorItemNotFound"}}"#, status: 404) { #expect($0.url?.path == "/v1.0/me/messages/p2") },
        ])
        var full = GraphMessage(id: "f1", conversationId: "c2", subject: "Full")
        full.receivedDateTime = Date(timeIntervalSince1970: 1_800_000_000)
        var partial = GraphMessage(id: "p1"); partial.isRead = true
        let (complete, gone) = try await OutlookMailProvider.completingPartialChanges([full, partial, GraphMessage(id: "p2")], graph: h.provider)
        #expect(complete.map(\.id) == ["f1", "p1"])
        #expect(complete.last?.subject == "Lunch")
        #expect(OutlookMailProvider.remoteMessage(complete[1], folderID: nil).providerThreadId == "c1")
        #expect(gone == ["p2"])
        await h.done()
    }

    @Test func recipientWithoutAddressDecodesAndIsDropped() throws {
        let json = #"{"id":"j1","conversationId":"c","toRecipients":[{"emailAddress":{"name":"Undisclosed"}},{"emailAddress":{"address":"me@example.com"}}],"from":{"emailAddress":{"name":"Spammer"}}}"#
        let message = try Wire.decoder().decode(GraphMessage.self, from: Data(json.utf8))
        let remote = OutlookMailProvider.remoteMessage(message, folderID: nil)
        #expect(remote.to.map(\.address) == ["me@example.com"])
        #expect(remote.from?.name == "Spammer")
    }

    @Test func sendUsesCorrelationHeaderAndMapsAmbiguousFailures() async throws {
        let h = try await Harness.make([
            MockStep("", status: 202) { request in
                let headers = jsonBody(request)["message"]?["internetMessageHeaders"]
                guard case .array(let values) = headers else { Issue.record("missing headers"); return }
                #expect(values.first?["value"]?.string == "_abc_example.com_")
            },
            MockStep("{}", status: 502),
        ])
        let provider = OutlookMailProvider(graph: h.provider, accountID: "outlook-test")
        let request = SendRequest(accountID: "outlook-test", messageIDHeader: "<abc@example.com>",
                                  from: EmailAddress("me@example.com"), to: [EmailAddress("you@example.com")],
                                  subject: "Hi", body: MessageBody(plainText: "Hello"))
        _ = try await provider.send(request)
        await #expect(throws: MailProviderError.timedOut) { try await provider.send(request) }
        await h.done()
    }

    @Test func mapsGraphMessagesToRemoteMessages() {
        var message = GraphMessage(id: "m1", conversationId: "c1", subject: "Plan")
        message.parentFolderId = "INBOX-ID"
        message.isRead = true
        message.flag = GraphFlag(.flagged)
        message.from = GraphRecipient("sam@example.com", name: "Sam")
        message.body = GraphBody("<p>Hello&nbsp;<b>there</b></p>", format: .html)
        let remote = OutlookMailProvider.remoteMessage(message, folderID: nil)
        #expect(remote.providerThreadId == "c1")
        #expect(remote.folderProviderIds == ["INBOX-ID"])
        #expect(remote.isRead && remote.isStarred)
        #expect(remote.from == EmailAddress("sam@example.com", name: "Sam"))
        #expect(remote.bodyText == "Hello there")
        #expect(OutlookMailProvider.providerError(GraphHTTPError(status: 429, retryAfter: 3)) == .transient("Microsoft Graph returned HTTP 429", retryAfter: 3))
    }
}
