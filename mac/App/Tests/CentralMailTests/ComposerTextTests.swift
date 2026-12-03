import Foundation
import Testing
@testable import CentralMail

@Suite struct ComposeSignatureTests {
    @Test func newMessageLeavesRoomAboveTheSignature() {
        #expect(ComposeSignature.insert("Maya\nFieldnote", into: "") == "\n\n-- \nMaya\nFieldnote")
        #expect(ComposeSignature.insert("  ", into: "") == "")
        // Forwarded content stays below the signature.
        let forward = "\n\n—— Forwarded message ——\nFrom: A"
        #expect(ComposeSignature.insert("Maya", into: forward) == "\n\n-- \nMaya\n" + forward)
    }

    @Test func changingFromSwapsTheSignature() {
        let body = "Hi Sam,\n\nSee you there." + "\n\n-- \nMaya"
        #expect(ComposeSignature.swap(in: body, from: "Maya", to: "The Fieldnote team") == "Hi Sam,\n\nSee you there.\n\n-- \nThe Fieldnote team")
        // To an address without a signature: the block goes, the text stays.
        #expect(ComposeSignature.swap(in: body, from: "Maya", to: "") == "Hi Sam,\n\nSee you there.\n")
        // From no signature to one.
        #expect(ComposeSignature.swap(in: "Hi", from: "", to: "Maya") == "Hi\n\n-- \nMaya")
        #expect(ComposeSignature.swap(in: "", from: "", to: "Maya") == "\n-- \nMaya")
    }

    @Test func anEditedSignatureIsNeverOverwritten() {
        let body = "Hi\n\n-- \nMaya (typed by hand)"
        #expect(ComposeSignature.swap(in: body, from: "Maya", to: "Team") == body)
    }

    @Test func swapRoundTrips() {
        let start = ComposeSignature.insert("A", into: "")
        let there = ComposeSignature.swap(in: start, from: "A", to: "B")
        #expect(ComposeSignature.swap(in: there, from: "B", to: "A") == start)
    }
}

@Suite struct RecipientTextTests {
    @Test func partialIsTheLastEntry() {
        #expect(RecipientText.partial("ann@x.com, Jo") == "Jo")
        #expect(RecipientText.partial("jo") == "jo")
        #expect(RecipientText.partial("ann@x.com, ") == "")
        #expect(RecipientText.partial("a@x.com; b") == "b")
    }

    @Test func completingReplacesOnlyThePartial() {
        let jo = Person(name: "Jo Park", email: "jo@acme.com")
        #expect(RecipientText.completing("ann@x.com, jo", with: jo) == "ann@x.com, Jo Park <jo@acme.com>, ")
        #expect(RecipientText.completing("jo", with: jo) == "Jo Park <jo@acme.com>, ")
        #expect(RecipientText.completing("doe", with: Person(name: "Doe, Jane", email: "jane@x.com")) == "jane@x.com, ")
        #expect(EmailAddress.parse("Jo Park <jo@acme.com>")?.address == "jo@acme.com")
    }
}
