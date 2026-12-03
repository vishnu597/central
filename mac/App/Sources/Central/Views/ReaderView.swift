import CentralDesign
import CentralMail
import SwiftUI

struct ReaderView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ReaderToolbar()
            content
        }
        .background(Palette.surface)
        .contentShape(.rect)
        .simultaneousGesture(TapGesture().onEnded { model.focus(.reader) })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reader")
    }

    @ViewBuilder private var content: some View {
        if model.bulk.count > 0 {
            BulkSummary()
        } else if let detail = model.readerDetail {
            ConversationReader(detail: detail)
                .id(detail.id)
        } else if model.cursorID != nil {
            Color.clear
        } else {
            EmptyState(title: "Nothing open",
                       message: "Choose a conversation, or move through the list with J and K.",
                       hints: [("Next conversation", model.shortcuts.tokens(.next)), ("Search", model.shortcuts.tokens(.search)), ("Commands", model.shortcuts.tokens(.palette))].filter { !$0.1.isEmpty })
        }
    }
}

private struct ReaderToolbar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.xxs) {
            if model.focusMode || !model.sidebarVisible {
                Spacer().frame(width: Metrics.trafficLightsWidth - Space.s)
            }
            if model.focusMode {
                IconButton(.unfocus, label: "Back to list", shortcut: ["esc"]) { model.perform(.back) }
            } else {
                IconButton(.focus, label: "Focused reading", shortcut: ["return"]) { model.perform(.open) }
                    .disabled(model.cursorID == nil)
                if !model.sidebarVisible {
                    IconButton(.sidebar, label: "Show sidebar", shortcut: ["ctrl", "cmd", "s"]) { model.perform(.toggleSidebar) }
                }
            }
            Spacer(minLength: Space.s)
            group {
                tool(.archive)
                tool(.trash)
                tool(.toggleStar, active: model.targetsAreStarred, icon: model.targetsAreStarred ? .starFilled : .starred)
                tool(.toggleUnread, icon: model.targetsAreUnread ? .markRead : .markUnread)
            }
            Rectangle().fill(Palette.rule).frame(width: 1, height: 16).padding(.horizontal, Space.xs)
            group {
                tool(.reply)
                tool(.replyAll)
                tool(.forward)
            }
            Rectangle().fill(Palette.rule).frame(width: 1, height: 16).padding(.horizontal, Space.xs)
            IconButton(.compose, label: "New message", shortcut: model.shortcuts.tokens(.compose)) { model.perform(.compose) }
        }
        .padding(.horizontal, Space.s)
        .frame(height: Metrics.paneHeaderHeight)
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Space.xxs) { content() }
    }

    private func tool(_ command: Command, active: Bool = false, icon: CentralIcon? = nil) -> some View {
        IconButton(icon ?? command.icon, label: command.title(in: model), shortcut: model.shortcuts.tokens(command), isActive: active) {
            model.perform(command)
        }
        .disabled(!model.canPerform(command))
        .opacity(model.canPerform(command) ? 1 : 0.35)
    }
}

private struct ConversationReader: View {
    @Environment(AppModel.self) private var model
    let detail: ConversationDetail

    var body: some View {
        let s = detail.summary
        let account = model.account(s.accountID)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: Space.m) {
                    Text(s.subject)
                        .font(model.focusMode ? TypeScale.displayLarge : TypeScale.display)
                        .foregroundStyle(Palette.ink)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: Space.s) {
                        if let account {
                            HStack(spacing: 5) {
                                Circle().fill(Palette.hue(account.hue)).frame(width: 6, height: 6)
                                Text(account.displayName).font(TypeScale.caption).foregroundStyle(Palette.inkSecondary)
                            }
                        }
                        ForEach(s.labelIDs, id: \.self) { id in
                            if let mb = model.mailbox(s.accountID, id) {
                                LabelPill(mb.name, hue: mb.hue ?? 7)
                            }
                        }
                        if s.messageCount > 1 {
                            Text("\(s.messageCount) messages").font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
                        }
                        if let badge = model.badges[s.id] {
                            OperationBadge(badge, compact: false)
                        }
                    }
                }
                .padding(.top, Space.l)
                .padding(.bottom, Space.xl)

                ForEach(Array(detail.messages.enumerated()), id: \.element.id) { index, message in
                    let expanded = model.expandedMessages.contains(message.id) || index == detail.messages.count - 1
                    if index > 0 { Rectangle().fill(Palette.rule).frame(height: 1) }
                    if expanded {
                        MessageCard(message: message, conversation: s, collapsible: index != detail.messages.count - 1)
                    } else {
                        CollapsedMessage(message: message)
                    }
                }
                QuickReply()
                    .padding(.top, Space.xl)
                    .padding(.bottom, Space.xxxl)
            }
            .frame(maxWidth: Metrics.readingMeasure, alignment: .leading)
            .padding(.horizontal, Space.xxl)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.automatic)
    }
}

