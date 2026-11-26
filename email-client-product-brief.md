# Native Mac Email Client
*Product & build brief for a coding agent*

## 1. Product vision
Build a beautiful, exceptionally fast, keyboard-first email client for macOS that makes managing Gmail and Outlook feel effortless. The ambition is Superhuman's speed and productivity, Arc's attention to interaction design, and Notion's visual simplicity, with the responsiveness and resource efficiency of a native Mac app.

Prioritize the quality of the Mac experience above cross-platform reuse. Windows, iOS and Android may follow, but must not constrain the initial product.

## 2. What users should be able to do
- **Connect and manage accounts:** Sign in securely to Gmail and Outlook, connect multiple accounts, switch between them, or use a unified inbox. Preserve provider-specific folders, labels and conversation behavior.
- **Receive email as it arrives:** New messages and mailbox changes should appear automatically within seconds under normal conditions, without manual refresh. Read state, archive and other changes should sync across devices. Recover silently from sleep, disconnection and missed events.
- **Read and manage mail:** Browse conversations, open messages, mark read/unread, star or flag, archive, move, delete, restore, and perform bulk actions. Show attachments and allow downloads on demand.
- **Write and respond:** Compose, reply, reply all, forward, attach files, save and resume drafts, and send from the intended account. Provide clear sending, queued and failure states; never silently lose a draft or duplicate a send.
- **Find anything:** Search by sender, recipient, subject, body, dates, attachments and account. Support combinations such as `from:alex has:attachment budget`, and search across cached historical email. Show results as the user types.
- **Work without a mouse:** Navigate messages and folders, search, compose, reply, archive, select multiple messages and undo supported actions using shortcuts. A searchable command palette (Cmd+K) should expose the same actions as menus and toolbars. Support contextual shortcut hints and customizable bindings.
- **Keep working offline:** Previously downloaded mail remains readable and searchable. Queue supported mailbox changes and outgoing mail, then reconcile on reconnection. Clearly distinguish pending and failed actions from completed ones.

## 3. Design direction
The app should feel calm, premium and purposeful, not like a web app inside a desktop shell. Use a custom, cohesive native design system rather than default controls everywhere.

- Three-pane layout: collapsible account/folder sidebar, compact conversation list, spacious reader. Allow focused reading and resizable panes.
- Strong typography, restrained color, deliberate spacing, subtle borders, consistent icons and high-quality light/dark appearances.
- Responsive hover, selection and focus states; subtle motion that never blocks an action. Support trackpad gestures, native window behavior, accessibility and keyboard navigation.
- Keep everyday actions discoverable, rarely used actions in contextual menus, and visual noise low. Avoid AI chat panels and unnecessary dashboards.
- Onboarding should get users into a usable inbox quickly while older mail continues syncing in the background. Show indexing progress without blocking the application.

## 4. Performance is a product feature
The UI must never wait for a network request to display cached content or acknowledge a local action. Use optimistic updates with durable operation queues, reconciliation and undo where supported.

| Experience | Initial engineering target |
|---|---|
| Cold launch with populated cache | Under 1 second |
| Open a cached typical email | Under 100 ms |
| First local search results (100k indexed emails) | Under 100 ms |
| Visible response to mailbox actions | Under 50 ms |
| Incoming mail, connected and awake | Typically 1–3 seconds end to end |
| Scrolling | Smooth at native refresh rate, up to 120 Hz |
| Idle memory, including supporting processes | Aim for under 150 MB |

These are proposed benchmark goals, not guarantees. Measure p50/p95 latency, memory and frame pacing on realistic mailboxes and both older and newer Macs. Provider delivery delays and unusually large messages may exceed targets. Never trade reliability or correctness for speed.

## 5. Intelligent search and productivity
Ordinary search must be fast, private and fully usable without AI. Use local keyword retrieval and deterministic metadata filters first. Add local semantic embeddings to retrieve messages that match meaning rather than exact wording. Evaluate Jev as an optional reranker of a small candidate set, not a replacement for the search index. Return initial results immediately; refine relevance without disruptive reordering while a user is interacting with results.

Examples: “the email offering me a cheaper internet plan” or “recruiters I haven't replied to.” Determine reply status from conversation data, not model guesses. Later, the same decision layer may power priority inboxes, smart categories, action detection, follow-up reminders and notification filtering. AI should feel invisible; no AI dependency for core mail tasks.

Keep cloud inference opt-in and off by default. Verify provider data-use policies, consent and retention requirements before transmitting any mail content. Benchmark Jev's relevance, latency and cost against local alternatives before enabling it.

## 6. Technical direction and delivery
- **Native Mac:** Swift 6, SwiftUI for most interface elements and AppKit where profiling or native behavior warrants it; WebKit for safely rendering email HTML; native rich-text composition.
- **Local-first:** SQLite + GRDB + FTS5, incremental indexing and lazy attachment caching. Use Swift concurrency and keep database/network work away from the UI thread. Isolate sync, storage, search, commands and provider integrations into testable modules.
- **Near-real-time sync:** Gmail API watch / Pub/Sub and history queries; Microsoft Graph change notifications and folder delta queries. Prefer a small webhook/WebSocket relay that does not store message bodies, with subscription renewal and recovery sync. Evaluate IMAP IDLE if a backend-free approach becomes a priority.
- **Security:** OAuth with PKCE where supported, Keychain for credentials, sanitized HTML with scripts disabled and remote tracking resources blocked by default. Protect local mail and isolate account data; remove local account data on disconnect. Validate OAuth and security assessment requirements before public distribution.

**Build order:** Establish the design system, Gmail login and progressive local sync, inbox and reader. Add real-time delivery, search, composer, commands and undo; then Outlook and the unified inbox. Validate the complete core experience for both providers before calling the MVP ready. Add snooze, scheduled sending, snippets, split inboxes and intelligent features once core reliability and speed are proven. Offline scheduled sending requires a provider or backend capability.

**Definition of success:** A user can replace their existing desktop email client for daily Gmail and Outlook work and immediately notice faster navigation, more timely incoming mail, easier search and less visual clutter. Test the full workflow on both providers, including offline/reconnect, missed events, expired credentials, conflicting changes, large mailboxes and send failures. Do not add cross-platform abstractions or introduce Rust unless a measured need justifies it.
