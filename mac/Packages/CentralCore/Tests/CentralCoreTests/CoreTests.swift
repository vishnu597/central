import CentralCore
import Foundation
import Testing

@Test func identifiersEncodeAsBareStrings() throws {
    let key = ConversationKey(account: "acc", conversation: "t1")
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(key)
    #expect(String(decoding: data, as: UTF8.self) == #"{"account":"acc","conversation":"t1"}"#)
    #expect(try JSONDecoder().decode(ConversationKey.self, from: data) == key)
}

@Test func emailAddressMatchesGraphShape() throws {
    let json = Data(#"{"name":"Sam","address":"sam@example.com"}"#.utf8)
    let address = try JSONDecoder().decode(EmailAddress.self, from: json)
    #expect(address == EmailAddress("sam@example.com", name: "Sam"))
    #expect(address.domain == "example.com")
    #expect(address.description == "Sam <sam@example.com>")
}

@Test func mailboxActionsInvertAgainstPriorState() {
    let prior = ConversationState(isRead: false, isStarred: true, location: .inbox, labels: ["L1"])
    #expect(MailboxAction.archive.inverse(restoring: prior) == .moveToInbox)
    #expect(MailboxAction.markRead.inverse(restoring: prior) == .markUnread)
    #expect(MailboxAction.addLabel("L1").inverse(restoring: prior) == nil)
    #expect(MailboxAction.removeLabel("L1").inverse(restoring: prior) == .addLabel("L1"))
    #expect(MailboxAction.archive.applied(to: prior)?.location == .archive)
    #expect(MailboxAction.deletePermanently.applied(to: prior) == nil)
}

@Test func errorClassification() {
    #expect(MailProviderError.classify(URLError(.notConnectedToInternet)) == .offline)
    #expect(MailProviderError.classify(URLError(.timedOut)) == .timedOut)
    #expect(MailProviderError.classify(MailProviderError.notFound) == .notFound)
}

@Test func addressListParsing() {
    let parsed = EmailAddress.parseList(#""Doe, Jane" <jane@example.com>, bob@example.com, Team: a@x.com, Sam <b@x.com>; nope"#)
    #expect(parsed == [
        EmailAddress("jane@example.com", name: "Doe, Jane"), EmailAddress("bob@example.com"),
        EmailAddress("a@x.com"), EmailAddress("b@x.com", name: "Sam"),
    ])
    #expect(EmailAddress.parse("carol@example.com (Carol)") == EmailAddress("carol@example.com", name: "Carol"))
}

private struct DraftlessProvider: MailProvider {
    let kind = ProviderKind.gmail
    let accountID: AccountID = "acc"
    func accountProfile() -> ProviderAccountProfile { ProviderAccountProfile(emailAddress: "me@example.com") }
    func folders() -> [RemoteFolder] { [] }
    func sync(from cursors: [SyncCursor], receive: @Sendable (ProviderSyncEvent) async throws -> Void) async throws {}
    func message(providerMessageID: String) throws -> RemoteMessage { throw MailProviderError.notFound }
    func apply(_ action: MailboxAction, to conversations: [ConversationID]) {}
    func send(_ request: SendRequest) -> SentMessageReceipt { SentMessageReceipt(remoteMessageID: "x") }
    func findSentMessage(messageIDHeader: String) -> SentMessageReceipt? { nil }
    func attachment(providerMessageID: String, providerAttachmentID: String) -> Data { Data() }
}

@Test func providersWithoutServerDraftsReportThemUnsupported() async throws {
    let provider: any MailProvider = DraftlessProvider()
    let request = SendRequest(accountID: "acc", messageIDHeader: "<d@x>", from: EmailAddress("me@example.com"))
    await #expect(throws: MailProviderError.permanent("Server drafts aren't supported for this account")) {
        try await provider.saveDraft(request, replacing: nil)
    }
    #expect(try await provider.drafts().isEmpty)
    #expect(try await provider.findDraft(messageIDHeader: "<d@x>") == nil)
}

@Test func remoteDraftRefRoundTrips() throws {
    let ref = RemoteDraftRef(draftID: "r-1", messageID: "m-1", conversationID: "t-1", version: "m-1", messageIDHeader: "<d@x>")
    let data = try JSONEncoder().encode(ref)
    #expect(try JSONDecoder().decode(RemoteDraftRef.self, from: data) == ref)
}

@Test func sendIdentityPrefersCustomSignature() {
    var identity = SendIdentity(accountID: "acc", address: "Me@Example.com", providerSignature: "From Gmail")
    #expect(identity.signature == "From Gmail")
    #expect(identity.matches("me@example.com"))
    identity.customSignature = "Edited"
    #expect(identity.signature == "Edited")
    identity.customSignature = ""
    #expect(identity.signature.isEmpty)  // explicitly no signature
    #expect(identity.id == "acc|me@example.com")
}
