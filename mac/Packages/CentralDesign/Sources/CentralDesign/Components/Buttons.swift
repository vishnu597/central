import SwiftUI

/// Central's button styles. Hover and press are drawn by the style itself so
/// every button in the app responds identically.
public struct CentralButtonStyle: ButtonStyle {
    public enum Kind: Sendable {
        /// Marigold fill. At most one per surface.
        case primary
        /// Raised fill with a hairline border.
        case secondary
        /// No chrome until hovered.
        case quiet
        /// Brick text; used for retry/discard on failures.
        case destructive
    }

    public enum Size: Sendable { case small, regular, large }

    let kind: Kind
    let size: Size

    public init(_ kind: Kind = .secondary, size: Size = .regular) {
        self.kind = kind
        self.size = size
    }

    public func makeBody(configuration: Configuration) -> some View {
        StyledButton(configuration: configuration, kind: kind, size: size)
    }

    private struct StyledButton: View {
        let configuration: Configuration
        let kind: Kind
        let size: Size
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(size == .small ? TypeScale.calloutStrong : TypeScale.bodyMedium)
                .foregroundStyle(foreground)
                .padding(.horizontal, size == .small ? Space.s : (size == .large ? Space.l : Space.m))
                .frame(minHeight: size == .small ? 22 : (size == .large ? 34 : 28))
                .background(background, in: .central(size == .small ? Radius.s : Radius.m))
                .overlay {
                    if kind == .secondary {
                        RoundedRectangle.central(size == .small ? Radius.s : Radius.m)
                            .strokeBorder(Palette.ruleStrong, lineWidth: 0.5)
                    }
                }
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(.rect)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: Motion.snap.duration), value: hovering)
        }

        private var foreground: Color {
            switch kind {
            case .primary: Palette.onMarigold
            case .secondary: Palette.ink
            case .quiet: hovering ? Palette.ink : Palette.inkSecondary
            case .destructive: Palette.brick
            }
        }

        private var background: AnyShapeStyle {
            let pressed = configuration.isPressed
            switch kind {
            case .primary:
                return AnyShapeStyle(Palette.marigold.opacity(pressed ? 0.82 : (hovering ? 0.92 : 1)))
            case .secondary:
                return AnyShapeStyle(pressed ? Palette.pressed : (hovering ? Palette.hover : Palette.raised))
            case .quiet:
                return AnyShapeStyle(pressed ? Palette.pressed : (hovering ? Palette.hover : Color.clear))
            case .destructive:
                return AnyShapeStyle(pressed ? Palette.brickWash.opacity(1.6) : (hovering ? Palette.brickWash : Color.clear))
            }
        }
    }
}

public extension ButtonStyle where Self == CentralButtonStyle {
    static var centralPrimary: CentralButtonStyle { CentralButtonStyle(.primary) }
    static var centralSecondary: CentralButtonStyle { CentralButtonStyle(.secondary) }
    static var centralQuiet: CentralButtonStyle { CentralButtonStyle(.quiet) }
    static func central(_ kind: CentralButtonStyle.Kind, size: CentralButtonStyle.Size = .regular) -> CentralButtonStyle {
        CentralButtonStyle(kind, size: size)
    }
}

/// A square, chrome-less icon button with a tooltip that teaches its shortcut.
public struct IconButton: View {
    let icon: CentralIcon
    let label: String
    let shortcut: [String]?
    let isActive: Bool
    let action: () -> Void
    @State private var hovering = false

    public init(_ icon: CentralIcon, label: String, shortcut: [String]? = nil, isActive: Bool = false, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.shortcut = shortcut
        self.isActive = isActive
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Icon(icon, size: 13)
                .foregroundStyle(isActive ? Palette.ink : (hovering ? Palette.ink : Palette.inkSecondary))
                .frame(width: Metrics.iconButtonSize, height: Metrics.iconButtonSize)
                .background(hovering ? Palette.hover : .clear, in: .central(Radius.s))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltip)
        .accessibilityLabel(label)
        .accessibilityHint(shortcut.flatMap { $0.isEmpty ? nil : "Shortcut " + $0.joined(separator: " ") } ?? "")
    }

    private var tooltip: String {
        guard let shortcut, !shortcut.isEmpty else { return label }
        return "\(label)  \(shortcut.map(Keycap.display).joined(separator: " "))"
    }
}
