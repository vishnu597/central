import SwiftUI

/// Central's type scale.
///
/// Three voices, each with one job:
/// - **SF Pro** (system) carries the interface.
/// - **New York** (system serif) is the display face. It is used only to say
///   *where you are* (the mailbox title) and *what you are reading* (the subject).
/// - **SF Mono** is the instrument face: timestamps, counts, keycaps, token keys.
///   Tabular figures keep columns of times perfectly still while you scroll.
public enum TypeScale {
    /// Reader subject line.
    public static let display = Font.system(size: 24, weight: .semibold, design: .serif)
    /// Focused-reading subject line.
    public static let displayLarge = Font.system(size: 30, weight: .semibold, design: .serif)
    /// Mailbox title above the conversation list.
    public static let place = Font.system(size: 19, weight: .semibold, design: .serif)
    /// Onboarding wordmark.
    public static let wordmark = Font.system(size: 40, weight: .bold, design: .serif)

    public static let title = Font.system(size: 14, weight: .semibold)
    public static let body = Font.system(size: 13, weight: .regular)
    public static let bodyMedium = Font.system(size: 13, weight: .medium)
    public static let bodyStrong = Font.system(size: 13, weight: .semibold)
    public static let callout = Font.system(size: 12, weight: .regular)
    public static let calloutStrong = Font.system(size: 12, weight: .semibold)
    public static let caption = Font.system(size: 11, weight: .regular)
    public static let captionStrong = Font.system(size: 11, weight: .semibold)

    /// Section labels in the sidebar. Sentence case, never shouted.
    public static let section = Font.system(size: 11, weight: .medium)

    public static let mono = Font.system(size: 11, weight: .regular, design: .monospaced).monospacedDigit()
    public static let monoStrong = Font.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit()
    public static let keycap = Font.system(size: 10, weight: .medium, design: .monospaced)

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
