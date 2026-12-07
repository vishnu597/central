import AppKit
import SwiftUI

/// Motion tokens.
///
/// Motion in Central confirms an action; it never gates one. Every animation is
/// short enough that the next keystroke is accepted mid-flight, and all of them
/// collapse to an instant change (or a brief opacity fade) under Reduce Motion.
public enum Motion: Sendable {
    /// Cursor movement, hover, press. Must feel instantaneous.
    case snap
    /// Rows leaving the list, chips appearing, toasts.
    case quick
    /// Pane collapse/expand, focused reading.
    case settle
    /// Overlays arriving: command palette, composer.
    case present

    public var duration: Double {
        switch self {
        case .snap: 0.08
        case .quick: 0.16
        case .settle: 0.26
        case .present: 0.2
        }
    }

    public var animation: Animation {
        switch self {
        case .snap: .easeOut(duration: duration)
        case .quick: .easeOut(duration: duration)
        case .settle: .spring(duration: duration, bounce: 0)
        case .present: .spring(duration: duration, bounce: 0.06)
        }
    }

    /// The animation to use given the user's Reduce Motion preference.
    /// With Reduce Motion on, spatial motion becomes a short cross-fade.
    public func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? .linear(duration: min(duration, 0.1)) : animation
    }

    /// Duration of the undo window for reversible actions.
    public static let undoWindow: Double = 6
    /// Delay before an outgoing message actually leaves (undo send).
    public static let undoSendWindow: Double = 5
}

private struct MotionModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let motion: Motion
    let value: V

    func body(content: Content) -> some View {
        content.animation(motion.animation(reduceMotion: reduceMotion), value: value)
    }
}

public extension View {
    /// `animation(_:value:)` that honours Reduce Motion.
    func motion<V: Equatable>(_ motion: Motion, value: V) -> some View {
        modifier(MotionModifier(motion: motion, value: value))
    }
}

/// `withAnimation` that honours Reduce Motion. Read the preference from
/// `NSWorkspace` so it can be called from model code.
@MainActor
public func withMotion<Result>(_ motion: Motion, _ body: () throws -> Result) rethrows -> Result {
    if MotionSettings.disabled { return try body() }
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    return try withAnimation(motion.animation(reduceMotion: reduce), body)
}

/// App-wide motion switches.
@MainActor
public enum MotionSettings {
    /// Model-driven changes apply instantly. Set for window snapshots, which
    /// draw the view tree directly and shouldn't depend on an animation having
    /// finished (a window that isn't on screen may never finish one).
    public static var disabled = false
}

/// Transitions that degrade to opacity under Reduce Motion.
public extension AnyTransition {
    static func central(edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    static func centralScale(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.98, anchor: .top).combined(with: .opacity)
    }
}
