# Central for Mac

Central is a local-first, keyboard-first native macOS mail client for Gmail and
Outlook. Everything you see comes from a local SQLite store. Actions apply locally
right away and reach the provider in the background. Sync runs off the main thread.

This directory holds the app and the Swift packages it's built from. Each package
builds and tests on its own (`swift build && swift test` in its folder). The app
composes them.

## Packages

| Package | What it owns |
| --- | --- |
| [`CentralCore`](Packages/CentralCore) | Provider-neutral domain types shared by everything below: `Account`, `AccountID`, `ProviderKind`, `ConversationKey`/`ConversationID`, `EmailAddress`, `MailboxLocation`/`ConversationState`, `MailboxAction`, `RemoteFolder`, `RemoteMessage`, `SyncBatch`/`SyncCursor`/`ProviderSyncEvent`, `SendRequest`/`SentMessageReceipt`, `MailProviderError`. Two protocols: **`MailProvider`** (what a mail service can do) and **`AccessTokenProvider`** (where its OAuth tokens come from). It has no dependencies. |
| [`CentralAuth`](Packages/CentralAuth) | OAuth 2.0 + PKCE for public native clients (`OAuthClient`, which conforms to `AccessTokenProvider`), Google and Microsoft configurations, the browser sign-in (`WebAuthenticationSession`), and Keychain credential storage. |
| [`CentralGmail`](Packages/CentralGmail) | Gmail REST client, MIME parsing/building, history-based sync and push hints. `GmailMailProvider` conforms to `MailProvider`. Gmail wire DTOs use a `Gmail` prefix and stay package-specific. |
| [`CentralOutlook`](Packages/CentralOutlook) | Microsoft Graph client: per-folder delta sync, mutations, send coordination. `OutlookMailProvider` conforms to `MailProvider` and gets its tokens from `AccessTokenProvider` (CentralAuth's Microsoft configuration). Graph DTOs use a `Graph` prefix. |
| [`CentralStore`](Packages/CentralStore) | GRDB/SQLite store: accounts, folders/labels, conversations, messages, attachments cache, sync cursors, FTS5 search, and on-device semantic search (NaturalLanguage embeddings, background `SemanticIndexer`). Applies a `SyncBatch` and its cursor in one transaction, sweeps snapshot leftovers, and derives `ConversationState` for the sync engine. |
| [`CentralSync`](Packages/CentralSync) | The durable optimistic operation queue (coalescing, retry/backoff, conflict resolution), outbox (idempotent sends, undo send), undo stack, connectivity/lifecycle handling, and `MailProviderRouter`. The router adapts any `MailProvider` to the engine's `MailProviderClient` and routes each call by account. |
| [`CentralDesign`](Packages/CentralDesign) | Design tokens and shared SwiftUI components. |
| [`App`](App) | `CentralMail` holds the UI models and the `MailboxDataSource`/`AccountConnecting` seams, plus the mock. `CentralMailLive` is the composition layer. `Central` is the SwiftUI app. |

## How they fit

```
                              ┌──────────────┐
                              │ CentralCore  │  shared types + MailProvider + AccessTokenProvider
                              └──────┬───────┘
          ┌───────────────┬──────────┼──────────────┬───────────────┐
          ▼               ▼          │              ▼               ▼
    ┌───────────┐   ┌───────────┐    │        ┌───────────┐   ┌───────────┐
    │CentralAuth│◀──│CentralGmail│   │        │CentralStore│  │CentralSync│
    │           │◀──│CentralOutlook  │        └─────┬─────┘   └─────┬─────┘
    └─────┬─────┘   └─────┬─────┘    │              │               │
          └───────────────┴──────────┴──────┬───────┴───────────────┘
                                            ▼
                         App/CentralMailLive (MailEnvironment)
                                            ▼
          App/CentralMail (UI models, MailboxDataSource) ◀── App/Central (SwiftUI) ──▶ CentralDesign
```

CentralGmail and CentralOutlook depend on CentralCore and CentralAuth. CentralStore,
CentralSync and CentralAuth depend only on CentralCore. Nothing below the app depends
on a provider package, so CentralStore and CentralSync never see Gmail or Graph types.

At runtime, `MailEnvironment` (in `App/Sources/CentralMailLive`) owns one of each:

```
UI (main actor)
 └─ AppModel ──▶ MailboxDataSource
                  └─ LiveMailboxDataSource (actor)
                       ├─ reads ──────────▶ CentralStore (keyset-paged lists, FTS5 search, cached bodies)
                       ├─ search ─────────▶ keyword results now, semantic matches appended below (SemanticIndex)
                       ├─ actions/undo ───▶ SyncEngine ─ queue ─▶ StoreLocalMailbox (optimistic apply)
                       │                               └───────▶ MailProviderRouter ─▶ Gmail/Outlook MailProvider
                       ├─ send ───────────▶ SyncEngine ─ outbox ─▶ MailProviderRouter
                       └─ events ◀──────── SyncEngine events + MailSyncCoordinator updates
MailSyncCoordinator (actor): provider.folders() → store; provider.sync(from: store cursors)
   → applySyncBatch (batch + cursor, one transaction) → sweep finished snapshots
   → re-apply still-pending local operations on top (incoming sync never reverts an optimistic change)
   Runs at launch, after sign-in, on Gmail IMAP IDLE push hints, on app activation, on wake/reconnect/
   credential restore (engine recovery), and on an adaptive poll (PollingPolicy, below).
GmailPushHints (actor): one GmailIdleWatcher per Gmail account (IMAP IDLE on INBOX)
   → EXISTS/EXPUNGE/FETCH → debounced 400 ms → coordinator.pushHint → the same sync as above
```

- **Semantic search.** `MailEnvironment` creates a `SemanticIndexer` when a NaturalLanguage model is on the Mac. It indexes at background priority at launch and after every store change, and its progress shows in the sidebar footer and hint bar ("Indexing for search"). `MailboxDataSource.searchUpdates` streams keyword results first, then the same list with meaning-based matches appended; `AppModel` never moves rows already shown. No mail text leaves the machine.
- **Delivery latency.** New Gmail mail usually shows up within 1–2 s (target: 1–5 s). IMAP IDLE reports
  the change, and the coordinator runs its normal history sync. IMAP never fetches content. Triggers for
  one account coalesce: a trigger that lands mid-sync queues at most one follow-up pass.
- **Polling (`PollingPolicy`).** Gmail history and Outlook delta poll every 20 s while the app is active
  (`defaults write studio.central.mac CentralPollingInterval 15`–`30`). Accounts with a live IDLE
  connection poll every 2 min as a safety net. When the app is inactive or hidden, every account polls
  every 3 min. Activation, wake and reconnect sync immediately, and wake/reconnect also re-open IDLE
  connections. Automatic syncs never run before a provider's `Retry-After`.
- **IDLE needs `https://mail.google.com/`.** New Google sign-ins request it alongside `gmail.modify`.
  An account whose saved grant lacks it (signed in before this change), or whose IMAP sign-in is refused,
  just polls. Nothing shows in the UI, and the reason goes to the unified log (`studio.central.mac` /
  `gmail-idle`). Signing in to that Gmail account again from onboarding grants the scope and starts
  IDLE. `defaults write studio.central.mac CentralDisableIMAPIdle -bool YES` turns IDLE off.

- **Threading.** `LiveLaunch.make()` returns a data source and a connector right away. It opens the store, the sync database and the engine in a detached task. All store, network and sync work runs on actors or GRDB's pools. Only the browser sign-in sheet runs on the main actor.
- **Mock.** `MockMailboxDataSource` stays behind the same protocol. The app uses it with `-CentralMockData YES`, and automatically for `-CentralScene`/`-CentralSnapshot`, so demo scenes and window snapshots don't change.
- **Sign-in.** Onboarding calls `LiveAccountConnector.connect(_:)`. That runs the CentralAuth browser flow under a fresh account ID, then `MailEnvironment.addAccount`. `addAccount` reads the provider profile, stores the account (or re-keys credentials onto an existing account with the same address), registers the provider, and starts the first sync.

## Drafts

Drafts are local-first and synced to the provider's Drafts (Gmail `users.drafts`, Graph
Drafts folder):

