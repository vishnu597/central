import CentralCore
import Foundation
import Testing
@testable import CentralStore

/// A small corpus with known answers.
struct SearchCorpus {
    let f: Fixture
    var ids: [String: MessageRowID] = [:]

    static func make() async throws -> SearchCorpus {
        let f = try await Fixture.make()
        var corpus = SearchCorpus(f: f)
        let messages: [RemoteMessage] = [
            msg("budget-alex", thread: "t1", from: alex, subject: "Q3 budget draft", body: "Here is the budget spreadsheet for Q3.", date: daysAgo(2),
                attachments: [RemoteAttachment(providerAttachmentId: "x1", filename: "budget-q3.xlsx")]),
            msg("budget-sam", thread: "t2", from: sam, subject: "Lunch?", body: "Is the budget approved? Let's grab lunch.", date: daysAgo(10), read: true),
            msg("alex-noatt", thread: "t3", from: alex, subject: "Offsite agenda", body: "Agenda for the offsite. Budget TBD.", date: daysAgo(40), read: true, starred: true),
            msg("invoice", thread: "t4", from: EmailAddress(name: "Billing", address: "billing@isp.net"), subject: "Your invoice", body: "Upgrade to a cheaper internet plan today.", date: daysAgo(100), labels: ["INBOX", "Label_1"]),
            msg("recruiter", thread: "t5", from: jordan, subject: "Exciting role", body: "Would you be open to a new role?", date: daysAgo(5)),
            msg("sent-to-alex", thread: "t6", from: meAddr, to: [alex], cc: [sam], subject: "Re: planning", body: "Thanks Alex, see the plan.", date: daysAgo(1), read: true, labels: ["SENT"]),
            msg("trashed", thread: "t7", from: alex, subject: "Old budget", body: "budget from last year", date: daysAgo(3), labels: ["TRASH"]),
            msg("spam", thread: "t8", from: EmailAddress(address: "win@prize.biz"), subject: "Budget winner", body: "You won a budget prize", date: daysAgo(1), labels: ["SPAM"]),
            msg("diacritic", thread: "t9", from: EmailAddress(name: "José Núñez", address: "jose@ejemplo.es"), subject: "Café meeting", body: "Reunión mañana", date: daysAgo(7)),
        ]
        let stored = try await f.store.upsertMessages(messages, accountID: f.me.id)
        for (m, id) in zip(messages, stored) { corpus.ids[m.providerMessageId] = id }
        return corpus
    }

    func search(_ q: String, _ configure: (inout SearchOptions) -> Void = { _ in }) async throws -> [String] {
        let reverse = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) })
        return try await f.store.search(q, options: f.searchOptions(configure)).hits.map { reverse[$0.messageID]! }
    }
}

@Suite struct SearchTests {
    @Test func freeTextExcludesTrashAndSpamByDefault() async throws {
        let c = try await SearchCorpus.make()
        let hits = try await c.search("budget ")
        #expect(Set(hits) == ["budget-alex", "budget-sam", "alex-noatt"])
        #expect(Set(try await c.search("budget in:anywhere")) == ["budget-alex", "budget-sam", "alex-noatt", "trashed", "spam"])
        #expect(try await c.search("budget in:trash") == ["trashed"])
        #expect(try await c.search("in:spam") == ["spam"])
    }

    @Test func briefExampleFromHasAttachmentBudget() async throws {
        let c = try await SearchCorpus.make()
        #expect(try await c.search("from:alex has:attachment budget") == ["budget-alex"])
    }

    @Test func fieldOperators() async throws {
        let c = try await SearchCorpus.make()
        #expect(Set(try await c.search("from:alex ")) == ["budget-alex", "alex-noatt"])
        #expect(Set(try await c.search("from:rivera ")) == ["budget-alex", "alex-noatt"])
        #expect(try await c.search("from:alex.rivera@acme.com") .count == 2)
        #expect(try await c.search("to:alex") == ["sent-to-alex"])
        #expect(try await c.search("cc:sam") == ["sent-to-alex"])
        #expect(try await c.search("subject:lunch") == ["budget-sam"])
        #expect(try await c.search("subject:\"q3 budget\"") == ["budget-alex"])
        #expect(try await c.search("filename:xlsx") == ["budget-alex"])
        #expect(try await c.search("filename:budget") == ["budget-alex"])
    }

