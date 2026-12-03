# CentralStore

Local-first mail store for Central. Swift 6 package (strict concurrency, macOS 15+) on
[GRDB](https://github.com/groue/GRDB.swift): SQLite in WAL mode through a `DatabasePool`, an
FTS5 index kept up to date as messages change, a Gmail-style search language, and an on-disk
cache for attachments and sanitized HTML bodies.

The UI, sync engine and providers live in other packages. They use this one through
`CentralStore`, and none of them need to import GRDB.

```sh
swift build
swift test                                          # 74 tests, Swift Testing
swift run -c release CentralStoreBenchmark          # 100k-message benchmark (≈15 s seed)
swift run -c release CentralStoreBenchmark 20000 20 # [messageCount] [iterations]
swift run -c release CentralStoreBenchmark semantic # 100k-vector cosine top-k + embedding throughput
```

## Layout on disk

```
<root>/central.sqlite (+ -wal, -shm)
<root>/accounts/<accountId>/attachments/<attachmentId>/<sanitized filename>
<root>/accounts/<accountId>/bodies/<messageId>.html
```

Every cached file sits under its account's directory. `removeAccount(id:)` deletes the account's
rows, which cascades to folders, conversations, messages, membership, attachments, drafts, sync
cursors, send-as identities, contacts and FTS rows, and then removes `accounts/<id>/`.
`localRowCounts(accountID:)` reports what's left per table (and orphaned FTS rows), so removal
can be verified.

## Send-as identities and contacts

`sendIdentity` holds each account's addresses (primary + Gmail aliases) with the provider's
signature and an optional local override (`replaceSendIdentities` keeps the override across
refreshes; `setSignature` edits it). `contact` counts mail exchanged per (account, address) —
sent-to counts for messages from me, received-from otherwise; drafts and no-reply senders are
skipped — and `contact_fts` (external-content FTS5, prefix indexes) backs
`contactSuggestions(matching:)`, which ranks by `(3·sent + received + 1) / (1 + age/30 days)`.
Migration `v4` backfills both from mail already stored. Attachment filenames come from providers,
so they're sanitized: separators, control characters and `..` are stripped, and a file can never
escape its directory.

## Schema

Dates are stored as Unix timestamps (`REAL`). Migrations are versioned and append-only
(`CentralSchema.migrator`).

| Migration | Contents |
|---|---|
| `v1_core` | `account`, `folder`, `conversation`, `message`, `messageFolder`, `conversationFolder`, `attachment`, `draft`, `syncState` |
| `v2_fullTextSearch` | `message_fts` (FTS5, `unicode61 remove_diacritics 2`, prefix indexes 2 and 3) + delete trigger |
| `v3_listIndexes` | `(…, lastMessageDate, conversationId)` keyset indexes; `conversationFolder.isUnread` + covering index for sidebar counts |
| `v4_semanticIndex` | `messageEmbedding` (`messageId` PK → `message` ON DELETE CASCADE, `modelId`, Float16 `vector` BLOB) + trigger that drops a vector when the message's subject/sender/snippet/body change |

| Table | Notes |
|---|---|
| `account` | `provider` (`gmail`/`outlook`), address, `aliases` (JSON). Aliases count as "me" for reply status. |
| `folder` | Gmail label (`kind = label`, many per message) or Outlook folder (`kind = folder`, one per message). `role` (inbox/sent/drafts/trash/spam/archive/starred/important/allMail), `isSystem`, `parentId`. Unique `(accountId, providerId)`. |
| `conversation` | Gmail thread / Outlook conversation. Aggregates (subject, snippet, first/last date, counts, unread, attachments, starred/flagged, participants, last sender) and the inputs to reply status (`lastMessageIsFromMe`, `lastInboundDate`, `lastOutboundDate`) are **re-derived from member messages on every write**. |
| `message` | Provider ids, RFC 822 ids, from/to/cc/bcc/reply-to (JSON), subject, snippet, `bodyText`, `sanitizedHTMLPath`, `internalDate`, read/starred/flagged/draft, `isFromMe`, headers. |
| `messageFolder` | Label/folder membership (`messageId`, `folderId`). |
| `conversationFolder` | Denormalized conversation↔folder index with `role`, `lastMessageDate` and `isUnread`. A mailbox list is a single index range scan. |
| `attachment` | Metadata plus lazy cache state: `downloadState` (`notDownloaded`/`downloading`/`downloaded`/`failed`), `localPath`, `lastError`. Re-syncing a message keeps cached content for unchanged provider ids. |
| `draft` | Local compose state, `clientSendId` (idempotency key), `sendState` (`editing`/`queued`/`sending`/`sent`/`failed`), recipients, bodies, local attachment URLs. |
| `syncState` | Per-account (`scope = ""`, Gmail `historyId`) or per-folder (`scope = folder provider id`, Graph `deltaLink`) cursors. |
| `message_fts` | `subject`, `sender`, `toRecipients`, `ccRecipients`, `bccRecipients`, `body`, `attachmentNames` (names and addresses). `rowid = message.id`. |

## API

Every method is `async` and runs on GRDB's queues, so it's safe to call from `@MainActor`.
Observations are plain `AsyncThrowingStream`s backed by `ValueObservation`, with duplicate
values removed.

```swift
let store = try CentralStore(directory: appSupport.appending(path: "Central"))

// Accounts & folders
let me = try await store.addAccount(Account(provider: .gmail, emailAddress: "me@gmail.com", aliases: ["me@work.com"]))
try await store.upsertFolders([NewFolder(providerId: "INBOX", name: "Inbox", kind: .label, role: .inbox, isSystem: true)], accountID: me.id)
try await store.removeAccount(id: me.id)            // all rows + cached files

// Sync engine writes (one transaction per batch: conversations, membership, attachments, FTS, aggregates)
let ids = try await store.upsertMessages([NewMessage(...)], accountID: me.id)
try await store.applyLabelChanges(accountID: me.id, providerMessageID: "m1", added: ["STARRED"], removed: ["INBOX"])
try await store.updateFlags(conversationIDs: [cid], FlagChange(read: true))
try await store.setFolders([archiveID], forMessages: ids)          // Outlook move
try await store.deleteMessages(providerIDs: ["m1"], accountID: me.id)
try await store.saveSyncState(SyncState(accountID: me.id, kind: .gmailHistoryId, cursor: "12345"))

// Lists (keyset pagination; unified views pass account: nil)
for try await page in store.observeConversations(in: .role(.inbox, account: nil), limit: 100) { … }
let next = try await store.conversations(in: .folder(labelID), limit: 100, after: ConversationCursor(after: last))
let counts = try await store.unreadConversationCounts()             // [FolderID: Int]
let thread = try await store.messages(conversationID: cid)

// Bodies & attachments
try await store.storeSanitizedHTML(html, messageID: id)            // caller sanitizes
try await store.markAttachmentDownloading(id: aid)
let url = try await store.storeAttachmentContent(data, id: aid)
try await store.evictAttachmentCache(accountID: me.id)

// Drafts
let draft = try await store.saveDraft(Draft(accountId: me.id, subject: "Hi"))
try await store.updateDraftSendState(id: draft.id!, .queued)

// Reply status (deterministic, from conversation aggregates; drafts ignored)
conversation.replyStatus                                            // .needsReply / .replied / .sentOnly
try await store.conversations(replyStatus: .needsReply, role: .inbox, olderThan: 3 * 86400)
```

## Search

```swift
let results = try await store.search("from:alex has:attachment budget")       // message hits
let threads = try await store.searchConversations("is:unread invoice OR receipt")
for try await update in store.searchUpdates("cheaper internet plan", semantic: myIndex, reranker: myReranker) {
    // .initial(keyword results) right away, then .refined(...) only if the order changed
}
```

### Syntax

| Operator | Meaning |
|---|---|
| `budget report` | all terms (AND), across subject, people, body and attachment names |
| `"action items"` | phrase |
| `-newsletter`, `-from:bot` | negation |
| `a OR b` | OR (binds tighter than the implicit AND), `( … )` groups |
| `from:` `to:` `cc:` `bcc:` `subject:` `filename:` | field match on names and addresses (`from:alex`, `to:"Sam Chen"`, `from:alex@acme.com`) |
| `has:attachment` | non-inline attachments |
| `is:unread` `is:read` `is:starred` `is:flagged` | flags |
| `is:unreplied` (`is:unanswered`) / `is:replied` (`is:answered`) | conversation has inbound mail and the user (address or any alias) has / hasn't sent a message after the latest inbound one. Drafts don't count. |
| `before:` `after:` (`2025/01/31`, `2025-01-31`) | date bounds (`before` exclusive) |
| `older_than:` `newer_than:` (`3d`, `2w`, `6m`, `1y`, `12h`) | relative dates |
| `in:inbox` `in:sent` `in:trash` `in:spam` `in:anywhere` …, `label:projects` | role or label/folder (by name, Gmail-style `a-b` for `a/b` and spaces, or provider id) |
| `account:me@work.com` | account by address, display name or id |

Unknown operators are treated as text, and malformed input never throws. Trash and spam are left
out unless the query names them with `in:`. The last bare term is prefix-matched for as-you-type
(`PrefixMatching.lastTerm`; `.allTerms` and `.none` are also available).

### How a query runs

1. `SearchQueryParser` builds a `SearchNode` AST.
2. `SearchCompiler` folds every top-level conjunct that's pure text (free text, field terms and
   OR/AND/NOT of them) into a single FTS5 `MATCH` expression, with column filters such as
   `{toRecipients ccRecipients bccRecipients} : "sam"*`. User text is always quoted, so it can't
   inject FTS syntax. Everything else becomes parameterized SQL over `message m`. Text that's
   OR-ed with non-text terms becomes an `m.id IN (SELECT rowid FROM message_fts WHERE … MATCH ?)`
   subquery.
