import CentralMail
import Testing
@testable import CentralMailLive

@Suite struct AsYouTypeSearchTests {
    private func query(_ text: String, tokens: [SearchToken] = []) -> String {
        MailboxMapping.queryString(SearchQuery(tokens: tokens, text: text))
    }

    @Test func dropsTrailingSingleLetterWhenOtherTermsConstrain() {
        #expect(query("contract r") == "contract")
        #expect(query("invoice OR r") == "invoice")
        #expect(query("r", tokens: [SearchToken(key: .from, value: "alex")]) == "from:alex")
    }

    @Test func keepsQueriesThatNeedTheLetter() {
        #expect(query("r") == "r")
        #expect(query("contract re") == "contract re")
        #expect(query("\"plan b\" x") == "\"plan b\" x")
        #expect(query("contract -") == "contract -")
        #expect(query("") == "")
    }
}
