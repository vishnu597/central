import SwiftUI

// MARK: - Toasts

/// The tone of a toast. Tone sets the leading glyph only; toasts never shout.
public enum ToastTone: Sendable, Equatable {
    case neutral
    case working
    case success
    case failure
}

/// A toast action button with an optional shortcut keycap.
public struct ToastAction: Sendable {
    public let title: String
    public let key: String?
    public let perform: @MainActor @Sendable () -> Void

    public init(_ title: String, key: String? = nil, perform: @escaping @MainActor @Sendable () -> Void) {
        self.title = title
        self.key = key
        self.perform = perform
    }
}

/// Toast with an optional action and an optional draining countdown.
///
/// Used for undo ("Archived 3 conversations · Undo Z"), undo-send, queued and
/// failed states. The countdown hairline along the bottom shows how long Undo
/// remains available.
public struct Toast: View {
    let message: String
    let detail: String?
    let tone: ToastTone
    let action: ToastAction?
    let countdown: Double?
    let startedAt: Date
    let onDismiss: (() -> Void)?

    public init(_ message: String, detail: String? = nil, tone: ToastTone = .neutral, action: ToastAction? = nil,
                countdown: Double? = nil, startedAt: Date = .now, onDismiss: (() -> Void)? = nil) {
        self.message = message
        self.detail = detail
        self.tone = tone
        self.action = action
        self.countdown = countdown
        self.startedAt = startedAt
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: Space.m) {
            glyph
            VStack(alignment: .leading, spacing: 1) {
                Text(message)
                    .font(TypeScale.bodyMedium)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkSecondary)
                        .lineLimit(1)
                }
            }
            if let action {
                Button { action.perform() } label: {
                    HStack(spacing: 6) {
                        Text(action.title)
                        if let key = action.key { Keycap(key) }
                    }
                }
                .buttonStyle(.central(tone == .failure ? .destructive : .quiet, size: .small))
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Icon(.close, size: 9, weight: .bold).foregroundStyle(Palette.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.s)
        .padding(.vertical, Space.s)
        .frame(minHeight: 40)
        .overlay(alignment: .bottom) {
            if let countdown {
                CountdownRule(duration: countdown, startedAt: startedAt)
                    .padding(.horizontal, Space.m)
            }
        }
        .raisedSurface(radius: Radius.l)
        .accessibilityElement(children: .contain)
        .accessibilityLabel([message, detail].compactMap { $0 }.joined(separator: ". "))
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private var glyph: some View {
        switch tone {
        case .neutral:
            Circle().fill(Palette.marigold).frame(width: 6, height: 6)
        case .working:
            PendingGlyph(size: 12)
        case .success:
            Icon(.check, size: 11, weight: .bold).foregroundStyle(Palette.sage)
        case .failure:
            Icon(.failed, size: 13).foregroundStyle(Palette.brick)
        }
    }
}

/// Thin hairline that drains to zero over `duration`.
struct CountdownRule: View {
    let duration: Double
    let startedAt: Date

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let elapsed = context.date.timeIntervalSince(startedAt)
            let remaining = max(0, 1 - elapsed / duration)
            GeometryReader { geo in
                Capsule()
                    .fill(Palette.marigold.opacity(0.7))
                    .frame(width: geo.size.width * remaining, height: 1.5)
            }
            .frame(height: 1.5)
        }
        .padding(.bottom, 3)
        .accessibilityHidden(true)
    }
}

// MARK: - Operation state

/// Sync state of a local change, shown wherever the change is visible.
public enum OperationBadgeState: Equatable, Sendable {
    /// Applied locally, waiting for the server to confirm.
    case pending
    /// Offline; will be sent when the connection returns.
    case queued
    /// The server rejected the change. Needs the user's attention.
    case failed(String)
}

/// A dotted ring that rotates slowly while work is in flight
/// (static under Reduce Motion).
public struct PendingGlyph: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(size: CGFloat = 11) { self.size = size }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let angle = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) * 180
            Circle()
                .stroke(Palette.inkTertiary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1.5, 2.6]))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle))
        }
        .frame(width: size + 2, height: size + 2)
        .accessibilityHidden(true)
    }
}

/// Compact badge for a row or a message: pending (dotted ring),
/// queued (dotted ring + "Queued"), failed (brick glyph + reason).
public struct OperationBadge: View {
    let state: OperationBadgeState
    let compact: Bool

    public init(_ state: OperationBadgeState, compact: Bool = true) {
        self.state = state
        self.compact = compact
    }

    public var body: some View {
        HStack(spacing: 4) {
            switch state {
            case .pending:
                PendingGlyph(size: 9)
                if !compact { label("Syncing", color: Palette.inkTertiary) }
            case .queued:
                Image(systemName: CentralIcon.pending.systemName)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.inkTertiary)
                label("Queued", color: Palette.inkTertiary)
            case .failed(let reason):
                Icon(.failed, size: 10).foregroundStyle(Palette.brick)
                label(compact ? "Failed" : reason, color: Palette.brick)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private func label(_ text: String, color: Color) -> some View {
        Text(text).font(TypeScale.captionStrong).foregroundStyle(color).lineLimit(1)
    }

    private var accessibilityText: String {
        switch state {
        case .pending: "Change syncing"
        case .queued: "Change queued until you're back online"
        case .failed(let reason): "Change failed: \(reason)"
        }
    }
}

// MARK: - Banners & progress

/// Full-width banner for persistent conditions (offline, expired sign-in).
public struct Banner: View {
    let icon: CentralIcon
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    public init(icon: CentralIcon, title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Icon(icon, size: 11).foregroundStyle(Palette.ink)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            (Text(title).font(TypeScale.calloutStrong).foregroundColor(Palette.ink)
             + Text("  ") + Text(message).font(TypeScale.callout).foregroundColor(Palette.inkSecondary))
                .lineLimit(2)
            Spacer(minLength: Space.s)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.central(.secondary, size: .small))
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .background(Palette.sunken)
        .bottomRule()
        .accessibilityElement(children: .combine)
    }
}

/// A 2pt progress rule with a caption. Never modal.
public struct ProgressRule: View {
    let title: String
    let detail: String?
    let fraction: Double

    public init(_ title: String, detail: String? = nil, fraction: Double) {
        self.title = title
        self.detail = detail
        self.fraction = fraction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).font(TypeScale.captionStrong).foregroundStyle(Palette.inkSecondary)
                Spacer(minLength: 0)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(TypeScale.mono)
                    .foregroundStyle(Palette.inkTertiary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rule)
                    Capsule().fill(Palette.marigold).frame(width: max(2, geo.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: 2)
            if let detail {
                Text(detail).font(TypeScale.caption).foregroundStyle(Palette.inkTertiary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([fraction.formatted(.percent.precision(.fractionLength(0))), detail].compactMap { $0 }.joined(separator: ", "))
    }
}

/// An empty pane. States what is (or isn't) here and offers the next step.
public struct EmptyState: View {
    let title: String
    let message: String
    let hints: [(String, [String])]

    public init(title: String, message: String, hints: [(String, [String])] = []) {
        self.title = title
        self.message = message
        self.hints = hints
    }

    public var body: some View {
        VStack(spacing: Space.m) {
            Text(title)
                .font(TypeScale.place)
                .foregroundStyle(Palette.ink)
            Text(message)
                .font(TypeScale.body)
                .foregroundStyle(Palette.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if !hints.isEmpty {
                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                        ShortcutHint(hint.0, keys: hint.1)
                    }
                }
                .padding(.top, Space.s)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