3. Ranking adapts to how many messages match:
   * **relevance**: `bm25(message_fts, 10, 6, 3, 2, 1.5, 1, 4)` (subject > sender >
     attachment names > to > cc > bcc > body) × `(1 + w / (1 + age / halfLife))`. Recent mail
     gets up to a ×(1+w) boost, which halves every `recencyHalfLifeDays` (default w = 1,
     30 days).
   * **recency**: if a capped probe (`LIMIT maxRankedMatches + 1` over the doclist, ≈0.3 ms)
     finds more than `maxRankedMatches` (default 20,000) FTS matches, bm25 is skipped. The query
     walks `message_on_date` newest-first and checks each row against an in-memory set of
     matching rowids. Such queries are stopwords or 1–2 letter prefixes typed mid-word: bm25 barely
     tells their matches apart, and scoring all of them would cost about 2 µs per match. Pure
     filter queries are also newest-first. `SearchResults.ranking` reports which mode ran.
4. `searchConversations` groups results by conversation, scoring each by its best message.

### Everyday phrases

With `SearchOptions.naturalLanguage` (on by default) `NaturalLanguageQuery.rewrite` maps a few
phrases to operators before parsing, so "recruiters I haven't replied to" runs as
`recruiters is:unreplied`: reply status comes from conversation data, and only "recruiters" is
left for keyword and semantic matching. Quoted text and operator values are never rewritten.

