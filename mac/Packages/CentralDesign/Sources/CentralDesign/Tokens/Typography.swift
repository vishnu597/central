import SwiftUI

/// The Geist families Central ships with (bundled in Contents/Resources/Fonts,
/// registered at launch through `ATSApplicationFontsPath`). Each one replaces
/// the system face that did the same job, so the type system keeps its shape.
public enum Typeface: String, Sendable {
    /// Replaces SF Pro: the interface.
    case sans = "Geist"
    /// Replaces New York: display lines. Geist Serif ships in one weight
    /// (Regular), so display lines are set in Regular rather than a faked bold.
    case serif = "Geist Serif"
    /// Replaces SF Mono: instruments.
    case mono = "Geist Mono"

    /// A fixed-size font in this family at the given weight. Fixed, like the
    /// system fonts it replaces, so the scale does not drift with text-size settings.
    public func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        Font.custom(rawValue, fixedSize: size).weight(weight)
    }

    /// The CSS font-family stack for web content, with system fallbacks.
    public var cssStack: String {
        switch self {
        case .sans: "'Geist', -apple-system, BlinkMacSystemFont, sans-serif"
        case .serif: "'Geist Serif', ui-serif, Georgia, serif"
        case .mono: "'Geist Mono', ui-monospace, Menlo, monospace"
        }
    }
}

/// Central's type scale.
///
/// Three voices, each with one job:
/// - **Geist** carries the interface.
/// - **Geist Serif** is the display face. It is used only to say
///   *where you are* (the mailbox title) and *what you are reading* (the subject).
/// - **Geist Mono** is for syntax only: keycaps, search-token keys, snippet
///   triggers. Symbols Geist Mono lacks (such as the modifier-key glyphs) fall
///   back to the system face glyph by glyph.
///
/// Times and counts are set in Geist with tabular figures (`figure`), so
/// columns of times stay still while you scroll without a second face.
public enum TypeScale {
    /// Reader subject line.
    public static let display = Typeface.serif.font(24)
    /// Focused-reading subject line.
    public static let displayLarge = Typeface.serif.font(30)
    /// Mailbox title above the conversation list.
    public static let place = Typeface.serif.font(19)
    /// Onboarding wordmark.
    public static let wordmark = Typeface.serif.font(40)

    public static let title = Typeface.sans.font(14, .semibold)
    public static let body = Typeface.sans.font(13, .regular)
    public static let bodyMedium = Typeface.sans.font(13, .medium)
    public static let bodyStrong = Typeface.sans.font(13, .semibold)
    public static let callout = Typeface.sans.font(12, .regular)
    public static let calloutStrong = Typeface.sans.font(12, .semibold)
    public static let caption = Typeface.sans.font(11, .regular)
    public static let captionStrong = Typeface.sans.font(11, .semibold)

    /// Section labels in the sidebar. Sentence case, never shouted.
    public static let section = Typeface.sans.font(11, .medium)

    /// Times, counts, sizes: the interface face with tabular figures.
    public static let figure = Typeface.sans.font(11, .regular).monospacedDigit()
    public static let figureStrong = Typeface.sans.font(11, .semibold).monospacedDigit()

    /// Syntax: search-token keys, snippet triggers.
    public static let mono = Typeface.mono.font(11, .regular).monospacedDigit()
    public static let monoStrong = Typeface.mono.font(11, .semibold).monospacedDigit()
    public static let keycap = Typeface.mono.font(10, .medium)

    /// Email body size inside the web view (CSS px).
    public static let readingCSSSize: Double = 14
    public static let readingCSSLineHeight: Double = 1.55
}

public extension View {
    /// Applies a type token and its matching tracking in one call.
    func type(_ font: Font, tracking: CGFloat = 0) -> some View {
        self.font(font).tracking(tracking)
    }
}
