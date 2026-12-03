import CentralCore
import Foundation
import Testing
@testable import CentralGmail

@Test func sendAsListsVerifiedAliasesWithPlainTextSignatures() async throws {
    let server = MockServer { request in
        #expect(request.url!.path.hasSuffix("/users/me/settings/sendAs"))
        return .json("""
        {"sendAs":[
          {"sendAsEmail":"me@example.com","displayName":"Me","isPrimary":true,"isDefault":false,
           "signature":"<div>Best,<br>Me &amp; Co<br/><b>Example</b>&nbsp;Inc</div>"},
          {"sendAsEmail":"team@example.com","displayName":"Team","isDefault":true,"verificationStatus":"accepted",
           "replyToAddress":"replies@example.com","signature":""},
          {"sendAsEmail":"pending@example.com","verificationStatus":"pending"}
        ]}
        """)
    }
    let provider = GmailMailProvider(client: server.client())
    let identities = try await provider.sendAsIdentities()
    #expect(identities.map(\.address) == ["me@example.com", "team@example.com"])
    #expect(identities[0].isPrimary && !identities[0].isDefault)
    #expect(identities[0].providerSignature == "Best,\nMe & Co\nExample Inc")
    #expect(identities[1].isDefault && identities[1].providerSignature == nil)
    #expect(identities[1].replyTo == "replies@example.com")
    #expect(identities.allSatisfy { $0.accountID == "account-a" })
}

@Test func sendAsFailureMapsToProviderError() async throws {
    let server = MockServer { _ in .json(#"{"error":{"message":"denied"}}"#, status: 403) }
    let provider = GmailMailProvider(client: server.client())
    await #expect(throws: MailProviderError.permanent("denied")) { try await provider.sendAsIdentities() }
}

@Test func signatureHTMLBecomesReadableText() {
    let html = "<p>Jane&nbsp;Doe</p><p></p><p>Director &#8212; R&amp;D</p><style>p{}</style><a href=\"x\">site</a>"
    #expect(GmailSignature.plainText(fromHTML: html) == "Jane Doe\n\nDirector — R&D\nsite")
}
