# Performance

The brief treats performance as a product feature (section 4). This page shows how Central is
measured against those targets and what the latest run on this Mac found.

## How to run

```sh
cd App
scripts/bench.sh                                       # 100k messages, 50 iterations, 10 launches
scripts/bench.sh --messages 20000 --iterations 20 --launches 3
swift run -c release CentralBench --help               # in-process rows only (no --app)
```

`bench.sh` builds `Central.app` (release) and the `CentralBench` executable, then runs the
benchmark. It exits non-zero if any row fails.

## Method

**Synthetic store.** `CentralBench` seeds 100,000 messages into a temporary directory laid out the
way the app expects (`<dir>/Mail/central.sqlite`, `<dir>/sync.sqlite`). It writes them through
`CentralStore.applySyncBatch`, the same path sync uses, so the FTS index, the conversation
aggregates and the sanitized HTML body cache all match production. The corpus is deterministic
(seed 42):

- 2 accounts: Gmail (about 75% of mail) and Outlook.
- About 37.5k threads of 1 to 5 messages, spread over three years.
- 2,000 correspondents and 4 newsletter senders.
- Body text follows a Zipf distribution, with real words at realistic frequencies.
- About a third of messages have HTML bodies. Newsletters use table layouts with remote images.
- One message in six has 1 to 3 attachments.
- Gmail labels (Inbox, Sent, Trash, three user labels, about a third archived) and Outlook
  folders (Inbox, Archive, Sent Items, a user folder).
- 25% of messages are unread and about 3% are starred.

The result is a 518 MB database.

**Rows.** Each row reports p50 and p95. A row passes when **p95** is under the target, which is
stricter than judging on p50.

| Row | What is timed |
|---|---|
| Cold launch → first list | The built app runs with `-CentralBenchmarkLaunch YES -CentralDataDirectory <store>`, which turns off OAuth so it never reaches the network or the Keychain. The app measures from the kernel's process start time (`kinfo_proc.p_starttime`), so the number includes dyld, static initializers and window creation. It stops one main-queue turn after the first list rows appear, which is when SwiftUI has committed that frame. There are 10 launches; a discarded warm-up launch comes first. The disk cache is warm: purging it needs root. |
| Idle memory | `phys_footprint` (the number Activity Monitor shows) for the app, read 5 s after the first list renders, plus every WebKit helper process (WebContent, Networking, GPU) that appeared during the launch. The reader has the first conversation open. |
| Launch data path | In process: open `MailEnvironment` (both databases), read accounts and mailboxes, read the first 200 rows of the unified inbox. This is the part of launch that depends on the store's size. |
| Open cached conversation | `LiveMailboxDataSource.conversation(_:)` on random conversations from the first 6,000 inbox rows: headers, cached HTML bodies and attachments, mapped to `ConversationDetail`. WebKit layout and paint are not included. In the app, the `OpenConversation` signpost covers the whole path up to WebKit's `didFinish`. |
| Search keystroke → first results | Each keystroke of six typed queries (`bu`, `bud`, … `quarterly r` …) plus four operator queries, run through `LiveMailboxDataSource.search` over all 100k messages. Each sample adds the app's 30 ms keystroke debounce, so the row shows what the user sees. |
| Action → optimistic UI applied | What `AppModel.perform` does before any I/O: remove or edit the row in the loaded `ConversationWindow`. |
| Action → durable local commit | `enqueue`: the optimistic store write plus the persisted queue entry. Samples alternate archive and unarchive so the store ends where it started. The network is reported offline, so nothing is delivered. |

## Signposts

The app emits `os_signpost` intervals under subsystem `studio.central.mac`, category
`Performance`. You can see them in Instruments (os_signpost / Points of Interest) or with
`log stream --predicate 'subsystem == "studio.central.mac"' --signpost`.

| Interval | Begins | Ends |
|---|---|---|
| `Launch` | `AppModel.init` | One turn after the first list rows (or the empty state) appear |
| `OpenConversation` | The cursor lands on a conversation that isn't already shown | The reader's `WKWebView` finishes loading that conversation's body |
| `Search` | A search keystroke | One turn after the results are assigned and the cursor is set |
| `MailboxAction` | `AppModel.perform` | One turn after the optimistic list change |

The app also emits an `IdleMemory` event and logs `phys_footprint` 5 s after the first list
renders. The code is in `App/Sources/CentralMail/Performance.swift`.

