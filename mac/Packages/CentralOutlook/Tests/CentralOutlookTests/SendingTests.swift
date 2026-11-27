import Foundation
import Testing
@testable import CentralOutlook

private let readyDraft = ##"{"id":"draft","isDraft":true,"internetMessageHeaders":[{"name":"x-central-operation-id","value":"operation"}]}"##
struct SendingTests {
    @Test func acceptedSendIsNotResubmitted() async throws {
        let h = try await Harness.make([
            .init(readyDraft), .init("", status: 202) { #expect($0.url?.path == "/v1.0/me/messages/draft/send") },
            .init(##"{"id":"draft","isDraft":false}"##)
        ])
        let ledger = MemorySendLedger()
        try await ledger.insert(.init(operationID: "op", draftID: "draft", correlationID: "operation"))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .accepted)
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .confirmed(messageID: "draft"))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .confirmed(messageID: "draft"))
        #expect(await h.scenario.requests.filter { $0.httpMethod == "POST" }.count == 1)
        await h.done()
    }
    @Test func ambiguousNetworkFailureFindsHeaderInSentItems() async throws {
        let h = try await Harness.make([
            .init(readyDraft), .init(error: URLError(.networkConnectionLost)), .init("{}", status: 404),
            .init(##"{"value":[{"id":"sent-copy","isDraft":false,"internetMessageHeaders":[{"name":"X-Central-Operation-Id","value":"operation"}]}]}"##) {
                #expect($0.url?.path == "/v1.0/me/mailFolders/sentitems/messages")
                #expect(query($0, "$select")?.contains("internetMessageHeaders") == true)
                #expect(query($0, "$filter")?.contains("sentDateTime ge") == true)
            }
        ], retry: .init(maximumRetries: 4, sleep: { _ in }))
        let ledger = MemorySendLedger()
        try await ledger.insert(.init(operationID: "op", draftID: "draft", correlationID: "operation"))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .confirmed(messageID: "sent-copy"))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .confirmed(messageID: "sent-copy"))
        #expect(await h.scenario.requests.filter { $0.httpMethod == "POST" }.count == 1)
        await h.done()
    }
    @Test func noEvidenceOfSendRemainsUncertainAcrossRestart() async throws {
        let h = try await Harness.make([
            .init(readyDraft), .init("{}", status: 503), .init(readyDraft), .init(##"{"value":[]}"##),
            .init(readyDraft), .init(##"{"value":[]}"##)
        ], retry: .init(maximumRetries: 4, sleep: { _ in }))
        let ledger = MemorySendLedger()
        try await ledger.insert(.init(operationID: "op", draftID: "draft", correlationID: "operation"))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .uncertain)
        #expect(await ledger.record(operationID: "op")?.state == .uncertain)
        // A fresh provider models process restart; the durable ledger must still prevent another POST.
        let restarted = try GraphMailProvider(accountID: "outlook-test", tokens: h.tokens, session: h.session)
        #expect(try await restarted.send(operationID: "op", ledger: ledger) == .uncertain)
        #expect(await h.scenario.requests.filter { $0.httpMethod == "POST" }.count == 1)
        await h.done()
    }
    @Test func submittingStateAfterCrashOnlyReconciles() async throws {
        let h = try await Harness.make([.init(##"{"id":"draft","isDraft":false}"##)])
        let ledger = MemorySendLedger()
        try await ledger.insert(.init(operationID: "op", draftID: "draft", state: .submitting))
        #expect(try await h.provider.send(operationID: "op", ledger: ledger) == .confirmed(messageID: "draft"))
        #expect(await h.scenario.requests.allSatisfy { $0.httpMethod == "GET" })
        await h.done()
    }
    @Test func definitiveRejectionCanBeRetriedByQueue() async throws {
        let h = try await Harness.make([.init(readyDraft), .init(##"{"error":{"code":"TooManyRequests"}}"##, status: 429, headers: ["Retry-After": "30"])])
        let ledger = MemorySendLedger(); try await ledger.insert(.init(operationID: "op", draftID: "draft", correlationID: "operation"))
        await #expect(throws: GraphHTTPError.self) { try await h.provider.send(operationID: "op", ledger: ledger) }
        #expect(await ledger.record(operationID: "op")?.state == .ready)
        await h.done()
    }
    @Test func missingPersistentRecordAndWrongHeaderCannotSend() async throws {
        let h = try await Harness.make([.init(readyDraft)])
        let ledger = MemorySendLedger()
        await #expect(throws: OutlookError.missingSendRecord) { try await h.provider.send(operationID: "missing", ledger: ledger) }
        try await ledger.insert(.init(operationID: "op", draftID: "draft", correlationID: "wrong"))
        await #expect(throws: OutlookError.draftCorrelationMismatch) { try await h.provider.send(operationID: "op", ledger: ledger) }
        await h.done()
    }
    @Test func sendMailAmbiguousFailureIsTypedAndNeverRetried() async throws {
        let h = try await Harness.make([.init("{}", status: 503)], retry: .init(maximumRetries: 4, sleep: { _ in }))
        await #expect(throws: OutlookError.sendOutcomeUnknown) { try await h.provider.sendMail(.init(subject: "One shot"), correlationID: "op") }
        #expect(await h.scenario.requests.count == 1); await h.done()
    }
    @Test func transactionalClaimPreventsTwoProviderInstancesSending() async throws {
        // This test exercises the ledger's cross-instance compare-and-set boundary directly.
        let ledger = MemorySendLedger(); try await ledger.insert(.init(operationID: "op", draftID: "draft"))
        async let a = ledger.transition(operationID: "op", from: .ready, to: .submitting)
        async let b = ledger.transition(operationID: "op", from: .ready, to: .submitting)
        let claimed = try await [a, b]
        #expect(claimed.filter { $0 }.count == 1)
    }
}