| Phrase | Operator |
|---|---|
| "(that) I haven't / have not / didn't / never replied / responded / answered / gotten back (to) (yet)" | `is:unreplied` |
| "unanswered", "unreplied", "awaiting my reply", "waiting on me", "needs a reply" | `is:unreplied` |
| "(that) I('ve) (already) replied / responded / answered (to)" | `is:replied` |
| "with (an) attachment(s)", "that have attachments" | `has:attachment` |
| "unread" | `is:unread` |
| "today" / "yesterday" | `newer_than:1d` / `newer_than:2d` |
| "(from / in) (the) last / past week / month / year" | `newer_than:7d` / `1m` / `1y` |
| "(in) (the) last / past N hours / days / weeks / months / years" | `newer_than:N…` |

### Semantic search (on device)

`SemanticIndex` implements `SemanticCandidateProvider` with on-device embeddings; nothing is
sent anywhere. `SemanticIndexer` (an actor) keeps it current in the background.

* **Embedding.** `NLTextEmbedder.automatic()` uses Apple's NaturalLanguage models that are
  already on disk (it never calls `requestAssets`). It prefers `hybrid` (averaged word vectors
  of content words ⊕ ½ × mean-pooled `NLContextualEmbedding` tokens, 812-d) when the contextual
  model's assets are installed, then `wordAverage` (300-d), then `sentence` (512-d). On a small
  labelled set, mean-pooled contextual vectors alone scored MRR 0.59 (0.74 without stopwords);
  hybrid scored 1.00 and word averages 0.94. English only. The embedded text is subject, sender
  name and domain, snippet and the first 1,000 characters of the body (`EmbeddingText.document`).
  `TextEmbedder` is a protocol: `HashingTextEmbedder` is a deterministic fallback for tests.