private struct CollapsedMessage: View {
    @Environment(AppModel.self) private var model
    let message: MessageDetail
    @State private var hovering = false

    var body: some View {
        Button { withMotion(.quick) { model.toggleExpanded(message.id) } } label: {
            HStack(spacing: Space.m) {
                Avatar(message.from.displayName, size: 24)
                Text(message.from.displayName)
                    .font(TypeScale.bodyMedium)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .fixedSize()
                Text(message.preview)
                    .font(TypeScale.callout)
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)
                Spacer(minLength: Space.s)
                Text(Formatting.listDate(message.date))
                    .font(TypeScale.mono)
                    .foregroundStyle(Palette.inkTertiary)
                    .fixedSize()
            }
            .padding(.vertical, Space.m)
            .padding(.horizontal, Space.s)
            .background(hovering ? Palette.hover : .clear, in: .central(Radius.s))
            .padding(.horizontal, -Space.s)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Message from \(message.from.displayName), \(Formatting.readerDate(message.date)). \(message.preview)")
        .accessibilityHint("Expands the message")
    }
}

private struct MessageCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let message: MessageDetail
    let conversation: ConversationSummary
    let collapsible: Bool
    @State private var bodyHeight: CGFloat = 80

    private var bodyInset: CGFloat { 32 + Space.m }

    var body: some View {
        let imagesAllowed = model.imagesAllowed.contains(conversation.id)
        VStack(alignment: .leading, spacing: Space.l) {
            header
            if message.hasRemoteContent && !imagesAllowed {
                RemoteContentNotice()
                    .padding(.leading, bodyInset)
            }
            MessageWebView(html: message.html, allowRemote: imagesAllowed, designed: message.isDesigned,
                           dark: colorScheme == .dark, height: $bodyHeight,
                           onLoad: { [id = conversation.id] in model.readerContentReady(id) })
                .frame(height: bodyHeight)
                .padding(message.isDesigned ? Space.s : 0)
                .background {
                    if message.isDesigned {
                        RoundedRectangle.central(Radius.l).fill(Color.white)
                            .overlay { RoundedRectangle.central(Radius.l).strokeBorder(Palette.rule, lineWidth: 1) }
                    }
                }
                .padding(.leading, message.isDesigned ? 0 : bodyInset)
            if !message.attachments.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 196), spacing: Space.s)], alignment: .leading, spacing: Space.s) {
                    ForEach(message.attachments) { a in
                        AttachmentTile(attachment: a)
                    }
                }
                .padding(.leading, bodyInset)
            }
        }
        .padding(.vertical, Space.l)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Avatar(message.from.displayName, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(message.from.displayName)
                        .font(TypeScale.bodyStrong)
                        .foregroundStyle(Palette.ink)
                    Text(message.from.email)
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkTertiary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    Spacer(minLength: Space.s)
                    Text(Formatting.readerDate(message.date))
                        .font(TypeScale.mono)
                        .foregroundStyle(Palette.inkTertiary)
                        .fixedSize()
                }
                Text(recipientLine)
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
            }
        }
        .contentShape(.rect)
        .onTapGesture { if collapsible { withMotion(.quick) { model.toggleExpanded(message.id) } } }
        .accessibilityElement(children: .combine)
    }

    private var recipientLine: String {
        let me = model.account(conversation.accountID)?.emailAddress.lowercased()
        func name(_ p: Person) -> String { p.email.lowercased() == me ? "me" : p.displayName }
        var line = "to " + message.to.map(name).joined(separator: ", ")
        if !message.cc.isEmpty { line += "  ·  cc " + message.cc.map(name).joined(separator: ", ") }
        return line
    }
}

/// Remote images are blocked by default; this says so without alarm and
/// offers the one action.
private struct RemoteContentNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.s) {
            Icon(.imageBlocked, size: 11).foregroundStyle(Palette.inkTertiary)
            Text("Remote images are off, so the sender can't see when you open this.")
                .font(TypeScale.caption)
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(2)
            Spacer(minLength: Space.s)
            Button { model.loadImages() } label: {
                HStack(spacing: 5) {
                    Text("Load images")
                    KeyCombo(model.shortcuts.tokens(.loadImages), style: model.shortcuts.style(.loadImages))
                }
            }
            .buttonStyle(.central(.secondary, size: .small))
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.xs)
        .padding(.vertical, Space.xs)
        .background(Palette.sunken.opacity(0.6), in: .central(Radius.m))
    }
}

