# CentralSync

The local-first write path for Central: everything the user *does* to mail (mark read,
archive, label, delete, send) lands here first. It is applied to the local store
optimistically (< 50 ms, never waiting on the network), persisted durably, and executed
against Gmail / Microsoft Graph in the background with retry, ordering, coalescing and
conflict reconciliation.

Swift 6 (strict concurrency), macOS 15+, no third-party dependencies (system `sqlite3`).
UI-framework-free: SwiftUI/AppKit only consume it.

```
swift build
swift test      # 79 tests, deterministic (ManualClock, scripted provider)
```

## Products

| Product | Contents |
| --- | --- |
| `CentralSync` | Operation queue, outbox, undo stack, `SyncEngine` facade, reachability + sleep/wake, command registry, SQLite persistence |
| `CentralSyncTesting` | `ManualClock`, `ScriptedMailProvider` (simulated server with scriptable failures/deliveries), `CrashablePersistence` (simulated process death / disk errors). Usable from other packages' tests and SwiftUI previews |

## Integration points

Other packages are being built in parallel, so CentralSync defines the minimal protocols
it needs. Adapters live in the app (or in the store/provider packages) once they land.

| Protocol | Implemented by | Purpose |
| --- | --- | --- |
| `LocalMailboxApplying` | Local store (GRDB) | `states(for:)`, `apply(_:to:)`, `replaceState(_:for:)` — optimistic writes + reconciliation. Reference: `InMemoryLocalMailbox` |
| `MailProviderClient` | Gmail / Outlook providers (usually a router keyed by `AccountID`) | `perform(_:on:account:)` for mutations, `send(_:)`, `findSentMessage(messageIDHeader:account:)` for idempotent send verification. Throw `MailProviderError` (or let `classify` map `URLError`s) |
| `OperationPersistence` | `SQLiteOperationPersistence` (WAL, `synchronous=FULL`, own file so a cache rebuild never drops unsent work); `InMemoryOperationPersistence` for tests | Durable queue + outbox |
| `ReachabilityMonitoring` | `NetworkPathReachability` (NWPathMonitor); `FakeReachability` | Online/offline |
| `LifecycleMonitoring` | `WorkspaceLifecycleMonitor` (NSWorkspace sleep/wake); `FakeLifecycleMonitor` | Pause on sleep, recover on wake |
| `SyncClock` | `SystemClock`; `ManualClock` | Grace windows, backoff, undo-send delay |
| `ConflictResolving` | `DefaultConflictResolver` | Policy for `notFound` / `conflict(serverState:)` |
| `KeyBindingStore` | `JSONFileKeyBindingStore`; `InMemoryKeyBindingStore` | User shortcut overrides |

The engine's `recovery: (RecoveryReason) async -> Void` callback is where the app kicks a
catch-up sync (Gmail `history.list` / Graph delta) on `.launch`, `.reconnected`,
`.didWake`, `.credentialsRestored`. When incoming sync delivers server state for a
conversation, the store should write `await engine.queue.overlayPending(on: serverState, for: key)`
instead of the raw state, so unsent local intent is not visually reverted.

All observable activity is published on `engine.events` (`AsyncStream<SyncEvent>`) for
badges, "Couldn't archive — Retry" toasts and diagnostics.

```swift
let engine = SyncEngine.make(
    persistence: try SQLiteOperationPersistence(url: support.appending(path: "sync.sqlite")),
    local: store, provider: providerRouter,
    reachability: NetworkPathReachability(),
    lifecycle: await WorkspaceLifecycleMonitor(),
    recovery: { reason in await syncCoordinator.catchUp(reason) })
try await engine.start()

let receipt = try await engine.perform(.archive, on: selection)   // optimistic, offline-safe
try await engine.undoLast()                                       // "Undo Archive"
```

## Mailbox operation queue

Actions are **absolute** (`setRead(true)`, `move(.archive)`), never toggles, so re-sending
after a crash or an ambiguous failure is always safe. A bulk gesture fans out into one
`MailboxOperation` per conversation sharing a `batchID`; the executor re-groups ready
operations into provider batch requests by `(account, action)` (max 50, 4 concurrent).

```
            enqueue (persist → apply locally → return)
                   │
                   ▼
  ┌──────────▶  pending ──(grace elapsed, online, head of its conversation)──▶ inFlight
  │                ▲                                                          │
  │                └──── transient / timeout (backoff) / offline / auth ──────┤
  │                                                                            │
  │  user retry                                       success / already applied│
  │                                                                            ▼
 failed ◀──────── permanent error / attempts exhausted ────────────────── completed
 (local effect rolled back)                                     (removed from storage)
```

- **Durability:** the operation is committed before the local store is touched and
  before `enqueue` returns. If the local apply fails, the queue write is rolled back. On
  launch, `inFlight` rows reset to `pending`, and pending intent is re-applied to the
  local store (covers a crash between persist and apply, or a rebuilt cache).
- **Ordering:** at most one active operation per conversation is sent at a time, in
  enqueue order. Independent conversations proceed in parallel.
