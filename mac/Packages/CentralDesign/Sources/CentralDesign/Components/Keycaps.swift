import SwiftUI

/// A single key, drawn as a small physical keycap.
public struct Keycap: View {
    let key: String
    let emphasized: Bool

    public init(_ key: String, emphasized: Bool = false) {
        self.key = key
        self.emphasized = emphasized
    }

    public var body: some View {
        Text(Self.display(key))
            .font(TypeScale.keycap)
            .foregroundStyle(emphasized ? Palette.onMarigold : Palette.inkSecondary)
            .padding(.horizontal, 4)
            .frame(minWidth: 17, minHeight: 17)
            .background {
                ZStack {
                    RoundedRectangle.central(Radius.xs)
                        .fill(emphasized ? Palette.onMarigold.opacity(0.1) : Palette.raised)
                    RoundedRectangle.central(Radius.xs)
                        .strokeBorder(emphasized ? Palette.onMarigold.opacity(0.25) : Palette.ruleStrong, lineWidth: 0.5)
                }
                // A 1pt bottom lip makes it read as a key, not a badge.
                .shadow(color: Palette.ruleStrong.opacity(emphasized ? 0 : 0.9), radius: 0, x: 0, y: 1)
            }
            .accessibilityLabel(Self.spoken(key))
    }

    /// Normalises key names to the glyphs Mac users expect.
    nonisolated public static func display(_ key: String) -> String {
        switch key.lowercased() {
        case "cmd", "command": "⌘"
        case "shift": "⇧"
        case "opt", "option", "alt": "⌥"
        case "ctrl", "control": "⌃"
        case "return", "enter": "↩"
        case "esc", "escape": "esc"
        case "delete", "backspace": "⌫"
        case "tab": "⇥"
        case "up": "↑"
        case "down": "↓"
        case "left": "←"
        case "right": "→"
        case "space": "space"
        default: key.count == 1 ? key.uppercased() : key
        }
    }

    nonisolated static func spoken(_ key: String) -> String {
        switch display(key) {
        case "⌘": "Command"
        case "⇧": "Shift"
        case "⌥": "Option"
        case "⌃": "Control"
        case "↩": "Return"
        case "⌫": "Delete"
        case "↑": "Up arrow"
        case "↓": "Down arrow"
        default: key
        }
    }
}

/// A shortcut such as `⌘ K` (chord) or `G then I` (sequence).
public struct KeyCombo: View {
    public enum Style: Sendable { case chord, sequence }
    let keys: [String]
    let style: Style
    let emphasized: Bool

    public init(_ keys: [String], style: Style = .chord, emphasized: Bool = false) {
        self.keys = keys
        self.style = style
        self.emphasized = emphasized
    }

    public var body: some View {
        HStack(spacing: style == .chord ? 2 : 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                if style == .sequence && index > 0 {
                    Text("then")
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkTertiary)
                }
                Keycap(key, emphasized: emphasized)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Shortcut " + keys.map(Keycap.spoken).joined(separator: style == .chord ? " " : " then "))
    }
}

/// "Archive  E" — a label paired with its shortcut, used in the hint bar,
/// tooltips and empty states.
public struct ShortcutHint: View {
    let label: String
    let keys: [String]
    let style: KeyCombo.Style

    public init(_ label: String, keys: [String], style: KeyCombo.Style = .chord) {
        self.label = label
        self.keys = keys
        self.style = style
    }

    public var body: some View {
        HStack(spacing: 5) {
            KeyCombo(keys, style: style)
            Text(label)
                .font(TypeScale.caption)
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}
