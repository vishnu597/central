# Central for Mac: the app

The SwiftUI front end for Central: a three-pane, keyboard-first mail client for
Gmail and Outlook. By default it runs on the real stack (CentralStore, CentralSync,
CentralGmail/CentralOutlook, CentralAuth), composed in `CentralMailLive`. An in-memory
mock data source sits behind the same `MailboxDataSource` protocol for demos, snapshot
scenes and UI tests (`-CentralMockData YES`). See [`../README.md`](../README.md) for how
the packages fit together and what still needs live validation.

```
mac/App
├── Package.swift            SwiftPM: Central (executable), CentralMail (models + data seam),
│                            CentralMailLive (composition of the real packages)
├── Sources/CentralMail      Models, SearchQuery parser, MailboxDataSource protocol, Mock/
├── Sources/CentralMailLive  MailEnvironment, LiveMailboxDataSource, MailSyncCoordinator,
│                            AuthConfiguration, LiveLaunch (+ deferred data source, sign-in)
├── Sources/Central          The app
│   ├── CentralApp.swift     Scene, window, menu bar (mirrors the command table)
│   ├── State/               AppModel, Commands, KeyRouter, PaletteModel, ComposerModel
│   ├── Views/               Sidebar, ConversationList, Reader (+ MessageWebView), Composer,
│   │                        CommandPalette, SearchField, HintBar/Shortcuts, Onboarding
│   └── Support/             Formatting, demo scenes, window snapshots
├── Resources/Info.plist
└── scripts/                 build-app.sh, bench.sh
```

Design tokens and shared components live in
[`../Packages/CentralDesign`](../Packages/CentralDesign/README.md).

## Build and run

Requires Swift 6.x (tested with Swift 6.4 / Xcode 27) on macOS 15 or later.

```sh
cd mac/App
scripts/build-app.sh                 # release build → build/Central.app
scripts/build-app.sh debug --open    # debug build, then launch it
swift run Central                    # run the bare executable (no bundle/icon)
swift test                           # CentralMail tests + CentralMailLive integration tests
(cd ../Packages/CentralDesign && swift test)
```

`build-app.sh` builds the SwiftPM product, puts it in a `.app` bundle with
`Info.plist` and a generated icon, and signs it ad hoc. You can also open
`Package.swift` in Xcode.

## Launch options

All of these are ordinary `UserDefaults` keys, so you can pass them as arguments
(`open build/Central.app --args -Key value`) or set them with `defaults write`.

| Key | Effect |
| --- | --- |
| `-CentralMockData YES` | Use the in-memory mock instead of real accounts. Implied by `-CentralScene` and `-CentralSnapshot`. |
| `-CentralMockConversations 20000` | Size of the mock corpus (default 6,000). |
| `-CentralDataDirectory /path` | Where the live store lives (default `~/Library/Application Support/Central`). |
| `-CentralGoogleClientID …`, `-CentralMicrosoftClientID …` | OAuth public-client IDs for sign-in; see [`../README.md`](../README.md#oauth-configuration). |
| `-CentralAppearance light\|dark\|system` | Force an appearance. You can also use View ▸ Appearance. |
| `-CentralOnboarded NO` | Show first-run onboarding again. |
| `-CentralAlwaysShowHints YES` | Keep the shortcut-hint strip at the bottom of the window. Off by default: hints float in only after a prefix key, while searching, while several conversations are selected and while picking a send time. Also View ▸ Always Show Shortcut Hints. |
| `-CentralScene <name>` | Open in a prepared state: `palette`, `composer`, `search`, `offline`, `focus`, `newsletter`, `bulk`, `undo`, `failure`, `shortcuts`, `onboarding`, `sidebar`, `nosidebar`, `outlook`. |
| `-CentralSnapshot /path/out.png` | Render the window to a PNG and quit (add `-CentralSnapshotDelay 4` for slower scenes). This draws the view tree directly, so it works without screen-recording permission and while the screen is locked. |

The **Developer** menu (mock data only) can go offline, fail the next action,
fail the next send, and deliver new mail, so you can test every
pending, queued and failed state by hand.

## Keyboard

Single-key shortcuts work whenever no text field has focus. Menus show each one
in the item title, and `?` opens the full sheet.

| Key | Action | Key | Action |
| --- | --- | --- | --- |
| `j` / `k` | Next / previous conversation | `e` | Archive |
| `↩` / `o` | Open in focused reading | `#` | Move to trash |
| `esc` | Back / clear / close | `!` | Report spam |
| `/` | Search (`from:` `to:` `subject:` `has:attachment` `is:unread` `before:` `after:` `in:` `label:` `account:`) | `s` | Star |
| `⌘K` | Command palette | `u` | Mark as read / unread |
| `c` | New message | `x` | Select (bulk) |
| `r` / `a` / `f` | Reply / reply all / forward | `* a` / `* n` | Select all / none |
| `g i` `g s` `g t` `g d` `g a` | Inbox / Starred / Sent / Drafts / Archive | `z` | Undo |
| `⇧I` | Load remote images | `⌥⌘↩` | Focused reading |
| `⇥` / `⇧⇥` | Next / previous pane | `⌃⌘S` | Show or hide sidebar |
| `⌘↩` | Send (composer) | `⇧⌘A` | Attach file (composer) |

Menu items also carry conventional modifier shortcuts (`⌘N`, `⌘R`, `⇧⌘R`,
`⇧⌘F`, `⌃⌘A`, `⌘⌫`, `⌘1`…`⌘5`, and so on), so they work while you type in a field.

Every action exists in three places that share one `Command` table
(`State/Commands.swift`): the menu bar, the command palette, and the key
router. Adding a command there adds it everywhere.

## Architecture notes

- **`MailboxDataSource`** (`Sources/CentralMail/MailboxDataSource.swift`) is the
  boundary. Reads come from the local store and never wait on the network.
  `enqueue` commits locally and reports progress through `events()`. The mock
  (`MockMailboxDataSource`, an actor) simulates latency, offline mode, failures,
  outbox states, attachment downloads and background "syncing older mail"
  progress. The real CentralStore/CentralSync packages slot in here.
- **`AppModel`** is `@MainActor @Observable` and only ever *awaits* the data
  source, so storage and search work stays off the main thread. Actions are
  optimistic: the row leaves the list immediately, a badge shows pending,
  queued (offline) or failed, and a toast offers undo for 6 s. A failed action
  rolls back, replaces the undo toast with a retry toast, and marks the row.
- **Sending** goes through an undo-send window (5 s), then the outbox:
  sending → sent, or queued (offline), or failed with a retry. Retries reuse the
  same `DraftID`, so they can't send the same message twice.
- **Reader**: message HTML renders in a `WKWebView` with JavaScript turned off,
  a non-persistent data store, a strict CSP, and a compiled content-rule list
  that blocks every remote load until you choose **Load images**. Links open in
  the default browser. Plain mail gets Central's own typography and follows the
  appearance. Designed newsletters keep their own light canvas, set on a card.
- **The list** is a `List` (backed by `NSTableView`) with fixed-height rows, so
  scrolling stays smooth with 6,000+ mock conversations. Pass
  `-CentralMockConversations 50000` to stress it.

## Known gaps / next steps

- `conversations(in:)` returns a whole mailbox. With the real store, the list
  should page by window, using the same `ConversationSummary` rows.
- Contact autocomplete in the composer, snooze, and per-account signatures
  are not built yet.
- OAuth in onboarding is simulated. The real PKCE flow belongs to CentralAuth.
