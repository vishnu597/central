import AppKit
import SwiftUI

/// A hairline pane divider with a generous invisible drag handle.
/// Drag to resize; double-click to restore the default width.
public struct PaneDivider: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let defaultWidth: CGFloat
    /// +1 when dragging right grows the pane to the left of the divider.
    let direction: CGFloat
    @State private var dragStart: CGFloat?
    @State private var hovering = false

    public init(width: Binding<CGFloat>, range: ClosedRange<CGFloat>, defaultWidth: CGFloat, direction: CGFloat = 1) {
        self._width = width
        self.range = range
        self.defaultWidth = defaultWidth
        self.direction = direction
    }

    public var body: some View {
        Rectangle()
            .fill(hovering || dragStart != nil ? Palette.ruleStrong : Palette.rule)
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(.rect)
                    .pointerStyle(.columnResize)
                    .onHover { hovering = $0 }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStart ?? width
                                if dragStart == nil { dragStart = width }
                                width = min(max(start + value.translation.width * direction, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in dragStart = nil }
                    )
                    .onTapGesture(count: 2) { width = defaultWidth }
            }
            .accessibilityElement()
            .accessibilityLabel("Pane divider")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: width = min(width + 20, range.upperBound)
                case .decrement: width = max(width - 20, range.lowerBound)
                @unknown default: break
                }
            }
    }
}

/// Native vibrancy behind the sidebar.
public struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blending: NSVisualEffectView.BlendingMode

    public init(_ material: NSVisualEffectView.Material = .sidebar, blending: NSVisualEffectView.BlendingMode = .behindWindow) {
        self.material = material
        self.blending = blending
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .followsWindowActiveState
        return view
    }

    public func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
    }
}

/// A visible focus ring, drawn in marigold and offset outside the element so
/// it never covers content. Use on custom controls that take keyboard focus.
public struct FocusRing: ViewModifier {
    let isFocused: Bool
    let radius: CGFloat

    public func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle.central(radius + 2)
                .strokeBorder(Palette.marigold, lineWidth: 2)
                .padding(-3)
                .opacity(isFocused ? 1 : 0)
                .animation(.easeOut(duration: Motion.snap.duration), value: isFocused)
                .allowsHitTesting(false)
        }
    }
}

public extension View {
    func centralFocusRing(_ isFocused: Bool, radius: CGFloat = Radius.m) -> some View {
        modifier(FocusRing(isFocused: isFocused, radius: radius))
    }

    /// Floating-layer treatment: raised fill, hairline border, soft shadow.
    func raisedSurface(radius: CGFloat = Radius.xl) -> some View {
        self
            .background(Palette.raised, in: .central(radius))
            .overlay { RoundedRectangle.central(radius).strokeBorder(Palette.ruleStrong.opacity(0.7), lineWidth: 0.5) }
            .shadow(color: Palette.shadow, radius: 24, x: 0, y: 12)
            .shadow(color: Palette.shadow.opacity(0.5), radius: 2, x: 0, y: 1)
    }

    /// A hairline under the view.
    func bottomRule(_ color: Color = Palette.rule) -> some View {
        overlay(alignment: .bottom) { Rectangle().fill(color).frame(height: 1) }
    }

    func topRule(_ color: Color = Palette.rule) -> some View {
        overlay(alignment: .top) { Rectangle().fill(color).frame(height: 1) }
    }
}

/// Initials avatar with a muted, stable hue per person.
public struct Avatar: View {
    let name: String
    let size: CGFloat

    public init(_ name: String, size: CGFloat = 28) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        let hue = Avatar.hueIndex(for: name)
        Text(Avatar.initials(name))
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(Palette.hue(hue))
            .frame(width: size, height: size)
            .background(Palette.hue(hue).opacity(0.14), in: .circle)
            .accessibilityHidden(true)
    }

    nonisolated public static func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" }).prefix(2)
        let letters = parts.compactMap(\.first).map { String($0).uppercased() }
        return letters.joined().isEmpty ? "?" : letters.joined()
    }

    nonisolated public static func hueIndex(for name: String) -> Int {
        // Stable across launches (unlike `hashValue`).
        var h: UInt32 = 2166136261
        for b in name.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return Int(h % UInt32(Tones.labelHues.count))
    }
}
