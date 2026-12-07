import SwiftUI

/// The visual state of a list row.
public struct RowState: Equatable, Sendable {
    /// The keyboard cursor sits on this row.
    public var isCursor: Bool
    /// The pane containing the row has keyboard focus.
    public var paneFocused: Bool
    /// Part of a bulk (x) selection.
    public var isBulkSelected: Bool
    public var isHovered: Bool

    public init(isCursor: Bool = false, paneFocused: Bool = true, isBulkSelected: Bool = false, isHovered: Bool = false) {
        self.isCursor = isCursor
        self.paneFocused = paneFocused
        self.isBulkSelected = isBulkSelected
        self.isHovered = isHovered
    }
}

/// Central's signature: the marigold cursor.
///
/// The row under the keyboard cursor gets a 3pt marigold bar on its leading
/// edge and a faint marigold wash. When its pane loses focus the bar retracts
/// and the wash turns neutral, so at any moment exactly one marigold bar on
/// screen tells you where your next keystroke will land.
public struct CursorRowBackground: View {
    let state: RowState
    let radius: CGFloat
    let inset: CGFloat

    public init(_ state: RowState, radius: CGFloat = Radius.s, inset: CGFloat = 0) {
        self.state = state
        self.radius = radius
        self.inset = inset
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle.central(radius)
                .fill(fill)
                .padding(.horizontal, inset)
            if state.isCursor && state.paneFocused {
                Capsule()
                    .fill(Palette.marigold)
                    .frame(width: Metrics.cursorBarWidth)
                    .padding(.vertical, 7)
                    .padding(.leading, inset + 1)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: Motion.snap.duration), value: state)
    }

    private var fill: Color {
        if state.isCursor { return state.paneFocused ? Palette.marigoldWash : Palette.selectionIdle }
        if state.isBulkSelected { return Palette.selectionBulk }
        if state.isHovered { return Palette.hover }
        return .clear
    }
}

/// A sidebar/navigation row: icon, title, optional trailing count.
///
/// Navigation sits a step quieter than content: titles are secondary ink until
/// the row is the place you are. Pass `icon: nil` for a row that lines up with
/// its siblings without a symbol (an account's folders); a label passes its
/// colour as `tint` and gets a dot, because the colour identifies the label.
public struct NavigationRow: View {
    let icon: CentralIcon?
    let title: String
    let count: Int?
    let tint: Color?
    let state: RowState
    let trailingBadge: AnyView?
    let truncation: Text.TruncationMode

    /// `truncation: .middle` for titles whose end matters, such as an email address's domain.
    public init(icon: CentralIcon?, title: String, count: Int? = nil, tint: Color? = nil, state: RowState,
                trailingBadge: AnyView? = nil, truncation: Text.TruncationMode = .tail) {
        self.icon = icon
        self.title = title
        self.count = count
        self.tint = tint
        self.state = state
        self.trailingBadge = trailingBadge
        self.truncation = truncation
    }

    public var body: some View {
        HStack(spacing: Space.s) {
            leading.frame(width: 18)
            Text(title)
                .font(state.isCursor ? TypeScale.bodyMedium : TypeScale.body)
                .foregroundStyle(state.isCursor || state.isHovered ? Palette.ink : Palette.inkSecondary)
                .lineLimit(1)
                .truncationMode(truncation)
            Spacer(minLength: Space.xs)
            if let trailingBadge { trailingBadge }
            if let count, count > 0 {
                Text(count.formatted(.number.notation(.compactName)))
                    .font(TypeScale.figure)
                    .foregroundStyle(state.isCursor ? Palette.inkSecondary : Palette.inkTertiary)
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.s + 2)
        .frame(height: Metrics.sidebarRowHeight)
        .background(CursorRowBackground(state, inset: 0))
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count.map { $0 > 0 ? "\(title), \($0) unread" : title } ?? title)
        .accessibilityAddTraits(state.isCursor ? .isSelected : [])
    }

    @ViewBuilder private var leading: some View {
        if let tint {
            Circle().fill(tint).frame(width: 7, height: 7)
        } else if let icon {
            Icon(icon, size: 12)
                .foregroundStyle(state.isCursor && state.paneFocused ? Palette.marigoldInk
                                 : (state.isCursor ? Palette.inkSecondary : Palette.inkTertiary))
        } else {
            Color.clear
        }
    }
}

/// Small section label used in the sidebar ("Labels", "Folders").
public struct SectionLabel: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text)
            .font(TypeScale.section)
            .foregroundStyle(Palette.inkTertiary)
            .padding(.leading, Space.m)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xxs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}
