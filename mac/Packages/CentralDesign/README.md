# CentralDesign

Central's design system: tokens (colour, type, space, motion, icons) and the
small set of components every screen is built from. It depends only on SwiftUI
and AppKit. The app never uses a raw hex value, font size or duration, so the
whole product re-themes from this package.

## Direction: "the reading desk"

Central is for people who process a lot of mail and want to get through it
quickly and calmly. The interface should feel like a well-kept desk lit by a
single lamp. Most of it is quiet, cool paper and graphite. One warm light
shows where your attention is.

That idea drives three decisions:

1. **One accent, one meaning.** *Marigold* appears only where your attention is:
   the keyboard cursor bar, unread dots, the primary action, the selected token.
   It is never decoration. If something is marigold, the next keystroke acts on
   it. Failures use *brick*. Success uses *sage*, sparingly. Everything else is
   neutral.
2. **Three typographic voices, each with one job.**
   - **New York** (the system serif) is the display face. It names *where you are*
     (mailbox title) and *what you're reading* (the subject). Mail is
     correspondence, and a serif subject line makes the reader pane feel like a
     letter, not a ticket.
   - **SF Pro** carries the interface.
   - **SF Mono** is the instrument face: timestamps, counts, keycaps, search-token
     keys, the "draft saved" stamp. Tabular figures keep a column of times
     perfectly still as you fly through the list with `j`/`k`.
3. **The keyboard is visible.** Keycaps are a first-class component. The hint bar
   at the bottom of the window shows the 4–6 keys that matter *right now* and
   changes with focus and context: list, reader, sidebar, search, composer,
   bulk selection. Menus, the palette and toasts all show the same keycaps, so
   you learn shortcuts from what's on screen.

**Signature element:** the marigold cursor. It is a 3-pt bar plus a faint wash
on the row under the keyboard. It moves without delay, dims to a neutral
selection when its pane loses focus, and is the only warm-coloured thing in
the list.

We deliberately avoided the warm-cream editorial look, the black-with-neon look,
and generic system-blue. Neutrals are a *cool* graphite/paper family, and the
accent is a warm amber, so warm against cool carries the meaning.

## Tokens

### Colour (`Tokens/Palette.swift`)

Every colour is a `ToneValue` light/dark pair that resolves through a dynamic
`NSColor`, so AppKit, SwiftUI and the email CSS (`ToneValue.css(dark:)`) all
agree.

| Token | Light | Dark | Use |
| --- | --- | --- | --- |
| `canvas` | `#F6F7F9` | `#16181C` | Window, list pane |
| `sidebar` | `#ECEEF2` @72% | `#1A1D22` @78% | Tint over vibrancy |
| `surface` | `#FFFFFF` | `#1D2025` | Reader, the calmest surface |
| `raised` | `#FFFFFF` | `#252930` | Palette, composer, toasts |
| `sunken` | `#ECEEF1` | `#111316` | Fields, wells |
| `rule` / `ruleStrong` | `#E1E4E9` / `#CDD2D9` | `#2A2E35` / `#3A3F48` | Hairlines |
| `ink` / `inkSecondary` / `inkTertiary` | `#161A20` / `#565E6B` / `#878E99` | `#ECEEF2` / `#A2A9B4` / `#6D7480` | Text |
| `marigold` | `#E09600` | `#F4B020` | Attention: cursor, unread, primary |
| `marigoldInk` | `#8A5800` | `#F6C352` | Marigold as text (AA on canvas) |
| `marigoldWash` | marigold @12% | marigold @13% | Cursor row |
| `brick` | `#C23B36` | `#FF6E66` | Failure only |
| `sage` | `#2F7D66` | `#67C4A6` | Success, sparingly |
| `labelHues[8]` | cobalt, teal, mulberry, iris, moss, clay, harbour, pewter | lighter variants | Account and label identity |

Label hues are muted so they sit beside marigold without competing with it.
Account identity is a 7-pt dot, never a filled bar.

### Type (`Tokens/Typography.swift`)

