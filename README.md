# Central

A fast, local-first, keyboard-first mail client for macOS. Central works with Gmail and Outlook,
keeps everything in a local SQLite store, and applies every action instantly while syncing in the
background.

![Central inbox](mac/App/docs/screenshots/inbox-light.png)

## Features

- **Gmail and Outlook**, several accounts at once, with a unified inbox and each provider's own
  folders and labels.
- **Local-first and fast.** Lists, message bodies and search come from a local SQLite store
  (GRDB + FTS5). Archive, star, delete and the rest show up at once and reach the provider through
  a durable queue with retry, conflict handling and undo.
- **New mail in seconds.** Gmail uses IMAP IDLE push hints plus history sync. Outlook uses Microsoft
  Graph delta queries with adaptive polling.
- **Keyboard first.** Single-key commands (`J`/`K`, `E`, `R`, `S`, `/`), a `⌘K` command palette and
  shortcut hints that appear when there is something new to learn.
- **Search** with operators such as `from:alex has:attachment budget`, plus on-device semantic search
  ("recruiters I haven't replied to") that never sends mail anywhere.
- **Composer** with local-first drafts synced to the provider, idempotent sending, undo send,
  send later, snooze, send-as aliases, signatures and snippets.
- **Works offline.** Cached mail stays readable and searchable, and changes queue until you're back
  online.
- **Private by default.** OAuth with PKCE and no client secret, tokens in the Keychain, sanitized HTML
  with scripts off and remote images blocked by default. There's no server of ours in between: the app
  talks straight to Google and Microsoft.

## Status

Central is an early, personal project (version 0.1). It works with real Gmail and Outlook accounts, but
expect rough edges. There are no signed or notarized builds yet, so you build it yourself.

## Requirements

- macOS 15 (Sequoia) or later
- Xcode 16 or later (Swift 6 toolchain); the command line tools are enough
- For real accounts: your own Google Cloud and/or Microsoft Entra app registration (see below)

## Quick start (demo data, no accounts)

```sh
git clone https://github.com/vishnu597/central.git
cd central/mac/App
scripts/build-app.sh                  # builds and signs App/build/Central.app
open build/Central.app --args -CentralMockData YES
```

`-CentralMockData YES` runs the full UI against a built-in mock mailbox, which is the fastest way to
look around. To open a prepared screen, use `-CentralScene <name>` (for example `palette`,
`composer`, `search`, `offline`). [`mac/App/README.md`](mac/App/README.md) lists every launch option.

## Connecting real accounts

No OAuth credentials ship with this repository. To sign in to real mail you register your own
public client with Google and/or Microsoft and give Central its client ID. Both use PKCE, so there is
no client secret to keep.

### Gmail

