# Design direction: quiet by default

Central is a reading room with one point of light. The mail is the content.
Everything else, the folders, the buttons, the shortcut reminders, stays out of
the way until the moment it is needed, and then it is exactly where the hand
or eye already is. The marigold cursor is the only thing on screen that is
allowed to call for attention.

This document is the brief for the "less is more" pass (December 2026). It
builds on the token system from the first design pass (graphite neutrals, one
marigold accent, Geist type) and changes how much of it is on screen at once.

## What the best-designed apps do

| App | What they do | What Central takes from it |
| --- | --- | --- |
| Linear, 2026 refresh ([post](https://linear.app/now/behind-the-latest-design-refresh)) | Navigation is "a few notches dimmer" than content. Fewer separators; structure is "felt, not seen". Fewer and smaller icons. Colored icon backgrounds removed. | Dim the sidebar. Space instead of rules. Icons only where they help you find a place. |
| Linear, 2024 redesign ([post](https://linear.app/now/how-we-redesigned-the-linear-ui)) | Theme reduced to base, accent, contrast. Chrome color held back so the palette stays neutral. | Keep the palette to neutrals plus one accent. No new colors in this pass. |
| Things 3 ([study](https://blakecrosley.com/guides/design/things)) | "Simple is hard." Color only where it means something; almost the whole interface is neutral. Keyboard first. | Every colored pixel has to name a meaning: marigold = attention, label hue = which label, brick = failure. |
| Superhuman ([tour](https://help.superhuman.com/article/475-tour-of-the-app)) | Labels and folders are hidden until you need them. A command bar carries the long tail. | Accounts collapse to one row. Rare actions live in ⌘K, menus and one overflow button. |
| Mimestream / Apple Mail ([review](https://www.macstories.net/reviews/mimestream-the-perfect-email-app-for-gmail-users-on-the-mac/)) | Feels like the Mac: three panes, familiar placement, no web chrome. | Keep the native three-pane shape. Change density, not structure. |

The pattern across all of them: hierarchy comes from removing things, not from
adding emphasis. When everything is bold, nothing is.

## Principles

1. **One place per action.** An action appears once on screen. Triage
   (archive, trash, snooze, star) lives in the reader toolbar because you can
   triage at any moment. Responding (reply, reply all, forward) lives at the end
   of the thread because you respond after you have read. New message is a
   mailbox action, so it sits with the mailbox title.
2. **One signal per state.** Unread is a marigold dot and a darker sender
   name. It is not also bold subject, bold time and bold count.
3. **Navigation recedes.** Sidebar text is secondary ink until it is the place
   you are. Only the unified mailboxes carry icons; account folders are plain
   text under their account, and labels keep their color dot because the color
   identifies the label.
4. **Secondary things are one step away, never zero and never three.** Each
   account is a single row (its inbox, with its unread count). Its folders and
   labels open with the disclosure arrow. Rarely used mailboxes stay behind More.
5. **Hints when the context changes.** Shortcut hints appear when there is
   something new to learn: after a prefix key such as `g`, while searching,
   while several conversations are selected, while choosing a send time. In the
   everyday list and reader the keys are in the tooltips, the menus, ⌘K and `?`.
   People who want the permanent strip turn on View ▸ Always Show Shortcut Hints.
6. **Space, not lines.** No avatar circles in the reader; the sender's name is
   enough, and the message body lines up with it. Rules separate messages in a
   thread and nothing else in the reader.

## Tokens

Color is unchanged from the first pass. What changes is how often each one is
used.

| Name | Light | Dark | Used for |
| --- | --- | --- | --- |
| Canvas | `#F6F7F9` | `#16181C` | Window and list |
| Surface | `#FFFFFF` | `#1D2025` | Reader |
| Ink | `#161A20` | `#ECEEF2` | Content, the current place |
| Ink secondary | `#565E6B` | `#A2A9B4` | Navigation, read mail |
| Ink tertiary | `#878E99` | `#6D7480` | Times, counts, snippets |
| Marigold | `#E09600` | `#F4B020` | The cursor, unread, Send. Nothing else. |

Marigold is removed from: the star (now neutral ink, filled), the sync
progress rule (now ink), and active toolbar icons (now ink, filled).

Type keeps three faces, with narrower jobs:

- **Geist Serif**: where you are (mailbox title) and what you are reading (subject). Nowhere else.
- **Geist**: everything you read or click, including times and counts, set with tabular figures (`TypeScale.figure`).
- **Geist Mono**: syntax only. Keycaps, search tokens (`from:`), snippet triggers, code in mail.

## Layout

```
┌──────────────┬─────────────────────────┬──────────────────────────────────────┐
│ ● ● ●  ▢     │ Inbox               ✎   │              ▢  🗑  ⏱  ☆  ⋯          │
│              │ ⌕ Search all mail       │                                      │
│ ▭ Inbox   96 │                         │  Q3 budget: final numbers            │
│ ☆ Starred    │ ● Alex, me, Jonas  6:12 │  ● Clients                           │
│ ◷ Snoozed    │   Q3 budget  I folded…  │                                      │
│ ➤ Sent       │                         │  Maya Chen   Following up on…   8:15 │
│ ▤ Drafts     │   Claire, me       6:04 │  ──────────────────────────────────  │
│ ▣ Archive    │   Pier 9 site visit …   │  Alex Rivera  alex@…      6:12 PM    │
│              │                         │  to me                               │
│ › Fieldnote 47                         │  Hi Maya, …                          │
│ › Personal  21                         │                                      │
│ › Harbor     4                         │  ┌ Reply to Alex Rivera ──────────┐  │
│              │                         │  └────────────── Reply all  Forward  │
│ Syncing  19% │                         │                                      │
└──────────────┴─────────────────────────┴──────────────────────────────────────┘
```

Content is left-aligned on one edge per pane. The reader column stays at the
700pt measure.

## Signature

The marigold cursor stays the single memorable element: a 3pt bar and a faint
wash on the row your next keystroke will act on. This pass protects it by
taking marigold away from everything else, so it reads as the only light in
the room.

## Functional changes this direction requires

- Accounts are collapsed by default and their header row opens that account's
  inbox. The arrow opens the folders. (Was: every account fully expanded, header
  only toggled.)
- Scheduled appears in the unified list only while something is scheduled.
- Reply, Reply all and Forward leave the reader toolbar. The end of the thread
  gets a reply bar. Snooze joins the toolbar; mark unread and report spam move
  to a More menu.
- New message moves from the reader toolbar to the mailbox header.
- The hint strip is off by default and appears as a floating hint only in the
  contexts listed above, with a View menu setting to keep it on.

## Before and after

Mock-data snapshots of each scene, light and dark, are in
[`design-review/before`](design-review/before) and
[`design-review/after`](design-review/after). Regenerate with
`-CentralScene <name> -CentralSnapshot <path>` (see the [app README](../README.md#launch-options)).