## Results

Run on 29 Nov 2026 with `scripts/bench.sh`: 100,000 messages, 50 iterations per row, 10 app
launches. The release build is ad-hoc signed.

**Machine:** Mac17,9 · Apple M5 Pro · 48 GB RAM · macOS 27.0.1 (26A434)

| Metric | p50 | p95 | Target | Result |
|---|---:|---:|---:|:---:|
| Cold launch with cache → first list (app) | 289.7 ms | 409.5 ms | < 1 s | PASS |
| Idle memory, app + WebKit helpers | 93 MB | 93 MB | < 150 MB | PASS |
| Launch data path (open store → first page) | 7.2 ms | 10.5 ms | < 1 s | PASS |
| Open cached conversation | 1.04 ms | 2.15 ms | < 100 ms | PASS |
| Search keystroke → first results (100k) | 45.7 ms | 79.0 ms | < 100 ms | PASS |
| Action → optimistic UI applied | 0.00 ms | 0.03 ms | < 50 ms | PASS |
| Action → durable local commit | 0.51 ms | 1.20 ms | < 50 ms | PASS |

On its own, the app's footprint is about 60 MB. Three WebKit helpers add about 32 MB. In one
earlier run, a second set of helpers belonging to another app appeared during a launch and pushed
that sample to 122 MB. That run still passed. Helpers are matched by "appeared during the launch",
so this can over-count, but it can't under-count.

## Observations

- **Launch is dominated by the app, not the store.** About 290 ms passes from process start to
  first list, but the store part (open, accounts, mailboxes, 200 rows) takes about 7 ms on 100k
  messages. The rest is dyld, AppKit/SwiftUI window creation and the first layout. The first launch
  after a build is about 100 ms slower because of code-signature and dyld cache warm-up.
- **Search is the tightest target.** Most of its budget goes to SQLite FTS5 prefix expansion
  while the user types. Mid-frequency prefixes such as `inv`, `invo` and `contract` take
  45–58 ms (p95) in the store. The 30 ms debounce comes on top of that.
  - Fixed here: a trailing one-letter word (`contract r`) has no FTS prefix index, so it expanded
    to every term starting with that letter. That cost about 2× the rest of the query (66 ms vs
    37 ms; `quarterly r` 27 ms vs 5 ms) and barely narrowed the results. The data source now holds
    that letter back until the second character, as long as other terms constrain the search
    (`MailboxMapping.asYouTypeText`). The data-path p95 went from 58.8 ms to 49.0 ms.
  - Not changed: the result limit (200 vs 50 makes little difference) and the store's search
    internals. Room for further work: a 1-character prefix index, or moving the debounce to only
    fire when the previous search is still running.
- **Opening a cached conversation** takes about 1 ms in the data layer. In the app, the
  `OpenConversation` signpost is dominated by WKWebView, which loads off the main thread in its own
  process.
- **Actions** never wait on I/O. The list changes synchronously in `AppModel.perform`, and the
  durable commit (about 0.5 ms) runs on the data source actor afterwards.
- **No main-thread database work was found.** Every store call goes through
  `LiveMailboxDataSource` (an actor) and GRDB's pool. `AppModel` only awaits them.

### Conversation list paging

The list already read keyset pages of 200, but it had two scaling problems:

1. Every refresh (each sync change, each archive) re-read `max(200, loaded rows)` rows from the
   top. After scrolling 20k rows deep, every background change re-read and re-mapped all 20k.
2. Finding a row (cursor index, prefetch check on every row `onAppear`) was a linear scan of the
   loaded rows. That made scrolling and `j`/`k` O(n) per row.

`ConversationWindow` (in `CentralMail`, with tests) now owns the loaded slice:

- Lookups by id use an index and are O(1).
- It records the furthest row the user reached, whether by rows appearing or by cursor movement.
- It prefetches the next keyset page once that row is within 100 rows of the end (it was 40).
- A refresh re-reads only up to the reached row plus one page. Rows that were prefetched but never
  reached are dropped and paged in again when needed.

Selection, bulk selection and keyboard navigation work on the same ids as before.

## Not covered

- True cold-disk launch, which needs `sudo purge`. Older Macs also haven't been measured; the
  brief asks for both older and newer machines.
- Frame pacing while scrolling. Use the Instruments SwiftUI and Hitches templates for that.
- Memory during first sync of a large real mailbox, and `IdleMemory` after hours of use.
