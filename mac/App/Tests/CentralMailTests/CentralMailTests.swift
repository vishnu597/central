import Foundation
import Testing
@testable import CentralMail

@Suite struct SearchQueryTests {
    @Test func parsesTokensAndFreeText() {
        let q = SearchQuery.parse("from:alex has:attachment budget")
        #expect(q.tokens == [SearchToken(key: .from, value: "alex"), SearchToken(key: .has, value: "attachment")])
        #expect(q.text == "budget")
    }

    @Test func keepsIncompleteTokenEditable() {
        let (tokens, rest) = SearchQuery.extractTokens(from: "from:al")
        #expect(tokens.isEmpty)
        #expect(rest == "from:al")
        let (tokens2, rest2) = SearchQuery.extractTokens(from: "from:alex ")
        #expect(tokens2.count == 1)
        #expect(rest2.isEmpty)
    }

    @Test func quotedValuesAndUnknownKeys() {
        let q = SearchQuery.parse("subject:\"site visit\" nope:thing")
        #expect(q.tokens == [SearchToken(key: .subject, value: "site visit")])
        #expect(q.text == "nope:thing")
    }

    @Test func relativeDates() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let d = try #require(SearchQuery.date(from: "7d", now: now))
        #expect(abs(now.timeIntervalSince(d) - 7 * 86_400) < 3_700)
        #expect(SearchQuery.date(from: "2025-03-01") != nil)
    }
}

@Suite struct MockDataSourceTests {
    @Test func largeMailboxAndUnifiedInbox() async {
        let ds = MockMailboxDataSource(conversationCount: 6_000, startsBackgroundActivity: false)
        let all = await ds.search(SearchQuery(), in: nil)
        #expect(all.count > 5_000)
        let inbox = await ds.conversations(in: .unified(.inbox))
        #expect(!inbox.isEmpty)
        #expect(inbox == inbox.sorted { $0.date > $1.date })
    }

    @Test func searchCombinesFilters() async {
        let ds = MockMailboxDataSource(conversationCount: 2_000, startsBackgroundActivity: false)
        let results = await ds.search(SearchQuery.parse("from:alex has:attachment budget"), in: nil)
        #expect(results.contains { $0.subject.hasPrefix("Q3 budget") })
        #expect(results.allSatisfy { $0.hasAttachments })
    }

    @Test func optimisticArchiveRollsBackOnFailure() async throws {
        let ds = MockMailboxDataSource(conversationCount: 200, latency: 0.01...0.02, startsBackgroundActivity: false)
        let first = try #require(await ds.conversations(in: .mailbox(AccountID("work"), "INBOX")).first)
        await ds.failNextOperation()
        let op = MailOperation(action: .archive, conversationIDs: [first.id])
        await ds.enqueue(op)
        // Committed locally right away.
        #expect(await !ds.conversations(in: .mailbox(AccountID("work"), "INBOX")).contains { $0.id == first.id })
        try await Task.sleep(for: .milliseconds(150))
        // Rolled back after the provider rejected it.
        #expect(await ds.conversations(in: .mailbox(AccountID("work"), "INBOX")).contains { $0.id == first.id })
    }

    @Test func offlineQueuesAndFlushes() async throws {
        let ds = MockMailboxDataSource(conversationCount: 100, latency: 0.01...0.02, startsBackgroundActivity: false)
        let events = ds.events()
        await ds.setOnline(false)
        let first = try #require(await ds.conversations(in: .unified(.inbox)).first)
        let op = MailOperation(action: .setStarred(true), conversationIDs: [first.id])
        await ds.enqueue(op)
        await ds.setOnline(true)
        var states: [OperationState] = []
        for await event in events {
            if case .operation(let id, let state) = event, id == op.id {
                states.append(state)
                if state == .completed { break }
            }
        }
        #expect(states == [.queued, .pending, .completed])
    }
}