* **Storage.** `messageEmbedding` holds one L2-normalized Float16 vector per non-draft message
  with the embedder's `modelID` (model revision + text pipeline version). Rows of other models are
  deleted and rebuilt on the indexer's first pass. Deleting a message or account cascades; editing
  the embedded text drops the row (trigger) so it's re-embedded.
* **Indexing.** Newest first, in batches of 32, embedding on a background-QoS queue, saving only
  if the message text is still what was embedded. Resumable: progress is the table itself. Call
  `schedule()` after store changes; `progress` streams `SemanticIndexProgress(indexed, total)`.
* **Query.** Brute-force cosine over an in-memory Float16 `VectorMatrix` (vImage → Float32 in
  2,048-row blocks, `vDSP_mmul`, blocks in parallel, quickselect top-k). Candidates below the
  embedder's `minimumSimilarity` or more than 0.2 below the best are dropped.
* **Merging.** `searchConversationUpdates(_:semantic:)` yields keyword + filter results
  immediately, then (if anything new matched) the same list with up to `semanticLimit`
  semantic-only conversations **appended below** it; the shown prefix never changes order.
  Every candidate is re-checked against the query's deterministic filters (`from:`, dates,
  `has:attachment`, `is:unreplied`, `in:`, `account:`, options' account scope, trash/spam), and
  filtered queries over-fetch candidates (8× limit) so filters don't starve the list.
  Message-level `searchUpdates` also takes `RefinementPolicy.appendOnly`, or the older
  `reorderAll`/`preserveTop(n)` reciprocal-rank fusion (k = 60).

`SearchReranker` (small-candidate re-ordering) stays a seam with no implementation; under
`.appendOnly` it only reorders the appended tail.

| Semantic top-50, 100k vectors (release, M5 Pro) | Memory | p50 ms | p95 ms |
|---|---:|---:|---:|
| 300-d (`wordAverage`) | 60 MB | 1.37 | 1.64 |
| 512-d (`sentence`/`contextual`) | 102 MB | 2.34 | 2.80 |
| 812-d (`hybrid`) | 162 MB | 4.04 | 4.61 |

Embedding cost per message: `hybrid` ≈11.6 ms, `contextual` ≈8.2 ms, `sentence` ≈3.6 ms,
`wordAverage` ≈0.3 ms. A 100k-message store takes ≈20 minutes of background CPU with `hybrid`.
The debug-build test `query100kVectors` measures ≈14 ms p50 at 812-d.

## Benchmarks