    @Test func flagsAndStatus() async throws {
        let c = try await SearchCorpus.make()
        #expect(Set(try await c.search("is:unread")) == ["budget-alex", "invoice", "recruiter", "diacritic"])
        #expect(try await c.search("is:starred") == ["alex-noatt"])
        #expect(try await c.search("has:attachment") == ["budget-alex"])
        #expect(Set(try await c.search("budget is:read")) == ["budget-sam", "alex-noatt"])
    }

    @Test func dateOperators() async throws {
        let c = try await SearchCorpus.make()
        #expect(Set(try await c.search("budget older_than:7d")) == ["budget-sam", "alex-noatt"])
        #expect(try await c.search("budget newer_than:7d") == ["budget-alex"])
        #expect(try await c.search("older_than:3m") == ["invoice"])
        let cutoff = utcCalendar.date(byAdding: .day, value: -20, to: referenceNow)!
        let f = DateFormatter()
        f.calendar = utcCalendar
        f.timeZone = utcCalendar.timeZone
        f.dateFormat = "yyyy/MM/dd"
        #expect(Set(try await c.search("before:\(f.string(from: cutoff))")) == ["alex-noatt", "invoice"])
        #expect(try await c.search("after:\(f.string(from: cutoff)) from:alex") == ["budget-alex"])
    }

    @Test func labelsInAndAccount() async throws {
        let c = try await SearchCorpus.make()
        #expect(try await c.search("label:projects") == ["invoice"])
        #expect(try await c.search("in:sent") == ["sent-to-alex"])
        #expect(try await c.search("label:nonexistent").isEmpty)
        #expect(try await c.search("account:me@example.com subject:lunch") == ["budget-sam"])
        #expect(try await c.search("account:other@nowhere.com").isEmpty)
        // Gmail-style label name with nesting.
        let ids = try await c.f.store.upsertMessages([msg("nested", from: sam, subject: "Nested", body: "n", date: daysAgo(1), labels: ["Label_2"])], accountID: c.f.me.id)
        #expect(try await c.f.store.search("label:projects-budget", options: c.f.searchOptions()).hits.map(\.messageID) == ids)
    }

    @Test func negationAndOr() async throws {
        let c = try await SearchCorpus.make()
        #expect(Set(try await c.search("budget -from:sam")) == ["budget-alex", "alex-noatt"])
        #expect(Set(try await c.search("budget -lunch")) == ["budget-alex", "alex-noatt"])
        #expect(Set(try await c.search("from:sam OR from:jordan")) == ["budget-sam", "recruiter"])
        #expect(Set(try await c.search("lunch OR invoice")) == ["budget-sam", "invoice"])
        // OR mixing text and a flag falls back to SQL.
        #expect(Set(try await c.search("lunch OR is:starred")) == ["budget-sam", "alex-noatt"])
        // Pure negation.
        #expect(!(try await c.search("-budget")).contains("budget-alex"))
        #expect((try await c.search("-budget")).contains("recruiter"))
        #expect(Set(try await c.search("-is:read -from:me")) == ["budget-alex", "invoice", "recruiter", "diacritic"])
    }

    @Test func phrasesAndPrefixes() async throws {
        let c = try await SearchCorpus.make()
        #expect(try await c.search("\"cheaper internet plan\"") == ["invoice"])
        #expect(try await c.search("\"internet cheaper\"").isEmpty)
        // As-you-type: last term is a prefix.
        #expect(Set(try await c.search("budg")) == ["budget-alex", "budget-sam", "alex-noatt"])
        #expect(try await c.search("budg") { $0.prefixMatching = .none }.isEmpty)
        #expect(try await c.search("spreadsh") == ["budget-alex"])
        #expect(try await c.search("from:jor") == ["recruiter"])
    }