- **Local save.** The composer autosaves 1 s after the last edit. `saveDraft` returns only
  after the outbox has committed the revision to `sync.sqlite` (WAL, `synchronous=FULL`).
  The composer draft and its outbox record share one UUID, so drafts reopen after a relaunch
  with To/Cc/Bcc, subject, body, staged attachments and reply context (`DraftContext`).
- **Server copy.** The outbox uploads the *latest* revision 2 s after an edit. Saves inside
  that window coalesce, and an upload in flight picks up newer revisions when it finishes.
  The first upload creates the draft, and every later one updates the returned draft id.
  Creates are write-ahead: a crash or timeout is resolved with `findDraft` (by the draft's own
  header), never by a second create. If the server save fails, the local copy stays and the
  composer and Drafts row show "Saved on this Mac — not synced".
- **List.** Drafts lists merge local drafts (one row each, under `local-draft:<uuid>` keys)
  with synced server drafts. Rows whose draft this Mac tracks are hidden, so a draft never
  shows twice. Return or a double-click in Drafts reopens the draft. A server-only draft is
  adopted (attachments downloaded) on open.
- **Send** is send-then-delete. The draft goes through the normal idempotent outbox send (one
  Message-ID for its lifetime, verified before any resend). The server draft is deleted after
  the send succeeds. The draft's header differs from the send Message-ID, so the two can never be
  confused. **Discard** keeps a tombstone until the server copy is deleted.
