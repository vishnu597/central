import Foundation
import Testing
@testable import CentralMail

private func summary(_ n: Int) -> ConversationSummary {
    ConversationSummary(id: ConversationKey(account: AccountID("a"), conversation: ConversationID("t\(n)")), accountID: AccountID("a"),
                        subject: "S\(n)", snippet: "", participants: [], date: Date(timeIntervalSince1970: Double(10_000 - n)),
                        messageCount: 1, isUnread: false, isStarred: false, hasAttachments: false, mailboxIDs: [], labelIDs: [],
                        userReplied: false)
}

private func page(_ range: Range<Int>, more: Bool) -> ConversationPage {
    ConversationPage(items: range.map(summary), next: more ? ListCursor(date: Date(timeIntervalSince1970: Double(10_000 - range.upperBound + 1)),
                                                                       token: Int64(range.upperBound - 1)) : nil)
}

@Suite struct ConversationWindowTests {
    @Test func startsWithOnePageAndIndexesRows() {
        var w = ConversationWindow(pageSize: 10, prefetchDistance: 3)
        w.reset(with: page(0 ..< 10, more: true))
        #expect(w.count == 10 && w.hasMore)
        #expect(w.position(of: summary(7).id) == 7)
        #expect(w.position(of: summary(42).id) == nil)
    }

    @Test func prefetchesOnlyNearTheEnd() {
        var w = ConversationWindow(pageSize: 10, prefetchDistance: 3)
        w.reset(with: page(0 ..< 10, more: true))
        let early = w.reach(summary(5).id)
        let near = w.reach(summary(7).id)
        #expect(!early)
        #expect(near)
        w.append(page(10 ..< 20, more: false))
        #expect(w.count == 20 && !w.hasMore)
        // Nothing left to fetch.
        let atEnd = w.reach(summary(19).id)
        #expect(!atEnd)
        #expect(w.position(of: summary(15).id) == 15)
    }

    @Test func appendSkipsRowsAlreadyLoaded() {
        var w = ConversationWindow(pageSize: 10)
        w.reset(with: page(0 ..< 10, more: true))
        w.append(page(8 ..< 18, more: true))
        #expect(w.count == 18)
        #expect(Set(w.items.map(\.id)).count == 18)
    }

    @Test func refreshReadsOnlyWhatTheUserReached() {
        var w = ConversationWindow(pageSize: 10, prefetchDistance: 3)
        w.reset(with: page(0 ..< 10, more: true))
        #expect(w.refreshLimit == 10 + 1) // reached row 0, plus a page of headroom
        for start in stride(from: 10, to: 100, by: 10) { w.append(page(start ..< start + 10, more: true)) }
        #expect(w.count == 100)
        _ = w.reach(summary(24).id)
        #expect(w.refreshLimit == 25 + 10) // not all 100 loaded rows
        w.reset(with: page(0 ..< 35, more: true))
        #expect(w.count == 35)
        #expect(w.reached == 24)
        w.clear()
        #expect(w.isEmpty && w.reached == 0 && w.refreshLimit == 10)
    }

    @Test func optimisticRemoveAndUpdateKeepIndexConsistent() {
        var w = ConversationWindow(pageSize: 10)
        w.reset(with: page(0 ..< 10, more: false))
        let removed = w.remove([summary(2).id, summary(3).id])
        let missing = w.remove([summary(42).id])
        #expect(removed == 2)
        #expect(missing == 0)
        #expect(w.position(of: summary(4).id) == 2)
        #expect(!w.contains(summary(2).id))
        w.update([summary(4).id]) { $0.isStarred = true }
        #expect(w.items[2].isStarred)
    }

    @Test func largeWindowLookupsStayFast() {
        var w = ConversationWindow(pageSize: 200)
        w.reset(with: page(0 ..< 200, more: true))
        for start in stride(from: 200, to: 20_000, by: 200) { w.append(page(start ..< start + 200, more: true)) }
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for n in 0 ..< 20_000 { _ = w.position(of: summary(n).id) }
        }
        #expect(w.count == 20_000)
        #expect(elapsed < .seconds(1))
    }
}

@Suite struct PerfTests {
    @Test func footprintAndStartTimeAreAvailable() throws {
        let bytes = try #require(Perf.physFootprint())
        #expect(bytes > 1_000_000)
        let ms = try #require(Perf.millisecondsSinceProcessStart())
        #expect(ms > 0 && ms < 24 * 3_600_000)
    }

    @MainActor @Test func intervalsEndOnlyForTheirSubject() {
        let interval = PerfInterval("Test")
        let idle = interval.end()
        #expect(idle == nil)
        interval.begin("a")
        #expect(interval.isTiming("a"))
        let wrong = interval.end("b")
        #expect(wrong == nil)
        #expect(interval.isRunning)
        interval.begin("b") // supersedes "a"
        #expect(!interval.isTiming("a"))
        let right = interval.end("b")
        #expect(right != nil)
        #expect(!interval.isRunning)
    }

    @Test func durationMilliseconds() {
        #expect(Duration.milliseconds(1_500).milliseconds == 1_500)
        #expect(abs(Duration.microseconds(250).milliseconds - 0.25) < 1e-9)
    }
}