    @Test func diacriticsAreFolded() async throws {
        let c = try await SearchCorpus.make()
        #expect(try await c.search("cafe") == ["diacritic"])
        #expect(try await c.search("manana") == ["diacritic"])
        #expect(try await c.search("from:jose") == ["diacritic"])
    }

    @Test func rankingBlendsRelevanceAndRecency() async throws {
        let c = try await SearchCorpus.make()
        // Subject + attachment + body match and newest: first.
        let hits = try await c.search("budget")
        #expect(hits.first == "budget-alex")
        // Pure-filter queries are newest first.
        #expect(try await c.search("from:alex") == ["budget-alex", "alex-noatt"])

        // Recency: two identical messages, the newer ranks first unless recency is off.
        let f = c.f
        let ids = try await f.store.upsertMessages([
            msg("old-dup", from: sam, subject: "zebra", body: "zebra", date: daysAgo(300)),
            msg("new-dup", from: sam, subject: "zebra", body: "zebra", date: daysAgo(1)),
        ], accountID: f.me.id)
        let ranked = try await f.store.search("zebra", options: f.searchOptions()).hits
        #expect(ranked.map(\.messageID) == [ids[1], ids[0]])
        #expect(ranked[0].score > ranked[1].score)
        let noRecency = try await f.store.search("zebra", options: f.searchOptions { $0.recencyWeight = 0 }).hits
        #expect(abs(noRecency[0].score - noRecency[1].score) < 1e-9)
    }

    @Test func accountScopingOption() async throws {
        let c = try await SearchCorpus.make()
        let other = try await c.f.store.addAccount(Account(provider: .outlook, emailAddress: "x@work.com"))
        try await c.f.store.upsertMessages([msg("w1", from: alex, subject: "budget at work", body: "w", date: daysAgo(1), labels: [])], accountID: other.id)
        let all = try await c.f.store.search("budget", options: c.f.searchOptions()).hits
        #expect(all.contains { $0.accountID == other.id })
        let scoped = try await c.f.store.search("budget", options: c.f.searchOptions { $0.accountIDs = [other.id] }).hits
        #expect(scoped.map(\.accountID) == [other.id])
        #expect(try await c.f.store.search("account:x@work.com", options: c.f.searchOptions()).hits.count == 1)
    }

    @Test func conversationLevelResults() async throws {
        let c = try await SearchCorpus.make()
        try await c.f.store.upsertMessages([
            msg("budget-alex-2", thread: "t1", from: alex, subject: "Re: Q3 budget draft", body: "Updated budget attached", date: daysAgo(1)),
        ], accountID: c.f.me.id)
        let convs = try await c.f.store.searchConversations("budget", options: c.f.searchOptions())
        #expect(convs.count == 3)
        #expect(convs[0].conversation.providerThreadId == "t1")
        #expect(convs[0].matchedMessageIDs.count == 2)
    }

    @Test func hugeMatchSetsFallBackToRecencyOrder() async throws {
        let c = try await SearchCorpus.make()
        try await c.f.store.upsertMessages([
            msg("budget-alex-2", thread: "t1", from: alex, subject: "Re: Q3 budget draft", body: "Updated budget attached", date: daysAgo(0.5)),
        ], accountID: c.f.me.id)
        let relevance = try await c.f.store.search("budget", options: c.f.searchOptions())
        #expect(relevance.ranking == .relevance)

        let options = c.f.searchOptions { $0.maxRankedMatches = 1 }
        let recency = try await c.f.store.search("budget", options: options)
        #expect(recency.ranking == .recency)
        #expect(Set(recency.hits.map(\.messageID)) == Set(relevance.hits.map(\.messageID)))
        #expect(recency.hits.map(\.date) == recency.hits.map(\.date).sorted(by: >))
        #expect(recency.hits.allSatisfy { $0.source == .keyword })

        // Filters still apply on the recency path.
        let filtered = try await c.f.store.search("budget has:attachment", options: options).hits
        #expect(!filtered.isEmpty)
        #expect(Set(filtered.map(\.messageID)).isSubset(of: Set(relevance.hits.map(\.messageID))))

        let convs = try await c.f.store.searchConversations("budget", options: options)
        #expect(convs.count == 3)
        #expect(convs[0].conversation.providerThreadId == "t1")
        #expect(convs[0].matchedMessageIDs.count == 2)
        #expect(try await c.f.store.searchConversations("budget", options: c.f.searchOptions { $0.maxRankedMatches = 1; $0.limit = 1 }).count == 1)
    }