`CentralStoreBenchmark` seeds **100,000 synthetic messages**: 33k threads of 1–5 messages, two
accounts (Gmail labels plus Outlook folders), three years of dates, 2,000 correspondents and
attachments on about 1 in 6 messages. It then times each query 50 times after a warm-up and
reports p50 and p95. Body text is Zipfian: 50 stopwords, then about 6k terms, with real words such
as "budget" (≈24% of messages) or "invoice" (≈8%) placed at fixed ranks. Search timings are for
`searchConversations(limit: 50)`, so each one covers a full first page of conversation results,
conversation rows included. The as-you-type row times `search(limit: 1)` on every prefix of the
string as it's typed.

Apple M5 Pro, macOS 27.0.1, release build, warm page cache. Seeding ran at about 7,500 msg/s in
batches of 1,000 and produced a 437 MB database (FTS with prefix indexes is most of it).

| Case | Query | p50 ms | p95 ms | ranking |
|---|---|---:|---:|---|
| single term (frequent, >20k matches) | `budget` | 2.99 | 3.14 | recency |
| single term (mid-frequency) | `invoice` | 33.03 | 36.03 | relevance |
| two terms | `quarterly report` | 17.66 | 18.27 | relevance |
| as-you-type prefix | `invo` | 34.49 | 36.74 | relevance |
| phrase | `"action items"` | 9.64 | 10.65 | relevance |
| from: + has:attachment + text | `from:alex has:attachment budget` | 2.84 | 2.98 | relevance |
| subject: + is:unread | `subject:roadmap is:unread` | 0.86 | 0.91 | relevance |
| OR + negation | `invoice OR receipt -newsletter` | 40.58 | 60.48 | relevance |
| label + date | `label:projects after:2024/01/01 proposal` | 14.05 | 19.34 | relevance |
| in:inbox + older_than | `in:inbox older_than:1y contract` | 19.41 | 25.46 | relevance |
| account: + is:starred | `account:me@work.com is:starred` | 4.46 | 4.97 | recency |
| filters only | `is:unread has:attachment` | 3.88 | 4.42 | recency |
| three terms | `budget review deadline` | 1.12 | 1.23 | relevance |
| stress: stopword in ~every message | `the` | 7.13 | 7.35 | recency |
| stress: common prefix | `th` | 7.15 | 7.38 | recency |
| as-you-type, every prefix, limit 1 | `from:alex budg` | 4.03 | 41.30 | |

**The worst search p95 is 60 ms, against a target of under 100 ms.** The costliest
relevance-ranked queries are the ones with 5–20k matches, because bm25 cost grows linearly with
the match count. `maxRankedMatches` caps that cost: lowering it trades ranking quality for
latency.

| Conversation fetch | p50 ms | p95 ms |
|---|---:|---:|
| unified inbox, first 100 | 0.69 | 0.74 |
| Gmail inbox, first 100 | 0.69 | 0.71 |
| label, first 100 | 0.77 | 0.80 |
| all mail, first 100 | 0.75 | 0.79 |
| inbox, 10 consecutive keyset pages (total) | 7.02 | 7.21 |
| unread counts (sidebar) | 2.68 | 2.75 |
| open conversation (all messages) | 0.09 | 0.11 |

Running the benchmark with `CENTRAL_BENCH_DIR=/some/dir` keeps the seeded database for
`EXPLAIN QUERY PLAN` work.

## Notes for integrators

* **Sync engine**: hand the store provider-agnostic `NewMessage` batches. `bodyText: nil` keeps the
  stored body, for metadata-only refreshes. Unknown label or folder ids get placeholder folders
  that `upsertFolders` fills in later. Save cursors with `saveSyncState` in the same flow as the
  batch they describe.
* **UI**: observe `observeConversations` / `observeMessages` / `observeUnreadConversationCounts`.
  `ConversationCursor(after:)` gives you the next page.
* **HTML**: `storeSanitizedHTML` stores HTML as given. Sanitizing (and blocking remote content)
  happens before this call.
