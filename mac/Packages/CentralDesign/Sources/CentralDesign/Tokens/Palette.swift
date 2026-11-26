import AppKit
import SwiftUI

/// A colour that resolves differently in light and dark appearance.
///
/// Every colour in Central is declared as a pair. Raw hex values never appear
/// outside this file, so the whole app re-themes from one place.
public struct ToneValue: Sendable, Hashable {
    public let light: UInt32
    public let dark: UInt32
    public let lightAlpha: Double
    public let darkAlpha: Double

    public init(light: UInt32, dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) {
        self.light = light
        self.dark = dark
        self.lightAlpha = lightAlpha
        self.darkAlpha = darkAlpha
    }

    public var nsColor: NSColor {
        let l = light, d = dark, la = lightAlpha, da = darkAlpha
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark, .vibrantLight]).map {
                $0 == .darkAqua || $0 == .vibrantDark
            } ?? false
            return NSColor(hex: isDark ? d : l, alpha: isDark ? da : la)
        }
    }

    public var color: Color { Color(nsColor: nsColor) }

    /// CSS `rgba()` for the given appearance, used to theme rendered email HTML.
    public func css(dark isDark: Bool) -> String {
        let hex = isDark ? dark : light
        let a = isDark ? darkAlpha : lightAlpha
        return "rgba(\((hex >> 16) & 0xFF), \((hex >> 8) & 0xFF), \(hex & 0xFF), \(a))"
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

/// Central's palette.
///
/// Neutrals are a cool graphite/paper family (never warm cream, never pure gray).
/// There is exactly one accent, **marigold**, and it has one meaning:
/// *this is where your attention is* — the keyboard cursor, unread mail,
/// the primary action. Danger (brick) is reserved for failures.
public enum Tones {
    // Surfaces, back to front.
    /// Window background behind the conversation list.
    public static let canvas = ToneValue(light: 0xF6F7F9, dark: 0x16181C)
    /// Sidebar tint laid over the vibrancy material.
    public static let sidebar = ToneValue(light: 0xECEEF2, dark: 0x1A1D22, lightAlpha: 0.72, darkAlpha: 0.78)
    /// The reader: the brightest, calmest surface in the window.
    public static let surface = ToneValue(light: 0xFFFFFF, dark: 0x1D2025)
    /// Floating layers: palette, toasts, composer, menus.
    public static let raised = ToneValue(light: 0xFFFFFF, dark: 0x252930)
    /// Inset fields and wells.
    public static let sunken = ToneValue(light: 0xECEEF1, dark: 0x111316)

    // Lines.
    public static let rule = ToneValue(light: 0xE1E4E9, dark: 0x2A2E35)
    public static let ruleStrong = ToneValue(light: 0xCDD2D9, dark: 0x3A3F48)

    // Text.
    public static let ink = ToneValue(light: 0x161A20, dark: 0xECEEF2)
    public static let inkSecondary = ToneValue(light: 0x565E6B, dark: 0xA2A9B4)
    public static let inkTertiary = ToneValue(light: 0x878E99, dark: 0x6D7480)

    // Accent.
    public static let marigold = ToneValue(light: 0xE09600, dark: 0xF4B020)
    /// Marigold dark enough to be read as text on canvas/surface (WCAG AA).
    public static let marigoldInk = ToneValue(light: 0x8A5800, dark: 0xF6C352)
    /// Cursor-row wash.
    public static let marigoldWash = ToneValue(light: 0xE09600, dark: 0xF4B020, lightAlpha: 0.12, darkAlpha: 0.13)
    /// Text/icon on a marigold fill.
    public static let onMarigold = ToneValue(light: 0x1C1400, dark: 0x1C1400)

    // Interaction.
    public static let hover = ToneValue(light: 0x161A20, dark: 0xFFFFFF, lightAlpha: 0.045, darkAlpha: 0.05)
    public static let pressed = ToneValue(light: 0x161A20, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.09)
    /// Selected row in a pane that does not have keyboard focus.
    public static let selectionIdle = ToneValue(light: 0xE4E7EC, dark: 0x272B32)
    /// Multi-selected (x) rows.
    public static let selectionBulk = ToneValue(light: 0xE09600, dark: 0xF4B020, lightAlpha: 0.07, darkAlpha: 0.08)

    // Status.
    public static let brick = ToneValue(light: 0xC23B36, dark: 0xFF6E66)
    public static let brickWash = ToneValue(light: 0xC23B36, dark: 0xFF6E66, lightAlpha: 0.09, darkAlpha: 0.13)
    public static let sage = ToneValue(light: 0x2F7D66, dark: 0x67C4A6)

    // Overlay scrim behind the command palette.
    public static let scrim = ToneValue(light: 0x0E1116, dark: 0x000000, lightAlpha: 0.14, darkAlpha: 0.42)
    public static let shadow = ToneValue(light: 0x0E1116, dark: 0x000000, lightAlpha: 0.14, darkAlpha: 0.5)

    /// Muted hues for labels, account identity and avatars. Chosen to sit
    /// quietly next to marigold rather than compete with it.
    public static let labelHues: [ToneValue] = [
        ToneValue(light: 0x4F6BD8, dark: 0x8AA0F2), // cobalt
        ToneValue(light: 0x2F8A7A, dark: 0x63C7B2), // teal
        ToneValue(light: 0xB0507A, dark: 0xE58DB3), // mulberry
        ToneValue(light: 0x7A62C9, dark: 0xAE9BF0), // iris
        ToneValue(light: 0x5C7F3B, dark: 0x9CC775), // moss
        ToneValue(light: 0xB4613A, dark: 0xEE9A73), // clay
        ToneValue(light: 0x3F7FA8, dark: 0x7DB9DF), // harbour
        ToneValue(light: 0x6B6F78, dark: 0xA9AEB8), // pewter
    ]

    public static func hue(_ index: Int) -> ToneValue {
        labelHues[((index % labelHues.count) + labelHues.count) % labelHues.count]
    }
}

/// SwiftUI accessors: `Palette.ink`, `Palette.marigold`, …
public enum Palette {
    public static let canvas = Tones.canvas.color
    public static let sidebar = Tones.sidebar.color
    public static let surface = Tones.surface.color
    public static let raised = Tones.raised.color
    public static let sunken = Tones.sunken.color
    public static let rule = Tones.rule.color
    public static let ruleStrong = Tones.ruleStrong.color
    public static let ink = Tones.ink.color
    public static let inkSecondary = Tones.inkSecondary.color
    public static let inkTertiary = Tones.inkTertiary.color
    public static let marigold = Tones.marigold.color
    public static let marigoldInk = Tones.marigoldInk.color
    public static let marigoldWash = Tones.marigoldWash.color
    public static let onMarigold = Tones.onMarigold.color
    public static let hover = Tones.hover.color
    public static let pressed = Tones.pressed.color
    public static let selectionIdle = Tones.selectionIdle.color
    public static let selectionBulk = Tones.selectionBulk.color
    public static let brick = Tones.brick.color
    public static let brickWash = Tones.brickWash.color
    public static let sage = Tones.sage.color
    public static let scrim = Tones.scrim.color
    public static let shadow = Tones.shadow.color

    public static func hue(_ index: Int) -> Color { Tones.hue(index).color }
}
