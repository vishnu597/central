import SwiftUI

/// A search token chip: `from: alex ×`.
/// The key is set in the instrument face so tokens read as syntax, the value in
/// the interface face so they read as the thing you are looking for.
public struct TokenChip: View {
    let key: String
    let value: String
    let isFocused: Bool
    let onRemove: (() -> Void)?
    @State private var hovering = false

    public init(key: String, value: String, isFocused: Bool = false, onRemove: (() -> Void)? = nil) {
        self.key = key
        self.value = value
        self.isFocused = isFocused
        self.onRemove = onRemove
    }

    public var body: some View {
        HStack(spacing: 3) {
            Text(key + ":")
                .font(TypeScale.mono)
                .foregroundStyle(Palette.inkSecondary)
            if !value.isEmpty {
                Text(value)
                    .font(TypeScale.calloutStrong)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
            }
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: CentralIcon.close.systemName)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(hovering ? Palette.ink : Palette.inkTertiary)
                        .frame(width: 12, height: 12)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityLabel("Remove \(key) \(value)")
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, onRemove == nil ? 6 : 3)
        .frame(height: 20)
        .background(Palette.raised, in: .central(Radius.xs + 1))
        .overlay {
            RoundedRectangle.central(Radius.xs + 1)
                .strokeBorder(isFocused ? Palette.marigold : Palette.ruleStrong, lineWidth: isFocused ? 1 : 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Search filter \(key) \(value)")
    }
}

/// A suggestion chip shown under an empty search field ("has:attachment").
public struct SuggestionChip: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false

    public init(_ text: String, action: @escaping () -> Void) {
        self.text = text
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(text)
                .font(TypeScale.mono)
                .foregroundStyle(hovering ? Palette.ink : Palette.inkSecondary)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(hovering ? Palette.hover : Color.clear, in: .central(Radius.xs + 1))
                .overlay {
                    RoundedRectangle.central(Radius.xs + 1)
                        .strokeBorder(Palette.rule, style: StrokeStyle(lineWidth: 0.75, dash: [2, 2]))
                }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Add search filter \(text)")
    }
}

/// A label pill shown on conversations and in the reader (Gmail labels,
/// Outlook categories).
public struct LabelPill: View {
    let title: String
    let hue: Int

    public init(_ title: String, hue: Int) {
        self.title = title
        self.hue = hue
    }

    public var body: some View {
        HStack(spacing: 4) {
            Circle().fill(Palette.hue(hue)).frame(width: 6, height: 6)
            Text(title)
                .font(TypeScale.caption)
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(Palette.hue(hue).opacity(0.1), in: .capsule)
        .accessibilityLabel("Label \(title)")
    }
}

/// Provider tag. Deliberately typographic, not a logo, so the sidebar stays
/// quiet and the app never borrows another brand's identity.
public struct ProviderTag: View {
    let name: String
    public init(_ name: String) { self.name = name }
    public var body: some View {
        Text(name.lowercased())
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundStyle(Palette.inkTertiary)
            .padding(.horizontal, 4)
            .frame(height: 15)
            .overlay { RoundedRectangle.central(Radius.xs).strokeBorder(Palette.rule, lineWidth: 0.75) }
            .accessibilityLabel(name)
    }
}
