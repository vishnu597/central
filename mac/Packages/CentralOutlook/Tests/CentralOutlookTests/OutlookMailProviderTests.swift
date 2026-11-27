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