- **Edited elsewhere** (`Outbox.reconcileServerDrafts`, run a few seconds after incoming
  sync changes). The draft's `version` (Gmail message id, Graph `changeKey`) is compared with
  versions this Mac produced:
  - Changed on the server, clean here and not open: the server version wins.
  - Changed on the server while edited or open here: both are kept. The server version
    becomes its own draft, and the local one is uploaded as a new server draft.
  - Deleted on the server, clean here: removed locally.
  - Deleted on the server while edited or open here: re-created on the server.

## OAuth configuration

Client IDs are configuration, never source. Both providers use public clients with
PKCE, so there is no client secret. `AuthConfiguration` reads these keys from
user defaults first, then `Info.plist`. The plist ships with them empty:

| Key | Notes |
| --- | --- |
| `CentralGoogleClientID` | A Google OAuth client of type *iOS* with bundle ID `studio.central.mac`, Gmail API enabled, scopes `gmail.modify` and `https://mail.google.com/` (IMAP IDLE). Redirect defaults to the reversed client ID (`com.googleusercontent.apps.…:/oauth2redirect`); override with `CentralGoogleRedirectURI`. |
| `CentralMicrosoftClientID` | An Entra ID public-client registration with redirect `msauth.studio.central.mac://auth` (override with `CentralMicrosoftRedirectURI`) and delegated `Mail.ReadWrite`, `Mail.Send`, `User.Read` and `offline_access`. |
| `CentralMicrosoftTenant` | `common` (default), `organizations`, `consumers` or a tenant ID. |

```sh
defaults write studio.central.mac CentralGoogleClientID 1234-abc.apps.googleusercontent.com
defaults write studio.central.mac CentralMicrosoftClientID 00000000-0000-0000-0000-000000000000
```

If a provider isn't configured, onboarding says so and explains how to set it up,
instead of opening a browser. See [`Packages/CentralAuth/README.md`](Packages/CentralAuth/README.md)
for console setup.

## Build and test

```sh
for p in Packages/*/ App; do (cd "$p" && swift build && swift test); done
(cd App && scripts/build-app.sh)                     # → App/build/Central.app
open App/build/Central.app --args -CentralMockData YES
```

Performance targets (brief section 4) have a benchmark, `App/scripts/bench.sh`, and
`os_signpost` instrumentation. Method and the latest results are in [PERFORMANCE.md](PERFORMANCE.md).

