import SwiftUI

/// 4-point spacing grid.
public enum Space {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 24
    public static let xxl: CGFloat = 32
    public static let xxxl: CGFloat = 48
}

/// Corner radii. Small, consistent, continuous.
public enum Radius {
    /// Keycaps, token keys.
    public static let xs: CGFloat = 3
    /// Rows, chips, small buttons.
    public static let s: CGFloat = 6
    /// Buttons, fields, attachment tiles.
    public static let m: CGFloat = 8
    /// Cards: composer, message cards.
    public static let l: CGFloat = 12
    /// Floating layers: command palette, toasts.
    public static let xl: CGFloat = 14
}

/// Fixed layout metrics shared between the app and components.
public enum Metrics {
    public static let conversationRowHeight: CGFloat = 58
    public static let sidebarRowHeight: CGFloat = 26
    public static let cursorBarWidth: CGFloat = 3
    public static let iconButtonSize: CGFloat = 28
    public static let paneHeaderHeight: CGFloat = 52
    public static let hintBarHeight: CGFloat = 30
    public static let titlebarInset: CGFloat = 28
    public static let trafficLightsWidth: CGFloat = 78
    /// Traffic lights plus the pinned sidebar toggle: where content starts when
    /// the sidebar is hidden.
    public static let windowControlsWidth: CGFloat = trafficLightsWidth + iconButtonSize + Space.s
    public static let readingMeasure: CGFloat = 700

    public static let sidebarWidth: ClosedRange<CGFloat> = 184...320
    public static let listWidth: ClosedRange<CGFloat> = 300...560
    public static let readerMinWidth: CGFloat = 420
}

public extension Shape where Self == RoundedRectangle {
    static func central(_ radius: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}
