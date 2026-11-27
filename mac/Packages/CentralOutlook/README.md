# CentralOutlook

A dependency-free Microsoft Graph v1.0 mail provider for Central. Requires macOS 15+, the Swift 6.4 toolchain, and Swift 6 language mode with strict concurrency. Uses Foundation's async URLSession APIs and Apple Security for secure client-state generation. It does not own UI, a database, an operation queue, OAuth tokens, or a webhook server.

## Build and test

```sh
swift build --package-path mac/Packages/CentralOutlook
swift test --package-path mac/Packages/CentralOutlook
```

Tests run against an isolated URLProtocol mock server with JSON fixtures. They cover paging and conversations, folder hierarchy, bodies/inline content, mutations, batch partial failures, delta removals/resume/410 recovery, throttling, refresh/cancellation, upload chunking/resume, subscriptions/lifecycle/polling, and send reconciliation. No credentials are needed. Live Microsoft account/tenant tests remain an integration step; mock tests do not prove consent, tenant attachment limits, or webhook delivery.

## Entra ID registration and consent

1. In Microsoft Entra admin center, create an **App registration** for Central. Choose the supported account types deliberately: work/school only, or organizational directories plus personal Microsoft accounts. Use the corresponding tenant authority (`organizations`, `common`, or a tenant ID).
2. Add a **Mobile and desktop applications** platform and register the exact redirect URI used by the shared native auth package. A loopback HTTP redirect with an ephemeral local port is suitable for a public desktop client when configured consistently. Use the system browser/ASWebAuthenticationSession as supported by that redirect. Don't register a client secret in a shipped desktop app. Follow Entra's current public-client/redirect settings for the chosen flow; never use password grant.
3. Add Microsoft Graph **delegated** permissions `User.Read`, `Mail.ReadWrite`, and `Mail.Send`. Request `offline_access` during authorization to obtain refresh capability. These are the core scopes requested by this provider. Tenant policies can require administrator consent.
4. To call `categories()` (the master category catalog), also request delegated `MailboxSettings.Read`. Message category assignments work with `Mail.ReadWrite`; the catalog is a separate mailbox-settings permission. If users decline the extra scope, use category names from cached messages and skip the catalog call.
5. Request scopes for the appropriate Graph cloud. This provider defaults to `https://graph.microsoft.com/v1.0`; a matching HTTPS `baseURL` can be supplied for sovereign deployments. The auth authority and token audience must match. Sandbox the host app with outgoing network access and configure its Keychain entitlements.

### Minimal MSAL-free PKCE helper notes

Keep OAuth in `CentralAuth` and adapt it to this package's only credential interface:

```swift
struct OutlookTokens: AccessTokenProviding {
    let read: @Sendable (Bool) async throws -> String
    func accessToken(forceRefresh: Bool) async throws -> String {
        try await read(forceRefresh)
    }
}
```

The shared package can implement authorization-code + PKCE without MSAL using AuthenticationServices, CryptoKit, Security, and URLSession:

- Generate 32 random bytes with `SecRandomCopyBytes`; encode base64url without padding for a 43-character `code_verifier`. Compute `code_challenge = base64url(SHA256(verifier))` and use `code_challenge_method=S256`. Generate a separate unguessable `state`; validate it and the exact redirect before exchanging the code. Bind the verifier to the one pending sign-in; don't reuse it.
- Open `https://login.microsoftonline.com/{tenant}/oauth2/v2.0/authorize` with `client_id`, exact `redirect_uri`, `response_type=code`, delegated `scope`, `state`, and the PKCE fields. Percent-encode query values with URLComponents. Use a fresh nonce as well if requesting/validating an OIDC ID token.
- Exchange the code at the authority's `/oauth2/v2.0/token` using form encoding, `grant_type=authorization_code`, client ID, redirect, and verifier. Refresh with `grant_type=refresh_token`; atomically rotate refresh tokens in Keychain. No client secret. Validate HTTP errors and token response fields.
- Keep refresh tokens in Keychain under an account/tenant-scoped key. Serialize refresh in an actor, refresh before expiry, and return only access tokens through `AccessTokenProviding`. `forceRefresh: true` bypasses the cached access token. Map revoked consent, `invalid_grant`, and interaction-required responses to `ReauthenticationRequired`; transient connectivity errors stay transient errors. Graph 401 triggers one forced refresh, then a typed reauthentication error if still rejected.
- On disconnect cancel account tasks, revoke/remove credentials as appropriate, and remove account-local data. Never log tokens, upload URLs, message bodies, or relay secrets.