| Token | Spec | Use |
| --- | --- | --- |
| `displayLarge` | New York 30 semibold | Subject in focused reading |
| `display` | New York 24 semibold | Reader subject |
| `place` | New York 19 semibold | Mailbox title, sheet titles |
| `wordmark` | New York 40 bold | Onboarding |
| `title` / `body*` / `callout*` / `caption*` | SF 14 / 13 / 12 / 11 | Interface |
| `mono`, `monoStrong` | SF Mono 11, tabular | Times, counts, stamps |
| `keycap` | SF Mono 10 medium | Keycaps |
| `readingCSSSize` | 14 px / 1.55 | Plain-text and simple HTML mail |

### Space, radius, metrics (`Tokens/Metrics.swift`)

A 4-pt grid (`Space.xxs` 2 … `Space.xxxl` 48). Corner radii are continuous:
`xs` 3 (keycaps), `s` 6 (rows, chips), `m` 8 (buttons, fields), `l` 12
(cards), `xl` 14 (floating layers). Rows are 58 pt in the list and 26 pt in
the sidebar. Body text in the reader is set to a 700-pt measure.

### Motion (`Tokens/Motion.swift`)

Motion confirms an action. It never holds one up. Durations are short
enough that the next keystroke lands mid-animation.

| Token | Use |
| --- | --- |
| `.snap` | Cursor, hover, press |
| `.quick` | Rows leaving, chips, toasts |
| `.settle` | Sidebar collapse, focused reading |
| `.present` | Palette and composer arriving |

`motion(_:value:)`, `withMotion(_:)` and the `.central…` transitions all
respect Reduce Motion: spatial movement becomes a short cross-fade.
`Motion.undoWindow` (6 s) and `Motion.undoSendWindow` (5 s) are defined here
so the toast countdown and the model can't disagree.

### Icons (`Tokens/Icons.swift`)

Each concept has one SF Symbol (archive, trash, star, reply …), drawn at one
optical size and weight through `Icon(_:)`. The menu, palette, toolbar and
sidebar all use the same glyph for the same action.

## Components

| Component | File | Notes |
| --- | --- | --- |
| `CentralButtonStyle` (`.central(.primary/.secondary/.quiet/.destructive, size:)`), `IconButton` | `Buttons.swift` | Icon buttons carry a VoiceOver label and a tooltip with their shortcut |
| `Keycap`, `KeyCombo` (chord or "then" sequence), `ShortcutHint` | `Keycaps.swift` | The keyboard vocabulary |
| `CursorRowBackground`, `NavigationRow`, `SectionLabel`, `RowState` | `Rows.swift` | Cursor bar + wash, idle selection, bulk selection, hover |
| `TokenChip`, `SuggestionChip`, `LabelPill`, `ProviderTag` | `Chips.swift` | Search tokens show the key in mono and the value in the UI face |
| `Toast` (+ countdown rule), `OperationBadge` (pending / queued / failed), `PendingGlyph`, `Banner`, `ProgressRule`, `EmptyState` | `Feedback.swift` | Every state an optimistic action can be in |
| `PaneDivider` (draggable, double-click to reset), `VisualEffectBackground`, `FocusRing`, `Avatar` | `Panes.swift` | Native resizing, vibrancy, visible keyboard focus |

## Accessibility

- Keyboard focus is always visible. The focused pane shows the marigold cursor.
  Other panes show a neutral selection. `FocusRing` draws a 2-pt ring on
  controls.
- All icon-only controls have labels. Rows combine their parts into one
  VoiceOver element ("Unread, starred, Alex Rivera, Q3 budget…, 7:49 PM").
- Text tokens meet WCAG AA on their surfaces in both appearances
  (`marigoldInk` exists because marigold itself is not AA as text on white).
- Reduce Motion is honoured everywhere through the motion tokens.

## Tests

`swift test` checks keycap naming, avatar initials and stable hues, that Reduce
Motion collapses animations to a short fade, and that `marigoldInk` meets AA
contrast in both appearances.
