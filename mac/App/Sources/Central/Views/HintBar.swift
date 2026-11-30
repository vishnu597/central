import CentralDesign
import CentralMail
import SwiftUI

/// The bottom strip: the handful of keys that matter *right now* on the left,
/// background state on the right. It changes with context so the shortcuts you
/// see are always the ones that will work.
struct HintBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.l) {
            HStack(spacing: Space.l) {
                ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                    ShortcutHint(hint.0, keys: hint.1, style: hint.2)
                }
            }
            .id(contextKey)
            .transition(.opacity)
            Spacer(minLength: Space.s)
            status
        }
        .padding(.horizontal, Space.l)
        .frame(height: Metrics.hintBarHeight)
        .background(Palette.canvas)
        .topRule()
        .motion(.snap, value: contextKey)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Shortcuts for this context")
    }

    private var contextKey: String {
        if model.pendingPrefix != nil { return "prefix-\(model.pendingPrefix!)" }
        if model.schedulePicker != nil { return "picker" }
        if model.composer != nil { return "composer" }
        if model.paletteVisible { return "palette" }
        if model.searchFocused { return "search" }
        if !model.bulk.isEmpty { return "bulk" }
        if model.focusMode { return "focus" }
        return "pane-\(model.focusedPane.rawValue)"
    }

    private typealias Hint = (String, [String], KeyCombo.Style)

    private var hints: [Hint] {
        if model.pendingPrefix == "g" {
            return [("Go to", [], .chord), ("Inbox", ["i"], .chord), ("Starred", ["s"], .chord), ("Sent", ["t"], .chord),
                    ("Drafts", ["d"], .chord), ("Archive", ["a"], .chord), ("Snoozed", ["h"], .chord), ("Scheduled", ["l"], .chord)]
        }
        if model.pendingPrefix == "*" {
            return [("Select all", ["a"], .chord), ("Select none", ["n"], .chord)]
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
            return [("Archive", ["e"], .chord), ("Trash", ["#"], .chord), ("Star", ["s"], .chord),
                    ("Select", ["x"], .chord), ("Clear", ["esc"], .chord)]
        }
        if model.focusMode {
            return [("Next", ["j"], .chord), ("Previous", ["k"], .chord), ("Reply", ["r"], .chord),
                    ("Archive", ["e"], .chord), ("Back to list", ["esc"], .chord)]
        }
        switch model.focusedPane {
        case .sidebar:
            return [("Down", ["j"], .chord), ("Up", ["k"], .chord), ("Open list", ["return"], .chord), ("Next pane", ["tab"], .chord)]
        case .list, .reader:
            var h: [Hint] = [("Next", ["j"], .chord), ("Archive", ["e"], .chord), ("Snooze", ["h"], .chord), ("Reply", ["r"], .chord),
                             ("Star", ["s"], .chord), ("Select", ["x"], .chord), ("Search", ["/"], .chord)]
            if model.canPerform(.loadImages) { h.insert(("Load images", ["shift", "i"], .chord), at: 2) }
            if !model.undoStack.isEmpty { h.append(("Undo", ["z"], .chord)) }
            h.append(("Commands", ["cmd", "k"], .chord))
            return h
        }
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 6) {
            if !model.isOnline {
                Icon(.offline, size: 10).foregroundStyle(Palette.inkSecondary)
                Text(model.waitingChanges > 0 ? "Offline · \(model.waitingChanges) waiting" : "Offline")
                    .font(TypeScale.mono).foregroundStyle(Palette.inkSecondary)
            } else if let sync = model.syncOverall {
                PendingGlyph(size: 9)
                Text("Syncing older mail · \(Int(sync.fraction * 100))%")
                    .font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
            } else {
                Circle().fill(Palette.sage).frame(width: 5, height: 5)
                Text("Up to date").font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
            }
        }
        .accessibilityElement(children: .combine)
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
                    IconButton(.close, label: "Close", shortcut: ["esc"]) { model.shortcutsVisible = false }
                }
                HStack(alignment: .top, spacing: Space.xxl) {
                    ForEach(columns, id: \.self) { column in
                        VStack(alignment: .leading, spacing: Space.l) {
                            ForEach(column, id: \.self) { group in
                                VStack(alignment: .leading, spacing: Space.s) {
                                    Text(group.rawValue).font(TypeScale.captionStrong).foregroundStyle(Palette.inkTertiary)
                                    ForEach(Command.allCases.filter { $0.group == group && !$0.keys.isEmpty }) { c in
                                        HStack {
                                            Text(c.title).font(TypeScale.callout).foregroundStyle(Palette.ink)
                                            Spacer(minLength: Space.l)
                                            KeyCombo(c.keys, style: c.keyStyle)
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
