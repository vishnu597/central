import CentralCore
import Foundation
import Testing
@testable import CentralStore

@Suite struct ParserTests {
    let parser = SearchQueryParser(prefixMatching: .none, calendar: utcCalendar)

    func terms(_ q: String) -> SearchNode { parser.parse(q).root }

    @Test func combinedOperatorsAndText() {
        #expect(terms("from:alex has:attachment budget") == .and([
            .term(.field(.from, "alex", phrase: false, prefix: false)),
            .term(.hasAttachment),
            .term(.text("budget", phrase: false, prefix: false)),
        ]))
    }

    @Test func singleTermIsNotWrapped() {
        #expect(terms("budget") == .term(.text("budget", phrase: false, prefix: false)))
        #expect(parser.parse("").isEmpty)
        #expect(parser.parse("   ").isEmpty)
    }

    @Test func quotedPhrasesAndQuotedFieldValues() {
        #expect(terms("\"quarterly report\" subject:\"q3 plan\"") == .and([
            .term(.text("quarterly report", phrase: true, prefix: false)),
            .term(.field(.subject, "q3 plan", phrase: true, prefix: false)),
        ]))
    }

    @Test func negation() {
        #expect(terms("budget -draft -from:sam") == .and([
            .term(.text("budget", phrase: false, prefix: false)),
            .not(.term(.text("draft", phrase: false, prefix: false))),
            .not(.term(.field(.from, "sam", phrase: false, prefix: false))),
        ]))
        // Hyphenated words are not negations.
        #expect(terms("e-mail") == .term(.text("e-mail", phrase: false, prefix: false)))
    }

    @Test func orBindsTighterThanAnd() {
        #expect(terms("budget from:alex OR from:sam") == .and([
            .term(.text("budget", phrase: false, prefix: false)),
            .or([.term(.field(.from, "alex", phrase: false, prefix: false)), .term(.field(.from, "sam", phrase: false, prefix: false))]),
        ]))
        // Lower-case "or" is just a word (Gmail semantics).
        #expect(terms("this or that") == .and([
            .term(.text("this", phrase: false, prefix: false)),
            .term(.text("or", phrase: false, prefix: false)),
            .term(.text("that", phrase: false, prefix: false)),
        ]))
    }

    @Test func parenthesesAndFieldGroups() {
        #expect(terms("(budget OR invoice) is:unread") == .and([
            .or([.term(.text("budget", phrase: false, prefix: false)), .term(.text("invoice", phrase: false, prefix: false))]),
            .term(.status(.unread)),
        ]))
        #expect(terms("from:(alex OR sam)") == .or([
            .term(.field(.from, "alex", phrase: false, prefix: false)),
            .term(.field(.from, "sam", phrase: false, prefix: false)),
        ]))
        #expect(terms("-(a b)") == .not(.and([.term(.text("a", phrase: false, prefix: false)), .term(.text("b", phrase: false, prefix: false))])))
    }

    @Test func statusAndLocationOperators() {
        #expect(terms("is:unread is:starred is:read is:flagged is:unreplied") == .and([
            .term(.status(.unread)), .term(.status(.starred)), .term(.status(.read)),
            .term(.status(.flagged)), .term(.status(.unreplied)),
        ]))
        #expect(terms("in:Inbox label:Projects/Budget account:me@work.com") == .and([
            .term(.location("inbox")), .term(.label("Projects/Budget")), .term(.account("me@work.com")),
        ]))
        #expect(terms("cc:sam bcc:boss to:alex filename:pdf") == .and([
            .term(.field(.cc, "sam", phrase: false, prefix: false)),
            .term(.field(.bcc, "boss", phrase: false, prefix: false)),
            .term(.field(.to, "alex", phrase: false, prefix: false)),
            .term(.field(.filename, "pdf", phrase: false, prefix: false)),
        ]))
    }

    @Test func dates() {
        let jan15 = utcCalendar.date(from: DateComponents(year: 2024, month: 1, day: 15))!
        #expect(terms("before:2024/01/15") == .term(.before(jan15)))
        #expect(terms("after:2024-01-15") == .term(.after(jan15)))
        #expect(terms("after:01/15/2024") == .term(.after(jan15)))
        #expect(terms("older_than:3d newer_than:2y older_than:1m") == .and([
            .term(.olderThan(RelativeAge(value: 3, unit: .day))),
            .term(.newerThan(RelativeAge(value: 2, unit: .year))),
            .term(.olderThan(RelativeAge(value: 1, unit: .month))),
        ]))
        // Invalid values degrade to free text instead of failing.
        #expect(terms("before:yesterday") == .term(.text("before:yesterday", phrase: false, prefix: false)))
        #expect(terms("older_than:abc") == .term(.text("older_than:abc", phrase: false, prefix: false)))
    }

    @Test func unknownOperatorsAreText() {
        #expect(terms("http://x.com") == .term(.text("http://x.com", phrase: false, prefix: false)))
        #expect(terms("re:meeting") == .term(.text("re:meeting", phrase: false, prefix: false)))
    }

    @Test func prefixMatchingForAsYouType() {
        let typing = SearchQueryParser(prefixMatching: .lastTerm, calendar: utcCalendar)
        #expect(typing.parse("from:alex budg").root == .and([
            .term(.field(.from, "alex", phrase: false, prefix: false)),
            .term(.text("budg", phrase: false, prefix: true)),
        ]))
        // Trailing whitespace means the word is complete.
        #expect(typing.parse("budget ").root == .term(.text("budget", phrase: false, prefix: false)))
        #expect(typing.parse("from:ale").root == .term(.field(.from, "ale", phrase: false, prefix: true)))
        // Explicit star always works; quoted phrases never get an implicit prefix.
        #expect(parser.parse("proj*").root == .term(.text("proj", phrase: false, prefix: true)))
        #expect(typing.parse("\"exact\"").root == .term(.text("exact", phrase: true, prefix: false)))
    }

    @Test func freeTextAndStructuredFilters() {
        let q = parser.parse("from:alex cheaper internet plan -spam is:unread")
        #expect(q.freeText == "cheaper internet plan")
        #expect(q.structuredFilters == .and([.term(.field(.from, "alex", phrase: false, prefix: false)), .term(.status(.unread))]))
    }

    @Test func malformedInputNeverCrashes() {
        for input in ["(", ")", "((a", "a OR", "OR b", "-", "--x", "from:", "\"unterminated", "from:(", "a)b(c", "is:", ":::"] {
            _ = parser.parse(input)
        }
    }
}

@Suite struct CompilerTests {
    @Test func ftsExpressionShapes() {
        let p = SearchQueryParser(prefixMatching: .none)
        func fts(_ q: String) -> String? { SearchCompiler.fts(p.parse(q).root) }
        #expect(fts("budget") == "\"budget\"")
        #expect(fts("from:alex budget") == "(sender : \"alex\" AND \"budget\")")
        #expect(fts("a -b") == "((\"a\") NOT \"b\")")
        #expect(fts("a OR b") == "(\"a\" OR \"b\")")
        #expect(fts("to:sam") == "{toRecipients ccRecipients bccRecipients} : \"sam\"")
        #expect(fts("budget is:unread") == nil)
        #expect(SearchCompiler.phrase("say \"hi\"", prefix: true) == "\"say \"\"hi\"\"\"*")
        #expect(SearchCompiler.phrase("***", prefix: false) == nil)
    }
}
