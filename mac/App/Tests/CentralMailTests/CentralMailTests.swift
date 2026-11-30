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

@Suite struct SchedulePresetTests {
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    @Test func weekdayMorning() {
        let now = date(2026, 11, 25, 9, 20) // Wednesday
        #expect(SchedulePreset.laterToday.date(now: now, calendar: calendar) == date(2026, 11, 25, 13))
        #expect(SchedulePreset.tomorrowMorning.date(now: now, calendar: calendar) == date(2026, 11, 26, 8))
        #expect(SchedulePreset.tomorrowAfternoon.date(now: now, calendar: calendar) == date(2026, 11, 26, 13))
        #expect(SchedulePreset.thisWeekend.date(now: now, calendar: calendar) == date(2026, 11, 28, 9))
        #expect(SchedulePreset.thisWeekend.title(now: now, calendar: calendar) == "This weekend")
        #expect(SchedulePreset.nextWeek.date(now: now, calendar: calendar) == date(2026, 11, 30, 8))
    }

    @Test func laterTodayIsOnTheHourAndNotOfferedLateAtNight() {
        #expect(SchedulePreset.laterToday.date(now: date(2026, 11, 25, 10, 0), calendar: calendar) == date(2026, 11, 25, 13))
        #expect(SchedulePreset.laterToday.date(now: date(2026, 11, 25, 19, 30), calendar: calendar) == nil)
        let offered = SchedulePreset.available(SchedulePreset.snoozeChoices, now: date(2026, 11, 25, 22), calendar: calendar).map(\.0)
        #expect(offered == [.tomorrowMorning, .thisWeekend, .nextWeek])
    }

    @Test func weekendSkipsToNextWeekend() {
        let saturday = date(2026, 11, 28, 7)
        #expect(SchedulePreset.thisWeekend.date(now: saturday, calendar: calendar) == date(2026, 12, 5, 9))
        #expect(SchedulePreset.thisWeekend.title(now: saturday, calendar: calendar) == "Next weekend")
        #expect(SchedulePreset.nextWeek.date(now: saturday, calendar: calendar) == date(2026, 11, 30, 8))
        // Monday morning: next week means the following Monday.
        #expect(SchedulePreset.nextWeek.date(now: date(2026, 11, 30, 9), calendar: calendar) == date(2026, 12, 7, 8))
    }

    @Test func everyPresetIsInTheFuture() {
        var now = date(2026, 1, 1, 0)
        for _ in 0..<200 {
            for (_, d) in SchedulePreset.available(SchedulePreset.allCases, now: now, calendar: calendar) { #expect(d > now) }
            now = now.addingTimeInterval(3_600 * 7 + 13)
        }
    }
}

@Suite struct SnippetTests {
    let sig = Snippet(name: "Signature", body: "Best,\nVishnu", trigger: ";sig")
    let addr = Snippet(name: "Address", body: "1 Main St", trigger: ";addr")

    @Test func expandsWhenTheLastTriggerCharacterIsTyped() throws {
        let e = try #require(SnippetExpander.expansion(old: "Thanks\n;si", new: "Thanks\n;sig", snippets: [sig, addr]))
        #expect(e.text == "Thanks\nBest,\nVishnu")
        #expect(e.snippet == sig)
        #expect(e.replacementRange(in: "Thanks\n;sig") == NSRange(location: 7, length: 4))
    }

    @Test func expandsInTheMiddleOfText() throws {
        let e = try #require(SnippetExpander.expansion(old: "Hi ;add there", new: "Hi ;addr there", snippets: [sig, addr]))
        #expect(e.text == "Hi 1 Main St there")
    }

    @Test func doesNotExpandInsideWordsPastesOrDeletes() {
        #expect(SnippetExpander.expansion(old: "x;si", new: "x;sig", snippets: [sig]) == nil)
        #expect(SnippetExpander.expansion(old: "", new: ";sig", snippets: [sig]) == nil)          // paste
        #expect(SnippetExpander.expansion(old: ";sigg", new: ";sig", snippets: [sig]) == nil)     // delete
        #expect(SnippetExpander.expansion(old: ";si", new: ";sig", snippets: [Snippet(name: "n", body: "b")]) == nil)
        #expect(SnippetExpander.expansion(old: ";si", new: ";sig", snippets: [sig])?.text == "Best,\nVishnu")
    }

    @Test func libraryValidatesTriggersAndPersists() throws {
        var library = SnippetLibrary(snippets: [sig])
        #expect(library.problem(with: Snippet(name: "", body: "x")) != nil)
        #expect(library.problem(with: Snippet(name: "Dup", body: "x", trigger: ";sig")) != nil)
        #expect(library.problem(with: Snippet(name: "Overlap", body: "x", trigger: ";sig2")) != nil)
        #expect(library.problem(with: Snippet(name: "Space", body: "x", trigger: "; s")) != nil)
        #expect(library.problem(with: addr) == nil)
        library.upsert(addr)
        #expect(library.matching("add").map(\.name) == ["Address"])
        #expect(library.matching("sig").map(\.name) == ["Signature"])
        #expect(library.matching("").map(\.name) == ["Address", "Signature"])

        let defaults = try #require(UserDefaults(suiteName: "central-snippets-\(UUID().uuidString)"))
        library.save(to: defaults)
        #expect(SnippetLibrary.load(from: defaults) == library)
        library.remove(sig.id)
        #expect(library.snippets == [addr])
    }
}

@Suite struct MockLaterTests {
    @Test func snoozeLeavesInboxAndScheduledSendIsListedAndCancellable() async throws {
        let ds = MockMailboxDataSource(conversationCount: 300, startsBackgroundActivity: false)
        let first = try #require(await ds.conversations(in: .unified(.inbox)).first)
        await ds.enqueue(MailOperation(action: .snooze(until: .now.addingTimeInterval(3_600)), conversationIDs: [first.id]))
        #expect(await !ds.conversations(in: .unified(.inbox)).contains { $0.id == first.id })
        #expect(await ds.conversations(in: .unified(.snoozed)).contains { $0.id == first.id && $0.snoozedUntil != nil })
        await ds.enqueue(MailOperation(action: .unsnooze, conversationIDs: [first.id]))
        #expect(await ds.conversations(in: .unified(.inbox)).contains { $0.id == first.id })

        let draft = ComposeDraft(mode: .new, fromAccountID: AccountID("work"), to: ["a@b.c"], subject: "Later")
        try await ds.scheduleSend(draft, at: .now.addingTimeInterval(3_600))
        try await ds.scheduleSend(draft, at: .now.addingTimeInterval(7_200))
        #expect(await ds.scheduledSends().count == 1)
        #expect(await ds.cancelScheduledSend(draft.id)?.subject == "Later")
        #expect(await ds.scheduledSends().isEmpty)
    }
}