- **Coalescing:** a new action supersedes an unsent (`pending`) operation in the same
  dimension (read, starred, location, per-label) and inherits its prior state. If the net
  effect is a no-op and nothing was ever sent (read → unread), both disappear with no
  network call. read → unread → read ⇒ exactly one request.
- **Retry/backoff:** exponential with jitter (`RetryPolicy`), honouring `Retry-After`.
  `.offline` does not consume an attempt. `.authenticationRequired` suspends only that
  account until `credentialsRestored(for:)`.
- **Batches:** an item-specific failure (e.g. one `notFound`) in a batch triggers
  per-item re-issue to isolate it; whole-request failures (5xx, offline) apply to all.
- **Conflicts** (`DefaultConflictResolver`):
  - gone on server → trash/delete completes; anything else drops the local copy;
  - server already in the desired state → completed;
  - location changed elsewhere (server location ≠ our prior) → **server wins**, local
    state rebased onto the server state with remaining pending ops overlaid;
  - flags/labels → client intent wins, retried.

## Undo

`engine.perform` pushes a `MailboxUndoRecord` (prior state per conversation) onto a
bounded in-memory `UndoStack`; `engine.send` pushes an undo-send entry.

- **Inside the grace window** (default 5 s, the operation is still `pending` and unsent):
  the inverse coalesces with it and cancels it — no network call ever happens.
- **After it was sent:** an inverse operation (`markUnread`, `move(prior.location)`,
  `addLabel`…) is enqueued with no grace window, restoring each conversation's own prior
  state.
- **Permanent delete** has no inverse: undoable only before it is sent.

## Outbox

```
  draft ──send(delay)──▶ queued ──(sendAt reached, online)──▶ sending ──▶ sent
    ▲                     │  ▲                                  │
    └──── undo send ──────┘  └── offline / transient / timeout ─┤ (verify-before-resend)
    ▲                                                           │
    └──── edit ─── failed ◀──── permanent / attempts exhausted ─┘
```

- **Server drafts:** each draft's latest revision is uploaded to the provider (`saveDraft`)
  after `draftUploadDelay`. Saves inside the window coalesce. The first upload creates the
  draft, and later ones update the returned id. Creates are write-ahead and verified with
  `findDraft` after a crash or timeout. Sent and discarded drafts have their server copy
  deleted (send, then delete; discarded records stay as tombstones until then).
  `reconcileServerDrafts` applies the last-writer rules for drafts edited on another device
  (see `mac/README.md`).
- **Drafts are never silently lost:** every create/autosave is persisted (with a
  `revision` counter); failed messages keep their content and become drafts again on edit.
- **Idempotent sends:** each message gets one client-generated RFC 5322 `Message-ID` for
  its lifetime (also the provider idempotency key). `sending` is written *before* the
  network call. A message found in `sending` at launch, or one whose attempt timed out or
  got a 5xx, is flagged `requiresVerification`: before any re-send the outbox asks the
  provider `findSentMessage(messageIDHeader:)`, and if found marks it sent. Tests cover
  crash-after-delivery, crash-before-delivery, timeout-after-delivery and 5xx-after-delivery:
  each delivers exactly once.
- **Undo send:** a queued message is not eligible until `sendAt` (default 10 s);
  `cancelSend` before then returns it to `draft` with zero traffic. A message that might
  already be out (`requiresVerification`, `sending`, `sent`) returns `.tooLate`.
- **Offline:** messages wait in `queued` and drain on reconnect; offline doesn't consume
  attempts.

## Connectivity & lifecycle

`SyncEngine` keeps a set of `SuspensionReason`s (`offline`, `asleep`, `manual`). While
non-empty, the queue and outbox are paused (local enqueue keeps working). Going online /
waking clears the reason, resumes, fires the recovery callback, and wakes the run loop.
The run loop sleeps until the earliest eligible date (grace window, backoff, `sendAt`) or
until new work is signalled. Use `start(runLoop: false)` + `drainNow()` to drive it
manually (tests, background tasks).

## Command registry

`CommandRegistry<Context>` is the single source of truth for the ⌘K palette, menu bar
and keyboard handling. A `Command` is a `CommandDescriptor` (stable id, title, category,
default `KeyBinding`, scope, keywords) plus an availability predicate and an async
handler over an app-defined `Context` (selection, focused pane…). `StandardCommands.all`
is Central's built-in catalogue.

- `resolve(_:scope:context:)` handles single chords and sequences (`g i` → `.pending`
  then `.command`); scoped bindings shadow global ones; unavailable commands fall through.
- `search(_:context:)` — deterministic fuzzy ranking (exact > prefix > word prefix >
  substring > subsequence, keywords and category weighted lower).
- `setBinding` / `resetBinding` / `conflicts()` / import/export. Only differences from
  defaults are persisted, as JSON:

```json
{ "version": 1, "overrides": { "mailbox.archive": "shift+cmd+a", "mailbox.toggleStar": null } }
```

(`null` = the user removed the default shortcut.)
