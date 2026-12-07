import CentralDesign
import CentralMail
import SwiftUI

/// Shortcut hints for the moment you're in.
///
/// By default they appear only when the context changes and there's something
/// new to learn: after a prefix key such as `g`, while searching, while several
/// conversations are selected, while picking a send time. Then they float at
/// the bottom of the window and leave when the moment does. In the everyday list
/// and reader the keys live in tooltips, the menus, ⌘K and `?`.
///
/// With View ▸ Always Show Shortcut Hints, they become a permanent strip that
/// also carries background status.
struct HintBar: View {
    @Environment(AppModel.self) private var model
    /// Draw as a floating capsule rather than the full-width strip.
    var floating = false

    static let alwaysShowKey = "CentralAlwaysShowHints"

    /// Contexts worth interrupting the quiet for.
    static func hasTransientHints(_ model: AppModel) -> Bool {
        model.pendingPrefix != nil || model.schedulePicker != nil || model.searchFocused || !model.bulk.isEmpty
    }

    var body: some View {
        if floating {
            hintRow
                .padding(.horizontal, Space.m)
                .frame(height: Metrics.hintBarHeight)
                .raisedSurface(radius: Radius.xl)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Shortcuts for this context")
        } else {
            HStack(spacing: Space.l) {
                hintRow
                Spacer(minLength: Space.s)
                status
            }
            .padding(.horizontal, Space.l)
            .frame(height: Metrics.hintBarHeight)
            .background(Palette.canvas)
            .topRule()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Shortcuts for this context")
        }
    }

