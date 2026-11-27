import CentralCore
import Foundation
import Testing
@testable import CentralSync

private actor RecordingProvider: MailProvider {
    nonisolated let kind = ProviderKind.gmail
    nonisolated let accountID: AccountID
    var applied: [(MailboxAction, [ConversationID])] = []
    init(_ account: AccountID) { accountID = account }
    func accountProfile() -> ProviderAccountProfile { ProviderAccountProfile(emailAddress: "me@example.com") }
    func folders() -> [RemoteFolder] { [] }
    func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws {}
    func message(providerMessageID: String) throws -> RemoteMessage { throw MailProviderError.notFound }
    func apply(_ action: MailboxAction, to conversations: [ConversationID]) { applied.append((action, conversations)) }
    func send(_ request: SendRequest) -> SentMessageReceipt { SentMessageReceipt(remoteMessageID: request.messageIDHeader) }
    func findSentMessage(messageIDHeader: String) -> SentMessageReceipt? { nil }
    func attachment(providerMessageID: String, providerAttachmentID: String) -> Data { Data() }
}

@Suite("Provider router") struct RouterTests {
    @Test func routesByAccountAndSuspendsUnknownAccounts() async throws {
        let a = RecordingProvider("a"), b = RecordingProvider("b")
        let router = MailProviderRouter([a, b])
        try await router.perform(.archive, on: ["t1"], account: "b")
        #expect(await a.applied.isEmpty)
        #expect(await b.applied.map(\.1) == [["t1"]])
        let message = OutgoingMessage(accountID: "a", messageIDHeader: "<x@y>", from: EmailAddress("me@example.com"), createdAt: Date())
        #expect(try await router.send(message).remoteMessageID == "<x@y>")
        await #expect(throws: MailProviderError.authenticationRequired) { try await router.perform(.archive, on: ["t1"], account: "c") }
    }
}