`App/Tests/CentralMailLiveTests` runs the real `GmailMailProvider` against a stateful
fake Gmail served by a `URLProtocol`. The data flows through `MailSyncCoordinator`,
`CentralStore` and `LiveMailboxDataSource`. The tests cover first sync, paging, search
and message bodies; archive → provider → undo → provider; and undo inside the grace
window (which never reaches the provider).

## What still needs live validation

Everything above is covered by tests against fakes. Nothing has run against a real
mailbox. Before calling the integration done, check by hand:

1. **Real OAuth sign-in** for Google and Microsoft with real client registrations.
   That covers consent, redirect handling in `ASWebAuthenticationSession`, refresh-token
   issuance (Google `access_type=offline`/`prompt=consent`, Microsoft `offline_access`),
   and refresh after expiry. Google test-mode grants for Gmail scopes expire after 7 days.
2. **Keychain in a properly signed build.** `build-app.sh` signs ad hoc, so Keychain
   item access across rebuilds and launches may prompt or fail until the app is
   signed with a stable identity.
3. **First sync against a large real mailbox.** Check inbox-first ordering, backfill
   time and memory, Gmail history expiry (`historyExpired` falls back to a fresh
   snapshot), Graph delta-token expiry, and throttling (`429`/`Retry-After`) behavior.
4. **Mutations on real data.** Check Gmail label/thread semantics (archive, trash,
   spam, star, read). For Outlook, check moves between well-known folders, archive
   folder availability, and flag ↔ star mapping on per-message bulk actions.
5. **Sending.** Check Gmail threading of replies (`threadId` + `In-Reply-To`/`References`),
   Outlook replies via `sendMail` (Graph may not thread them the way Outlook's own reply
   does), attachments over 3 MB through Graph upload sessions, and the
   "already sent?" verification after a crash mid-send on both providers.
6. **Re-authentication.** A revoked or expired grant (`invalid_grant`, or a 401 after a
   refresh) marks the account "Signed out" in the sidebar and shows one toast with a
   Reconnect action; queued changes wait and polling skips the account. Reconnect (toast,
   sidebar, account context menu, or Settings > Accounts) re-runs the browser sign-in with
   the address as `login_hint`, checks the profile is the same address, re-keys the
   credentials onto the existing account and resumes its queue, outbox and sync.
7. **Background behavior.** Check IMAP IDLE delivery latency (target 1–5 s) against real Gmail, IDLE
   renewal across a 30+ minute session, adaptive polling (20 s active, 3 min inactive, 2 min with IDLE),
   and sleep/wake and network changes (Wi-Fi ↔ Ethernet, VPN) on a real machine. Outlook has no push yet,
   so its new mail takes up to 20 s while the app is active.

Accounts: Settings > Accounts (⌘,) and the sidebar account context menu remove an account
after confirmation. `MailEnvironment.removeAccount` deletes its store rows (mail, folders,
FTS rows, attachments, sync cursors, send-as identities, contacts), cached files, queued
operations, outbox messages and their staged files, and its Keychain item (revoking the
grant when online); `CentralStore.localRowCounts(accountID:)` verifies nothing is left.
Gmail send-as aliases (`users.settings.sendAs`) are refreshed at sign-in and launch and offered
in the composer's From menu; Outlook offers its primary address. Each address has a
signature (Gmail's by default, editable in Settings) that the composer inserts and swaps when
the From changes. Recipient fields autocomplete from a contact index the store keeps as mail
arrives (FTS5 prefix lookup, ranked by how often and how recently you exchanged mail).

Snooze, Send later and snippets are local to this Mac. Snooze records live in the store
(`snooze` table, migration `v_snooze`); the provider only sees an archive on snooze and a move back
to the inbox (marked unread) on return, both through the operation queue. `SnoozeScheduler` arms one
timer for the soonest snooze and catches up at launch and on wake. Send later is an outbox message
with `scheduledSendAt`; it uses the same Message-ID idempotency as any send and goes out only while
Central is running, online and awake (or at the next launch/wake once due). Snippets are stored in
user defaults and managed in Settings.

Known gaps (not implemented in this integration): Outlook categories, Outlook
signatures from the server (Graph has no API for them; set one in Settings), and the
Developer menu, which only affects mock data.
