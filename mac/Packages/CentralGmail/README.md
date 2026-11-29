# CentralGmail

Gmail REST provider, MIME parser, RFC 5322 composer, progressive/history sync, and push-hint coordination for macOS 15+. Builds with Swift 6.4 in strict Swift 6 language mode. The only package dependency is the sibling `CentralAuth`; transport uses URLSession and async/await.

## Google setup and scopes

Create a Google Cloud project, enable Gmail API, configure the OAuth consent screen/test users, and create a public native **Desktop app** OAuth client. Pass its client ID and registered redirect to CentralAuth; never embed a client secret. Register the custom URL scheme in the app's Info.plist and use an `ASWebAuthenticationSession` authorizer. The complete setup, plist keys, entitlements, and refresh behavior are described in [CentralAuth's README](../CentralAuth/README.md).

Use `https://www.googleapis.com/auth/gmail.modify` for all REST APIs here. This restricted scope covers body/attachment reads, mutation, drafts/send, history, and watch. Central also requests `https://mail.google.com/` (full Gmail access), because Gmail's IMAP server only accepts that scope and the IMAP IDLE push hints below sign in with it. Nothing here uses it for permanent deletion. Grants made before Central requested it don't include it; those accounts poll instead (see [IMAP IDLE push hints](#imap-idle-push-hints)). Read-only products can choose `gmail.readonly`; metadata-only permission cannot read full/raw bodies and restricts search. `gmail.send` alone cannot support sync or drafts. See [Google's scope table](https://developers.google.com/workspace/gmail/api/auth/scopes).

Restricted Gmail scopes require the relevant OAuth verification and Limited Use compliance before public distribution. A security assessment may be required when restricted data is transmitted to or stored on servers; review the actual data flow with Google's verification process. Keep mail content, OAuth tokens, and attachments on-device, and disclose all retention/use. A change-hint relay must not receive Gmail credentials or message bodies. These packages do not provide Google distribution approval.

## Read and mutate

```swift
import CentralAuth
import CentralGmail

let gmail = GmailClient(accountID: accountID, tokenProvider: auth)
let profile = try await gmail.profile() // Verify identity before binding the app account.
let labels = try await gmail.labels()
let page = try await gmail.listMessages(labelIDs: ["INBOX"], pageSize: 50)
if let item = page.items.first {
    let message = try await gmail.getMessage(id: item.id, format: .full)
    if let payload = message.payload {
        let parsed = try MIMEParser.parse(payload: payload)
        // Cache parsed.plainText and sanitized parsed.html; resolve attachments only on demand.
        _ = parsed
    }
    _ = try await gmail.modifyMessage(id: item.id, mutation: .read(true))
    _ = try await gmail.modifyMessage(id: item.id, mutation: .starred(true))
    _ = try await gmail.modifyMessage(id: item.id, mutation: .archive)
}
```

List results contain IDs/snippets, not complete messages. Messages support `.minimal`, `.metadata`, `.full`, `.raw`; threads support all except `.raw` (fetch each constituent message for raw). List pagination tokens are opaque. `includeSpamTrash: true` enables explicit browsing of those folders; complete sync always includes them. `attachment(messageID:attachmentID:)` returns decoded bytes without writing to disk. Treat filenames as display metadata; the app chooses safe cache paths.

`MIMEParser.parse(raw:)` decodes multipart boundaries, folded/RFC 2047 headers, base64, quoted-printable, IANA charsets, RFC 2231 filenames, inline Content-IDs, and binary attachments. `parse(payload:)` traverses Gmail's already-transfer-decoded JSON MIME tree and unwraps base64url once. `ParsedMail.remoteBodyParts` represents a large text body held behind an attachment ID; fetch its bytes and use `RemoteBodyPart.decode` rather than displaying it as a file. Parsing has nesting/part-count limits. HTML is untrusted: the reader must sanitize it, disable scripts, and block remote/tracking resources by default. No UI or HTML rendering is included here.

## Compose, drafts, and send reconciliation

```swift
let outgoing = OutgoingMail(
    from: try MailAddress(profile.emailAddress, displayName: "Sender"),
    to: [try MailAddress("recipient@example.com")],
    subject: "Re: Planning",
    plainText: "Here is the plan.",
    attachments: [.init(filename: "plan.pdf", mimeType: "application/pdf", data: pdfData)],
    inReplyTo: "<parent@example.com>",
    references: ["<root@example.com>", "<parent@example.com>"]
)
let wire = try MessageBuilder.build(outgoing)
// Persist outgoing.messageID, wire.data, thread ID, and the durable operation before any network send.
let draft = try await gmail.createDraft(wire, threadID: existingThreadID)
let result = try await gmail.sendDraft(id: draft.id, messageID: wire.messageID)
```

`MessageBuilder` emits CRLF wire data, Date/Message-ID, UTF-8 encoded headers, base64 bodies/attachments, alternative/related/mixed multipart trees, Unicode filenames, Bcc recipients, and reply headers. It rejects header injection and invalid mailboxes/media types. It accepts ASCII mailbox addresses with Unicode display names; use IDNA domains. Gmail threading requires compatible subject, `In-Reply-To`/`References`, and a matching `threadID` in the API request. The app must verify the selected sender is the account or an authorized send-as alias.

Gmail has **no idempotency key** for send. A Message-ID is a reconciliation identifier, not a Gmail deduplication guarantee. Never blindly retry sends:

1. Persist the exact built message and stable Message-ID in the operation queue before sending. Store draft IDs after create/update. Draft creation is also not automatically retried because an uncertain result can leave an extra draft.
2. `send` and `sendDraft` do not automatically retry 429/5xx/transport failures. An explicit 401 permits one token refresh and replay because the unauthorized attempt was rejected.
3. A timeout, cancellation during send, lost/malformed success response, or 5xx produces `GmailError.deliveryUncertain(messageID:status:)`. Pause that operation in an uncertain state, including after a process crash while sending. Preserve the draft and never enqueue a replacement automatically.
4. Reconcile by syncing the mailbox and querying `findSentMessage(messageID:)`. Finding a Sent copy confirms success. An empty result does **not** prove failure because indexing/delivery is eventual. For a draft send, also reconcile the original draft's existence; a missing draft alone does not prove delivery. Wait/reconcile and require an explicit user decision for a retry when the outcome remains unknown.

These contracts prevent automatic duplicate sends; an absolute exactly-once guarantee across ambiguous remote failures is not available from Gmail. The durable queue and user-facing uncertain state belong to the app/operation-queue package.

## Progressive and incremental sync

```swift
// Run in an app-owned task, off the main actor; cancellation propagates to requests.
try await gmail.sync(from: savedCursor) { event in
    try await localSink.receive(event, accountID: accountID)
}
```

`GmailMailProvider` adapts the client to CentralCore's provider-neutral `MailProvider` protocol (folders, `sync(from:receive:)` with `SyncBatch`/`SyncCursor`, mailbox actions, idempotent send); the app drives it through CentralSync and CentralStore. The lower-level `GmailSyncEngine`, Gmail DTOs and `GmailSyncSink` are independent of GRDB/FTS5 and any queue implementation; to integrate at that level instead, implement `GmailSyncSink` in the storage adapter. Serialize sync per account with `GmailSyncCoordinator` and namespace all IDs/cursors by account.

With no cursor, the engine captures a profile history baseline, emits `snapshotStarted`, fetches the newest Inbox page and full messages, and awaits an `.inbox` upsert event **before** requesting older mail. The app can display that durable batch immediately. It then pages through the full mailbox (including Trash/Spam) with bounded concurrent fetches and `.backfill` progress. The async event sink applies backpressure; the engine never buffers an entire mailbox. Already-seen inbox IDs may be upserted again during backfill.

Use snapshot-generation bookkeeping: retain the old cache while visiting remote IDs, and at `snapshotCompleted` remove only remote-owned records unseen in the completed generation. Preserve local drafts/outbox and queued optimistic operations. Apply later incremental events normally. A failed/cancelled partial snapshot must never trigger a sweep. Backfill page tokens are not persisted; an interrupted initial sync safely restarts its snapshot on the next run.

After the snapshot, the engine replays history from the **pre-snapshot** baseline to catch concurrent changes. With a cursor, it pages `users.history.list`, re-fetches changed messages for current label state, emits tombstones for deleted/404 messages, and only then emits a final checkpoint. A history-list 404 triggers `.historyExpired` and a new inbox-first snapshot. If the baseline itself expires during an extremely long snapshot, the run fails without advancing the cursor; schedule another snapshot. Progress totals are provider estimates, not a promise of exact counts.

Persist `.checkpoint` only after every prior event is durable. Upserts/deletes must be idempotent so interrupted history replay can repeat safely. Sink errors stop sync without advancing the cursor. Never replace a durable cursor with a watch response or push hint's history ID.

## IMAP IDLE push hints

`GmailIdleWatcher` (in `Sources/CentralGmail/IMAP/`, adapted from Postline; see `mac/THIRD_PARTY_NOTICES.md`) keeps one TLS connection per account to `imap.gmail.com:993`, signs in with SASL XOAUTH2 using the account's OAuth token, selects `INBOX` and sits in IDLE (RFC 2177). It never downloads mail over IMAP. Each untagged `EXISTS`/`EXPUNGE`/`RECENT`/`FETCH` becomes a debounced (400 ms) `onChange` hint, and the app runs its normal history sync. In practice new mail shows up 1–2 s after Gmail receives it.

```swift
let watcher = GmailIdleWatcher(
    accountID: accountID, emailAddress: profile.emailAddress, tokens: auth,
    onChange: { await coordinator.pushHint(accountID) },            // the existing sync path
    onStateChange: { state in await coordinator.setPushConnected(state.isWatching, for: accountID) })
await watcher.start()
await watcher.reconnectNow()   // network change / wake: drop the stale socket, reconnect now
await watcher.stop()
```

- **Renewal.** IDLE is re-issued every 9 minutes (Gmail drops idle connections at about 29). If the server doesn't finish IDLE within 30 s of `DONE`, the connection counts as dead and is replaced.
- **Drops.** Reconnects use exponential backoff with jitter (`IdleBackoff`: 2 s doubling to 120 s, up to 50 % randomized). The backoff resets after a good session, and each reconnect fires a catch-up hint. `NetworkIMAPTransport` also tears the socket down when its path stops being viable or a better path appears, so Wi-Fi/Ethernet/VPN changes reconnect promptly.
- **Tokens.** A refused `AUTHENTICATE` gets one forced token refresh and a retry. A second refusal sets the state to `.unavailable(.authenticationFailed)` (logged with Gmail's decoded error challenge) and the watcher stops until `start()` is called again, for example after re-authentication. A server that refuses IDLE gives `.unavailable(.idleUnsupported)`. In both cases the app keeps polling, and the user sees no error.
- **Testing.** The session runs over the `IMAPTransport` protocol, so the response parser (`IMAPResponse`), the XOAUTH2 exchange, IDLE renewal, dead-connection detection, backoff, debouncing and reconnects are all unit-tested against a scripted server (`Tests/CentralGmailTests/IMAPIdleTests.swift`). No network is involved.

Logs go to the unified log under subsystem `studio.central.mac`, category `gmail-idle`. Tokens and addresses are never logged.

## Push and recovery

Create a Pub/Sub topic in the same Google Cloud project as the OAuth client and grant `gmail-api-push@system.gserviceaccount.com` the Pub/Sub Publisher role on that topic. `watch(topicName:labelIDs:)` accepts the full `projects/<project>/topics/<topic>` name and returns history ID plus expiry; `stopWatch()` stops it. See [Gmail push configuration](https://developers.google.com/workspace/gmail/api/guides/push).

Implement `PushNotificationRelay.notifications(for:)` with an authenticated, account-authorized WebSocket/SSE channel that emits `MailPushNotification` hints. The protocol intentionally contains no backend, tokens, or mail bodies. Implement relay reconnection and stream termination/cancellation in that adapter. Gmail Pub/Sub data contains email address/history ID; the backend must authenticate Pub/Sub delivery and map it to the correct app account.

```swift
let coordinator = GmailSyncCoordinator(
    client: gmail, sink: localSink, pollingInterval: 60,
    topicName: configuredPubSubTopic,
    onError: { error in /* Surface offline/reauth state and record redacted diagnostics. */ }
)
let task = Task { try await coordinator.run(relay: relay) }
// From NSWorkspace.didWakeNotification or connectivity restoration:
try await coordinator.recoverAfterWake()
// On disconnect, cancel and await this task before removing local account state.
task.cancel()
```

The coordinator coalesces overlapping syncs, renews watches daily/before expiry, and always polls as a fallback even if the relay closes or fails. Omitting topic/relay gives backend-free polling. Wake/reconnect always replay from the stored cursor, so missed/duplicate notifications do not skip mail. Polling has no guaranteed 1–3 second delivery latency. The app gets timely delivery from the backend-free IMAP IDLE hints above, and the Pub/Sub relay path stays available as an alternative. `onError` reports failures without discarding the cursor.

Reads and idempotent mutations use bounded exponential backoff with jitter on 429/5xx and Gmail's 403 quota reasons, respecting numeric or HTTP-date `Retry-After`. Sends and draft creation opt out. A 401 refreshes once; a repeated rejection is a typed CentralAuth reauthentication error. URLSession and backoff sleeps respect task cancellation. Do not follow untrusted redirects in app-provided custom URLSession delegates or log Authorization headers/wire bodies.

## API surface

| API | Capability |
| --- | --- |
| `MailProvider`, `GmailClient` | Profile/labels, message/thread lists/gets, lazy attachments |
| `LabelMutation` | Read/unread, star/unstar, archive, arbitrary label changes |
| `modifyMessage`, `modifyThread`, `batchModify` | Idempotent label updates; batch maximum 1,000 IDs |
| `trashMessage` / `untrashMessage`, thread equivalents | Trash/restore without permanent deletion |
| `createDraft`, `updateDraft`, `getDraft`, `deleteDraft`, `sendDraft` | Draft lifecycle; preserve provider draft ID locally |
| `MessageBuilder`, `OutgoingMail`, `RFC5322Message`, `send` | RFC 5322 construction and explicit send outcome |
| `MIMEParser`, `ParsedMail`, `ParsedAttachment`, `RemoteBodyPart` | Decoded text, inline/files, remote body references |
| `GmailSyncEngine`, `MailSyncEvent`, `SyncCursor` | Inbox-first snapshot, paginated history, progress/checkpoints |
| `GmailSyncCoordinator`, `MailSyncSink`, `PushNotificationRelay` | Coalescing, watch renewal, push hints, polling, wake recovery |
| `GmailIdleWatcher`, `IMAPTransport`, `NetworkIMAPTransport`, `IMAPResponse`, `IdleBackoff` | IMAP IDLE push hints (XOAUTH2), renewal, jittered reconnect |
| `RetryPolicy`, `GmailError` | Injectable backoff and typed HTTP/history/delivery failures |

## Validation

```sh
cd mac/Packages/CentralGmail
swift build
swift test
```

Tests use a URLProtocol mock server and deterministic, anonymized JSON/MIME fixtures matching Gmail response schemas. They cover API wire shapes/formats, MIME charsets/transfers/inline/remote parts, RFC 5322 round trips and injection rejection, paginated history, 404 snapshot fallback and racing changes, durable checkpoints, account isolation, retries, 401 refresh, cancellation, uncertain sends, wake recovery, and relay-to-polling fallback. No real mailbox, OAuth client, Pub/Sub topic, or live network is required. Real OAuth consent, signed-app Keychain behavior, provider quota behavior, and relay end-to-end latency remain application-level checks.