For base64url, use `Data.base64EncodedString()`, replacing `+` with `-`, `/` with `_`, and removing `=`. These are integration notes, not an alternate token store in this module. There is no dependency on the unmerged `CentralAuth` package.

## API surface

`GraphMailProvider` conforms to the provider-neutral `MailProvider: Sendable` boundary. DTOs are Codable/Sendable values and have no UI or store dependency. Graph terminology is preserved in the wire fields so an integration adapter can map them into Central's canonical models without losing information. Scope all caches, checkpoints, send records, and relay configuration by account. Provider IDs and conversation IDs are meaningful only within that account.

- `profile()` calls `/me` with a small `$select`.
- `folders(recursive:)` pages root and child folders, including hidden folders. `folder(_:)` resolves well-known names such as `.inbox`, `.drafts`, `.sentitems`, `.deleteditems`, and `.archive` regardless of localized display names. Refresh the hierarchy periodically because message deltas don't track folder creation/deletion.
- `categories()` pages `/me/outlook/masterCategories`.
- `messages(folderID:pageSize:continuation:)` returns a newest-first summary page using `$select/$top`. Defaults to Inbox/50; allowed page size is 1...1000. Follow returned `nextLink` values unchanged. `conversation(id:continuation:pageSize:)` pages mailbox-wide messages filtered by `conversationId`; `MailConversation.group` groups the loaded slice and sorts it by date. It isn't a claim to have loaded the entire thread.
- `message(id:format:)` fetches HTML/text `body`, `uniqueBody`, recipients and headers on demand. The renderer must sanitize HTML, disable scripts, and block remote resources by default. This networking package doesn't render HTML.
- `attachments(messageID:)` gets metadata with no `contentBytes`. `attachment(...,expandItem:)` loads a file's decoded bytes or a structured item attachment. `downloadAttachment(...,to:)` streams `$value` to a fresh caller-owned path (file bytes or an attached Outlook item's MIME). Reference/unknown attachment types may not support `$value` and Graph errors are surfaced. Don't gate attachment discovery on `hasAttachments`: inline-only messages report false. Resolve `cid:` sources through `MailAttachment.inlineAttachment(forCID:in:)`, then fetch the matching attachment lazily.
- `mutate(messageID:mutation:)` supports read/unread, flag status, category replacement, move, copy, explicit soft-delete into Deleted Items, permanent-delete, and restore to an original folder. `restoreFromDeletedItems` validates current membership first. The low-level `.restore(to:)` mutation, also available in batches, assumes the caller already validated it. Persist original folder IDs for undo/restore and fall back to Inbox if the original folder is gone. Keep returned IDs for copies/moves. Permanent deletion invokes Graph's `permanentDelete` action; Exchange retention policies can still preserve recoverable data.
- `batch(_:)` chunks at 20 requests and returns outcomes in caller order, including per-item Graph error/status/Retry-After. A successful outer HTTP 200 does not imply all mutations succeeded. Never replay an entire batch: enqueue only failed items, using Retry-After for throttled items. If a later chunk fails or has invalid result IDs, `BulkExecutionError` retains earlier `completedResults`, identifies the indeterminate chunk, and lists unattempted IDs. Commit the completed results and reconcile the indeterminate chunk before retrying anything. Nonidempotent POSTs and batches aren't automatically replayed after ambiguous failures; reconcile the affected objects first.
- `createDraft(_:correlationID:)`, `updateDraft`, `createResponseDraft(...kind:)` (`reply`, `replyAll`, `forward`), `addFileAttachment`, `addItemAttachment`, and `removeAttachment` support incremental composition. Save the returned draft ID locally before sending. Update response recipients/body through `updateDraft`, preserving any quoted content you intend to keep. Graph returns provider-prepared reply/forward content.
- `send(operationID:ledger:)` is the durable sending path. `sendMail(_:correlationID:)` exposes the Graph one-shot endpoint for an explicitly one-shot caller; its ambiguous failures throw `sendOutcomeUnknown` and must never be blindly retried. Prefer the persisted-draft path for Central's operation queue.

