import Foundation
import Testing
@testable import CentralOutlook

struct TransportTests {
    @Test func throttlingHonorsRetryAfterAndBackoff() async throws {
        let delays = Recorder<TimeInterval>()
        let h = try await Harness.make([
            .init(##"{"error":{"code":"TooManyRequests"}}"##, status: 429, headers: ["Retry-After": "9"]),
            .init(##"{"error":{"code":"ServiceUnavailable"}}"##, status: 503),
            .init(##"{"id":"user"}"##)
        ], retry: .init(maximumRetries: 2, baseDelay: 2, jitter: { 1 }, sleep: { await delays.add($0) }))
        #expect(try await h.provider.profile().id == "user")
        #expect(await delays.values == [9, 4])
        await h.done()
    }
    @Test func retryAfterHTTPDateAndRetryLimit() async throws {
        let date = Date(timeIntervalSince1970: 0)
        #expect(RetryPolicy.retryAfter("Thu, 01 Jan 1970 00:00:12 GMT", now: date) == 12)
        #expect(RetryPolicy.retryAfter("invalid", now: date) == nil)
        let h = try await Harness.make([.init("{}", status: 429), .init("{}", status: 429)],
                                      retry: .init(maximumRetries: 1, sleep: { _ in }))
        await #expect(throws: GraphHTTPError.self) { try await h.provider.profile() }
        await h.done()
    }
    @Test func cancellationStopsBackoff() async throws {
        let h = try await Harness.make([.init("{}", status: 429)], retry: .init(sleep: { _ in throw CancellationError() }))
        await #expect(throws: CancellationError.self) { try await h.provider.profile() }
        #expect(await h.scenario.requests.count == 1)
        await h.done()
    }
    @Test func refreshOnlyOnceOn401() async throws {
        let h = try await Harness.make([
            .init("{}", status: 401),
            .init(##"{"id":"user"}"##) { #expect($0.value(forHTTPHeaderField: "Authorization") == "Bearer refreshed-token") }
        ])
        _ = try await h.provider.profile()
        #expect(await h.tokens.refreshes == [false, true]); await h.done()
        let rejected = try await Harness.make([.init("{}", status: 401), .init("{}", status: 401)])
        await #expect(throws: ReauthenticationRequired.self) { try await rejected.provider.profile() }
        await rejected.done()
    }
    @Test func continuationCannotLeakBearerToken() async throws {
        let h = try await Harness.make([])
        for link in ["https://evil.test/v1.0/me/messages", "http://graph.microsoft.com/v1.0/me/messages", "https://graph.microsoft.com/beta/me/messages", "https://graph.microsoft.com:444/v1.0/me/messages"] {
            let url = try #require(URL(string: link))
            await #expect(throws: OutlookError.untrustedContinuation) { try await h.provider.messages(continuation: url) }
        }
        #expect(await h.scenario.requests.isEmpty)
        await h.done()
    }
    @Test func messageIDsAreEncodedAsOnePathSegment() async throws {
        let h = try await Harness.make([.init(##"{"id":"id"}"##) {
            #expect($0.url?.absoluteString.contains("a%2Fb%2B%3F%23") == true)
        }])
        _ = try await h.provider.message(id: "a/b+?#")
        await h.done()
    }
}