    private var hintRow: some View {
        HStack(spacing: Space.l) {
            ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                ShortcutHint(hint.0, keys: hint.1, style: hint.2)
            }
        }
        .id(contextKey)
        .transition(.opacity)
        .motion(.snap, value: contextKey)
    }

    private var contextKey: String {
        if let prefix = model.pendingPrefix { return "prefix-\(prefix.serialized)" }
        if model.schedulePicker != nil { return "picker" }
        if model.composer != nil { return "composer" }
        if model.paletteVisible { return "palette" }
        if model.searchFocused { return "search" }
        if !model.bulk.isEmpty { return "bulk" }
        if model.focusMode { return "focus" }
        return "pane-\(model.focusedPane.rawValue)"
    }

    private typealias Hint = (String, [String], KeyCombo.Style)

    /// A command's hint with its current binding; nil when it's unbound.
    private func hint(_ label: String, _ command: Command) -> Hint? {
        guard let b = model.shortcuts.display(command) else { return nil }
        return (label, b.tokens, b.comboStyle)
    }

    private var hints: [Hint] {
        if let prefix = model.pendingPrefix {
            let next = model.shortcuts.resolver.continuations(after: prefix).compactMap { entry -> Hint? in
                guard let command = Command(rawValue: entry.commandID) else { return nil }
                return (Self.short(command.title), entry.stroke.tokens, .chord)
            }
            // "Go to  I Inbox  S Starred …" reads better with a lead-in.
            let goes = next.count > 0 && model.shortcuts.resolver.continuations(after: prefix)
                .allSatisfy { Command(rawValue: $0.commandID)?.title.hasPrefix("Go to ") == true }
            return goes ? [("Go to", [], .chord)] + next : next
        }
        if model.schedulePicker != nil {
            return [("Choose", ["return"], .chord), ("Pick", ["1"], .chord), ("Close", ["esc"], .chord)]
        }
        if model.isScheduledScope && model.focusedPane != .sidebar && model.composer == nil {
            return [("Next", ["j"], .chord), ("Edit", ["return"], .chord), ("Cancel send", ["#"], .chord), ("Commands", ["cmd", "k"], .chord)]
        }
        if model.composer != nil {
            return [("Send", ["cmd", "return"], .chord), ("Send later", ["shift", "cmd", "return"], .chord),
                    ("Snippet", ["cmd", "j"], .chord), ("Attach", ["shift", "cmd", "a"], .chord), ("Close and keep draft", ["esc"], .chord)]
        }
        if model.paletteVisible {
            return [("Move", ["up", "down"], .chord), ("Run", ["return"], .chord), ("Close", ["esc"], .chord)]
        }
        if model.searchFocused {
            return [("Results", ["return"], .chord), ("Remove filter", ["delete"], .chord), ("Clear", ["esc"], .chord)]
        }
        if !model.bulk.isEmpty {
            return [hint("Archive", .archive), hint("Trash", .trash), hint("Star", .toggleStar),
                    hint("Select", .toggleSelect), hint("Clear", .clearSelection)].compactMap { $0 }
        }
        if model.focusMode {
            return [hint("Next", .next), hint("Previous", .previous), hint("Reply", .reply),
                    hint("Archive", .archive), hint("Back to list", .back)].compactMap { $0 }
        }
        switch model.focusedPane {
        case .sidebar:
            return [hint("Down", .next), hint("Up", .previous), ("Open list", ["return"], .chord),
                    hint("Next pane", .focusNextPane)].compactMap { $0 }
        case .list, .reader:
            // The few keys that cover most of a session; everything else is one ? away.
            var h: [Hint?] = [hint("Next", .next), hint("Archive", .archive), hint("Reply", .reply), hint("Search", .search)]
            if model.canPerform(.loadImages) { h.insert(hint("Load images", .loadImages), at: 2) }
            if !model.undoStack.isEmpty { h.append(hint("Undo", .undo)) }
            h.append(hint("Commands", .palette))
            return h.compactMap { $0 }
        }
    }

    /// "Go to Inbox" → "Inbox" after the `g` lead-in.
    private static func short(_ title: String) -> String {
        title.hasPrefix("Go to ") ? String(title.dropFirst(6)) : title
    }

    /// Background work, only when the sidebar (which shows it in full) is hidden.
    /// Offline has its own banner, and being up to date needs no announcement.
    @ViewBuilder private var status: some View {
        if !model.sidebarVisible || model.focusMode {
            HStack(spacing: 6) {
                if let sync = model.syncOverall {
                    PendingGlyph(size: 9)
                    Text("Syncing older mail · \(Int(sync.fraction * 100))%")
                        .font(TypeScale.figure).foregroundStyle(Palette.inkTertiary)
                } else if let index = model.searchIndexing {
                    PendingGlyph(size: 9)
                    Text("Indexing for search · \(Int(index.fraction * 100))%")
                        .font(TypeScale.figure).foregroundStyle(Palette.inkTertiary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct ToastStack: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: Space.s) {
            ForEach(model.toasts) { toast in
                Toast(toast.message, detail: toast.detail, tone: toast.tone, action: toast.action,
                      countdown: toast.countdown, startedAt: toast.startedAt,
                      onDismiss: { model.dismissToast(id: toast.id) })
                    .frame(maxWidth: 480)
                    .fixedSize(horizontal: true, vertical: false)
                    .transition(.central(edge: .bottom, reduceMotion: reduceMotion))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// `?` — every shortcut, grouped the way the menus are.
struct ShortcutsOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Palette.scrim
                .contentShape(.rect)
                .onTapGesture { model.shortcutsVisible = false }
            VStack(alignment: .leading, spacing: Space.l) {
                HStack {
                    Text("Keyboard shortcuts").font(TypeScale.place).foregroundStyle(Palette.ink)
                    Spacer()
                    HStack(spacing: 5) {
                        Text("Customize in Settings").font(TypeScale.caption).foregroundStyle(Palette.inkTertiary)
                        KeyCombo(["cmd", ","])
                    }
                    IconButton(.close, label: "Close", shortcut: ["esc"]) { model.shortcutsVisible = false }
                }
                HStack(alignment: .top, spacing: Space.xxl) {
                    ForEach(columns, id: \.self) { column in
                        VStack(alignment: .leading, spacing: Space.l) {
                            ForEach(column, id: \.self) { group in
                                VStack(alignment: .leading, spacing: Space.s) {
                                    Text(group.rawValue).font(TypeScale.captionStrong).foregroundStyle(Palette.inkTertiary)
                                    ForEach(Command.allCases.filter { $0.group == group && model.shortcuts.display($0) != nil }) { c in
                                        HStack {
                                            Text(c.title).font(TypeScale.callout).foregroundStyle(Palette.ink)
                                            Spacer(minLength: Space.l)
                                            KeyCombo(model.shortcuts.tokens(c), style: model.shortcuts.style(c))
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 250)
                    }
                }
            }
            .padding(Space.xl)
            .fixedSize()
            .raisedSurface(radius: Radius.xl)
        }
        .accessibilityAddTraits(.isModal)
    }

    private var columns: [[Command.Group]] { [[.compose, .triage], [.navigate], [.view]] }
}