All Graph requests ask for `IdType="ImmutableId"`, including batch subrequests and subscriptions. Use the returned immutable IDs consistently. Tokens are sent only to the configured Graph origin/base path; foreign continuation links are rejected and redirects are disabled. Upload endpoints receive no bearer token. Graph errors expose status, code, message, request ID, and Retry-After; hosts should redact any user content before logging server messages.

## Large attachments

Files below 3,000,000 bytes use base64 JSON `addFileAttachment`. Files from that conservative 3 MB boundary through 150,000,000 bytes use `createUploadSession` and `uploadFile(at:session:onProgress:)`. Tenant message-size policies may impose lower limits. Large inline files can set `contentID` when creating the session.

The uploader reads a local file one chunk at a time, sequentially, with 3,276,800-byte (10 × 320 KiB) chunks below 4 MiB; only the final chunk can be smaller. It validates the server's next expected offset, expiry, final 201 acknowledgement, and local file length. Persist the session and file identity/hash securely after each progress callback. Upload URLs are temporary bearer-equivalent credentials. Keep the file unchanged until completion.

After cancellation or a network failure, call `uploadStatus` to learn the server's offset before `uploadFile` resumes. Do not create a second attachment automatically after an ambiguous final PUT: first reconcile the draft's attachment list/session. `cancelUpload` abandons a live session. Unsupported item/reference downloads and expired sessions return errors to the queue.

## Progressive sync and local persistence

Run `sync(folderID:"inbox", checkpoint:..., onEvent:...)` first in an account-owned background Task. The initial messages/delta request selects summary fields, requests `receivedDateTime desc`, and returns the newest Inbox page immediately through the callback. Commit/render that page so the mailbox becomes usable; older pages continue without blocking UI. Bodies and attachments remain lazy. Start other folders after Inbox's first visible page, with bounded concurrency in the host scheduler.

`SyncEvent.beginFullResync` starts a new generation for that folder. Do not wipe visible cached mail. For each `.page`:

1. Upsert `page.upserts` by immutable ID; merge only non-nil properties. Delta responses can contain partial patches, and empty arrays/false are meaningful values.
2. Apply `removedIDs` to **this folder's membership**, including moved-out mail. An `@removed` event does not prove the message was permanently deleted from the mailbox.
3. Persist the `SyncCheckpoint` in the same transaction as the changes. A nextLink resumes interrupted backfill. The final deltaLink is the starting point for the next incremental round. Store the full opaque URLs, not parsed tokens.
4. When `page.phase == .initial && page.isComplete`, sweep folder membership not seen in this generation. Persist generation bookkeeping across process exit. Keep unrelated folders/messages intact.

The callback is awaited, providing storage backpressure and a place to cancel after the first page. Progress exposes processed count and completion; Graph does not supply an exact total. A rejected callback stops the round without requesting another page. Reload the last durably committed checkpoint on retry. Only run one sync per account/folder at a time.

HTTP 410 and `syncStateNotFound`/invalid-token errors start a fresh full generation once. A repeated failure is returned, avoiding an endless loop. Never replay a stale initial snapshot over local optimistic mutations: the host queue/store must reconcile pending operations. This package deliberately has no database or operation queue implementation.

## Notifications, polling and wake recovery

Graph webhooks need a publicly reachable HTTPS endpoint. This package ships only the client: `createSubscription`, `renewSubscription`, `reauthorizeSubscription`, and `deleteSubscription`; `SubscriptionStore` for host persistence; and `NotificationRelayChannel` for a host-provided WebSocket/SSE relay. No backend is created. Without a relay, `MailRecoveryController` polls deltas (60 seconds by default). A relay provides lower latency, but neither webhook delivery nor 1–3 second arrival is guaranteed.

The relay must answer Graph's validation-token challenge as plain text within the service deadline, validate clientState and subscription/account mapping, and deliver hints over an authenticated account-specific channel. It should not store message bodies. `RelayConfiguration.randomClientState()` creates a secure secret; keep it stable with the persisted subscription and protect it at rest. Rich resource-data notifications are disabled.

`MailRecoveryController.run()` performs recovery at launch, runs polling even while the relay is connected, reconnects failed relay streams, and coalesces concurrent notifications into serial delta rounds. `receive(_:)` also accepts host callbacks and validates subscription ID + clientState before acting. `missed` triggers delta recovery, `reauthorizationRequired` reauthorizes/renews, and `subscriptionRemoved` recreates the subscription then syncs. Unknown lifecycle events are ignored.