private struct AttachmentTile: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentSummary
    @State private var hovering = false

    var body: some View {
        let state = model.downloads[attachment.id] ?? .notDownloaded
        Button { model.download(attachment) } label: {
            HStack(spacing: Space.s) {
                ZStack {
                    RoundedRectangle.central(Radius.s).fill(Palette.sunken)
                    Text(ext)
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Palette.inkSecondary)
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .font(TypeScale.calloutStrong)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(statusLine(state))
                        .font(TypeScale.mono)
                        .foregroundStyle(isFailed(state) ? Palette.brick : Palette.inkTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                trailing(state)
            }
            .padding(Space.s)
            .background(hovering ? Palette.hover : Palette.surface, in: .central(Radius.m))
            .overlay { RoundedRectangle.central(Radius.m).strokeBorder(Palette.rule, lineWidth: 1) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(attachment.filename), \(Formatting.bytes(attachment.byteCount))")
        .accessibilityValue(statusLine(state))
        .accessibilityHint(isDownloaded(state) ? "Shows the file in Finder" : "Downloads the attachment")
    }

    private var ext: String {
        let e = (attachment.filename as NSString).pathExtension.uppercased()
        return e.isEmpty ? "FILE" : String(e.prefix(4))
    }

    private func statusLine(_ state: AttachmentDownload) -> String {
        switch state {
        case .notDownloaded: Formatting.bytes(attachment.byteCount)
        case .downloading(let f): "\(Int(f * 100))% of \(Formatting.bytes(attachment.byteCount))"
        case .downloaded: "Downloaded · \(Formatting.bytes(attachment.byteCount))"
        case .failed(let reason): reason
        }
    }

    private func isFailed(_ s: AttachmentDownload) -> Bool { if case .failed = s { true } else { false } }
    private func isDownloaded(_ s: AttachmentDownload) -> Bool { if case .downloaded = s { true } else { false } }

    @ViewBuilder private func trailing(_ state: AttachmentDownload) -> some View {
        switch state {
        case .notDownloaded, .failed:
            Icon(.download, size: 13).foregroundStyle(hovering ? Palette.ink : Palette.inkTertiary)
        case .downloading(let f):
            ZStack {
                Circle().stroke(Palette.rule, lineWidth: 2)
                Circle().trim(from: 0, to: f).stroke(Palette.marigold, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            .padding(.trailing, 2)
        case .downloaded:
            Icon(.reveal, size: 13).foregroundStyle(Palette.sage)
        }
    }
}

/// The reply affordance at the end of a thread. Clicking it is the same as R.
private struct QuickReply: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    private static let actions: [(title: String, command: Command)] = [
        ("Reply", .reply), ("Reply all", .replyAll), ("Forward", .forward),
    ]

    /// How much each button shows; the widest layout that fits wins, so labels never wrap
    /// mid-word in a narrow reader (the default three-pane window leaves it ~370 pt).
    private enum Density { case full, titles, compact }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.full)
            row(.titles)
            row(.compact)
        }
        .padding(.leading, 32 + Space.m)
    }

    private func row(_ density: Density) -> some View {
        HStack(spacing: density == .compact ? Space.xs : Space.s) {
            ForEach(Self.actions, id: \.title) { replyButton($0.title, $0.command, density) }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func replyButton(_ title: String, _ command: Command, _ density: Density) -> some View {
        let keys = model.shortcuts.tokens(command)
        return Button { model.perform(command) } label: {
            HStack(spacing: 6) {
                Icon(command.icon, size: 11)
                if density != .compact {
                    Text(title).lineLimit(1)
                }
                if density != .titles, !keys.isEmpty {
                    KeyCombo(keys, style: model.shortcuts.style(command))
                }
            }
            .fixedSize()
        }
        .buttonStyle(.central(.secondary))
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct BulkSummary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Space.l) {
            Text("\(model.bulk.count) conversation\(model.bulk.count == 1 ? "" : "s") selected")
                .font(TypeScale.display)
                .foregroundStyle(Palette.ink)
                .contentTransition(.numericText())
            VStack(alignment: .leading, spacing: Space.s) {
                ShortcutHint("Archive", keys: model.shortcuts.tokens(.archive))
                ShortcutHint("Move to trash", keys: model.shortcuts.tokens(.trash))
                ShortcutHint("Star", keys: model.shortcuts.tokens(.toggleStar))
                ShortcutHint("Mark as read or unread", keys: model.shortcuts.tokens(.toggleUnread))
                ShortcutHint("Select all", keys: model.shortcuts.tokens(.selectAll), style: model.shortcuts.style(.selectAll))
                ShortcutHint("Clear selection", keys: model.shortcuts.tokens(.clearSelection))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