1. In the [Google Cloud console](https://console.cloud.google.com/), create a project and enable the
   **Gmail API**.
2. Under **Google Auth Platform**, set up branding and the audience. While the app is in *Testing*,
   add the Google accounts you'll sign in with as test users. Under data access, add the scopes
   `https://www.googleapis.com/auth/gmail.modify` and `https://mail.google.com/` (the second is needed
   for IMAP IDLE push).
3. Create an OAuth client of type **iOS** with bundle ID `studio.central.mac`. Central uses the reversed
   client ID as its redirect (`com.googleusercontent.apps.<id>:/oauth2redirect`).
4. Give Central the client ID:

   ```sh
   defaults write studio.central.mac CentralGoogleClientID <your-id>.apps.googleusercontent.com
   ```

Google test-mode grants for Gmail scopes expire after 7 days. Central will ask you to reconnect when
that happens.

### Outlook / Microsoft 365

1. In the [Microsoft Entra admin center](https://entra.microsoft.com/), register an application.
   Pick the account types you want (personal, work/school, or both).
2. Add a **Mobile and desktop applications** platform with the redirect URI
   `msauth.studio.central.mac://auth`.
3. Add the delegated Microsoft Graph permissions `Mail.ReadWrite`, `Mail.Send`, `User.Read` and
   `offline_access`.
4. Give Central the client ID (and optionally the tenant: `common` by default, or `organizations`,
   `consumers` or a tenant ID):

   ```sh
   defaults write studio.central.mac CentralMicrosoftClientID 00000000-0000-0000-0000-000000000000
   defaults write studio.central.mac CentralMicrosoftTenant common
   ```

You can also put these keys in `mac/App/Resources/Info.plist` for your own builds (please don't commit
them) or pass them as launch arguments, for example `--args -CentralGoogleClientID …`. Then launch
Central without `-CentralMockData` and add an account from onboarding or **File ▸ Add account…**.
[`mac/README.md`](mac/README.md#oauth-configuration) has every option, including custom redirect URIs.

### Code signing

`build-app.sh` signs ad hoc by default, so macOS may ask for Keychain access after each rebuild. To
keep your sign-ins across rebuilds, sign with a stable local identity:

```sh
security find-identity -v -p codesigning           # pick an "Apple Development: …" identity
CENTRAL_SIGN_IDENTITY="Apple Development: …" scripts/build-app.sh
```

### Where data lives

Mail, search indexes and the sync queue are stored under `~/Library/Application Support/Central`
(change it with `-CentralDataDirectory /path`). OAuth tokens are in the Keychain. Removing an account
in **Settings ▸ Accounts** deletes its local data and Keychain item.

## Architecture

Central is a set of Swift packages composed by a SwiftUI app:

| Package | Role |
| --- | --- |
| [`CentralCore`](mac/Packages/CentralCore) | Provider-neutral domain types and the `MailProvider` protocol. No dependencies. |
| [`CentralAuth`](mac/Packages/CentralAuth) | OAuth 2.0 + PKCE for native clients, browser sign-in, Keychain storage. |
| [`CentralGmail`](mac/Packages/CentralGmail) | Gmail REST client, MIME parsing and building, history sync, IMAP IDLE push hints. |
| [`CentralOutlook`](mac/Packages/CentralOutlook) | Microsoft Graph client, per-folder delta sync, mutations and sending. |
| [`CentralStore`](mac/Packages/CentralStore) | GRDB/SQLite store, FTS5 search, on-device semantic index, contacts. |
| [`CentralSync`](mac/Packages/CentralSync) | Optimistic operation queue, outbox, undo, connectivity handling, provider routing. |
| [`CentralDesign`](mac/Packages/CentralDesign) | Design tokens and shared SwiftUI components. |
| [`mac/App`](mac/App) | UI models, the live composition layer (`CentralMailLive`) and the SwiftUI app. |

The store and sync engine never see Gmail or Graph types; each provider adapts to `MailProvider`.
[`mac/README.md`](mac/README.md) explains how the pieces fit at runtime, and each package has its own
README. [`email-client-product-brief.md`](email-client-product-brief.md) is the original product brief,
and [`mac/PERFORMANCE.md`](mac/PERFORMANCE.md) covers the performance targets and benchmark.

## Build and test

Every package builds and tests on its own:

```sh
cd mac
for p in Packages/*/ App; do (cd "$p" && swift build && swift test); done
```

Tests run against fakes (a stateful fake Gmail server, mocked Graph responses), so they need no
accounts or network. `mac/App/scripts/bench.sh` runs the performance benchmark against a synthetic
100,000-message store.

## Contributing

Issues and pull requests are welcome.

- Keep changes focused, and add or update tests in the package you touch.
- Run `swift build && swift test` for the packages you changed before opening a PR.
- **Never commit credentials or real mail.** Client IDs belong in `defaults` or a local, uncommitted
  plist, and screenshots or fixtures should use the mock data (`-CentralMockData YES`,
  `-CentralSnapshot`), not a real inbox.
- For a security problem, please open a private security advisory on GitHub instead of a public issue.

## License

[MIT](LICENSE). The bundled Geist fonts are under the SIL Open Font License; see
[`mac/THIRD_PARTY_NOTICES.md`](mac/THIRD_PARTY_NOTICES.md).