Persist subscription ID and the server's returned expiry. New/renewed subscriptions request six days (below Graph's seven-day mail limit) and renew with an hour remaining. Renew/recreate failures are reported via `RecoveryEvent.failure`; polling still proceeds. The host must surface a typed reauthentication error from those events. Wire NSWorkspace wake and network restoration to `recoverAfterWake()`; never assume absence of relay events means the mailbox hasn't changed. Pass folder IDs in priority order (Inbox first); recreate the controller with a fresh folder list when the hierarchy changes. On disconnect cancel and await the run Task, then call `disconnect()` to remove the subscription and clear local account state.

## Sending without automatic duplicates

1. Choose a stable queue operation ID and correlation ID (e.g. UUID). Create a draft with that correlation ID; the provider sets `x-central-operation-id` **at creation**. Headers are read-only on updates. Reply/forward drafts should store their immutable draft ID and may omit correlationID because Graph controls their creation headers.
2. Persist the draft ID, correlation ID, and a `SendRecord(state:.ready)` before attempting send. Do this in the same durable transaction as enqueueing the send. Never overwrite/reuse an existing operation ID. `MemorySendLedger` is a test/reference adapter only; implement `SendLedger` with the real local store.
3. `send` validates the saved draft/header, atomically claims `.ready → .submitting` through the ledger, and POSTs `/messages/{persistedID}/send` once. A 202 means `.accepted`, not delivered. Definite 4xx rejections (except timeout) return to ready with the error/Retry-After for the queue to schedule. Cancellation after a claim conservatively leaves the operation uncertain.
4. A network failure/5xx/crash in submitting becomes uncertain. Later calls **only reconcile**, first by immutable ID (`isDraft == false`), then by scanning Sent Items since the operation time with `$select=internetMessageHeaders`. The scan compares the client header locally because Graph doesn't support filtering arbitrary internet headers. It is bounded to 20 pages by default; callers can run `findSentMessage` with a larger bound.
5. A matching sent copy becomes confirmed and its ID is persisted through the ledger transition. If no copy is found, stay uncertain. Eventual consistency, server processing and high-volume mailboxes make absence inconclusive. Never automatically reset an uncertain operation to ready or create a replacement draft/send. Keep the user's draft and show a reconciliation state; an intentional resend requires a new explicitly authorized operation.

Exactly-once delivery cannot be guaranteed by Graph: it has no transactional idempotency key for send. The ledger prevents automatic duplicate submission and trades an unresolved state for safety when the server outcome is unknown. Draft creation itself isn't idempotent; after an ambiguous create, search/reconcile Drafts by the header before making a replacement. Correlation headers are metadata, not an authorization secret.

## Retry and cancellation policy

Idempotent GET/PATCH/DELETE and upload PUT requests honor 429/503 Retry-After (seconds or HTTP-date), exponential backoff and jitter, with four retries by default. Retry-After is never shortened by the backoff cap. Task cancellation interrupts both URLSession and sleep. Nonidempotent create/move/copy/batch/send calls return definitive throttling metadata to the durable queue instead of automatically replaying a potentially accepted POST. No generic network-error retry is applied to mutations or sends.

## Microsoft references

- [Message and supported properties](https://learn.microsoft.com/en-us/graph/api/resources/message?view=graph-rest-1.0)
- [Immutable Outlook IDs and sent draft copies](https://learn.microsoft.com/en-us/graph/outlook-immutable-id)
- [Message delta and query restrictions](https://learn.microsoft.com/en-us/graph/api/message-delta?view=graph-rest-1.0)
- [Delta recovery](https://learn.microsoft.com/en-us/graph/delta-query-overview)
- [Large Outlook attachments](https://learn.microsoft.com/en-us/graph/outlook-large-attachments)
- [Change notifications and subscription lifetimes](https://learn.microsoft.com/en-us/graph/change-notifications-overview)
- [Lifecycle notifications](https://learn.microsoft.com/en-us/graph/change-notifications-lifecycle-events)
- [Throttling](https://learn.microsoft.com/en-us/graph/throttling)
- [Authorization code with PKCE](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)