    @Test func weirdInputIsSafe() async throws {
        let c = try await SearchCorpus.make()
        for q in ["\"", "*", "a\"b", "NEAR(", "budget AND", "{subject}:x", "-", "()", "body:", "'; DROP TABLE message; --", "^"] {
            _ = try await c.search(q)
        }
        #expect(try await c.f.store.search("", options: c.f.searchOptions()).hits.count == 7) // all non-trash/spam
    }

    @Test func indexReflectsUpdates() async throws {
        let c = try await SearchCorpus.make()
        #expect(try await c.search("giraffe").isEmpty)
        try await c.f.store.upsertMessages([msg("recruiter", thread: "t5", from: jordan, subject: "Exciting role", body: "a giraffe appears", date: daysAgo(5))], accountID: c.f.me.id)
        #expect(try await c.search("giraffe") == ["recruiter"])
        #expect(try await c.search("open new role").isEmpty)
    }
}

// MARK: - Hooks

struct FakeSemantic: SemanticCandidateProvider {
    let ids: [MessageRowID]
    func candidates(for query: SearchQuery, text: String, limit: Int) async throws -> [SemanticCandidate] {
        ids.enumerated().map { SemanticCandidate(messageID: $1, similarity: 1 - Double($0) * 0.1) }
    }
}

struct ReverseReranker: SearchReranker {
    func rerank(query: SearchQuery, candidates: [RerankCandidate]) async throws -> [MessageRowID] {
        candidates.map(\.hit.messageID).reversed()
    }
}

@Suite struct SearchHookTests {
    @Test func keywordOnlyEmitsSingleInitialUpdate() async throws {
        let c = try await SearchCorpus.make()
        var updates: [SearchUpdate] = []
        for try await u in c.f.store.searchUpdates("budget", options: c.f.searchOptions()) { updates.append(u) }
        #expect(updates.count == 1)
        guard case .initial(let r) = updates[0] else { Issue.record("expected initial"); return }
        #expect(r.hits.count == 3)
    }

    @Test func semanticCandidatesRespectFiltersAndMerge() async throws {
        let c = try await SearchCorpus.make()
        // "cheaper internet" semantically matches the invoice, but the provider also returns
        // a trashed message and a message that fails `is:unread` — both must be dropped.
        let semantic = FakeSemantic(ids: [c.ids["invoice"]!, c.ids["trashed"]!, c.ids["budget-sam"]!])
        var last: SearchResults?
        for try await u in c.f.store.searchUpdates("save money is:unread", options: c.f.searchOptions(), semantic: semantic, refinement: .reorderAll) {
            switch u {
            case .initial(let r): #expect(r.hits.isEmpty)
            case .refined(let r): last = r
            }
        }
        let refined = try #require(last)
        #expect(refined.hits.map(\.messageID) == [c.ids["invoice"]!])
        #expect(refined.hits[0].source == .semantic)
    }

    @Test func rerankerRespectsPreserveTop() async throws {
        let c = try await SearchCorpus.make()
        var initial: [MessageRowID] = []
        var refined: [MessageRowID] = []
        for try await u in c.f.store.searchUpdates("budget", options: c.f.searchOptions(), reranker: ReverseReranker(), refinement: .preserveTop(1)) {
            switch u {
            case .initial(let r): initial = r.hits.map(\.messageID)
            case .refined(let r): refined = r.hits.map(\.messageID)
            }
        }
        #expect(initial.count == 3)
        #expect(refined.first == initial.first) // pinned
        #expect(refined == [initial[0], initial[2], initial[1]])
    }
}
