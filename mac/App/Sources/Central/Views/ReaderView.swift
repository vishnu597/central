import AppKit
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
                       message: "Choose a conversation, or move through the list with J and K.")
        }
    }
}

/// Triage only: the actions you might take at any moment while reading.
/// Responding lives at the end of the thread (`ReplyBar`), and New message
/// lives with the mailbox title, so each action has exactly one place.
private struct ReaderToolbar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.xxs) {
            if model.focusMode {
                // Sits where the sidebar toggle is in the three-pane layout.
                Spacer().frame(width: Metrics.trafficLightsWidth - Space.s)
                IconButton(.unfocus, label: "Back to list", shortcut: model.shortcuts.tokens(.back)) { model.perform(.back) }
            }
            Spacer(minLength: Space.s)
            tool(.archive)
            tool(.trash)
            tool(.snooze)
            tool(.toggleStar, active: model.targetsAreStarred, icon: model.targetsAreStarred ? .starFilled : .starred)
            IconButton(.more, label: "More actions") { showMore() }
                .disabled(!model.canPerform(.toggleUnread))
                .opacity(model.canPerform(.toggleUnread) ? 1 : 0.35)
        }
        .padding(.horizontal, Space.s)
        .frame(height: Metrics.paneHeaderHeight)
    }

    private func tool(_ command: Command, active: Bool = false, icon: CentralIcon? = nil) -> some View {
        IconButton(icon ?? command.icon, label: command.title(in: model), shortcut: model.shortcuts.tokens(command), isActive: active) {
            model.perform(command)
        }
        .disabled(!model.canPerform(command))
        .opacity(model.canPerform(command) ? 1 : 0.35)
    }

    /// The rarely used actions, in a menu at the pointer. An AppKit menu rather
    /// than a SwiftUI `Menu`, which holds up the pane animations around it.
    private func showMore() {
        var commands: [Command?] = [.toggleUnread]
        if model.canPerform(.unsnooze) { commands.append(.unsnooze) }
        commands += [nil, .markSpam]
        let menu = NSMenu()
        for command in commands {
            guard let command else { menu.addItem(.separator()); continue }
            let item = ActionMenuItem(title: command.title(in: model)) { [model] in model.perform(command) }
            item.isEnabled = model.canPerform(command)
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

private struct ConversationReader: View {
    @Environment(AppModel.self) private var model
    let detail: ConversationDetail

    var body: some View {
        let s = detail.summary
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
                    // Labels and categories only; the folder a message sits in is the sidebar's job.
                    let labels = s.labelIDs.compactMap { model.mailbox(s.accountID, $0) }.filter { $0.role == .label }
                    let badge = model.badges[s.id]
                    if !labels.isEmpty || badge != nil {
                        HStack(spacing: Space.s) {
                            ForEach(labels) { mb in
                                LabelPill(mb.name, hue: mb.hue ?? 7)
                            }
                            if let badge {
                                OperationBadge(badge, compact: false)
                            }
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
                ReplyBar(detail: detail)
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
                Text(message.from.displayName)
                    .font(TypeScale.bodyMedium)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
                Text(message.preview)
                    .font(TypeScale.callout)
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)
                Spacer(minLength: Space.s)
                Text(Formatting.listDate(message.date))
                    .font(TypeScale.figure)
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

    /// The body lines up with the sender's name; no avatar column.
    private var bodyInset: CGFloat { 0 }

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
                        .font(TypeScale.figure)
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
            Button("Load images") { model.loadImages() }
                .buttonStyle(.central(.secondary, size: .small))
                .help("Load images  " + model.shortcuts.tokens(.loadImages).map(Keycap.display).joined(separator: " "))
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
                        .font(Typeface.sans.font(9, .semibold))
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
                        .font(TypeScale.figure)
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
                Circle().trim(from: 0, to: f).stroke(Palette.inkSecondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            .padding(.trailing, 2)
        case .downloaded:
            Icon(.reveal, size: 13).foregroundStyle(Palette.sage)
        }
    }
}

/// Where a thread ends, the conversation continues: a quiet field that starts
/// a reply (the same as R), with Reply all and Forward beside it. These are
/// the only reply controls on screen.
private struct ReplyBar: View {
    @Environment(AppModel.self) private var model
    let detail: ConversationDetail
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Space.xs) {
            Button { model.perform(.reply) } label: {
                Text(prompt)
                    .font(TypeScale.body)
                    .foregroundStyle(hovering ? Palette.inkSecondary : Palette.inkTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, Space.m)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .background(Palette.sunken.opacity(hovering ? 1 : 0.6), in: .central(Radius.m))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(tooltip("Reply", .reply))
            .accessibilityLabel(prompt)
            .padding(.trailing, Space.xs)
            if hasOthers {
                quiet("Reply all", .replyAll)
            }
            quiet("Forward", .forward)
        }
    }

    private var last: MessageDetail? { detail.messages.last }

    private var me: String? { model.account(detail.summary.accountID)?.emailAddress.lowercased() }

    /// The latest message's sender, or its first recipient when you sent it.
    private var prompt: String {
        guard let last else { return "Reply" }
        let from = last.from.email.lowercased() == me ? last.to.first : last.from
        return from.map { "Reply to \($0.displayName)" } ?? "Reply"
    }

    /// More than one other person on the latest message.
    private var hasOthers: Bool {
        guard let last else { return false }
        let people = Set(([last.from] + last.to + last.cc).map { $0.email.lowercased() }).subtracting([me ?? ""])
        return people.count > 1
    }

    private func quiet(_ title: String, _ command: Command) -> some View {
        Button(title) { model.perform(command) }
            .buttonStyle(.central(.quiet))
            .fixedSize()
            .help(tooltip(title, command))
    }

    private func tooltip(_ title: String, _ command: Command) -> String {
        let keys = model.shortcuts.tokens(command)
        return keys.isEmpty ? title : "\(title)  \(keys.map(Keycap.display).joined(separator: " "))"
    }
}

private struct BulkSummary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Space.s) {
            Text("\(model.bulk.count) conversation\(model.bulk.count == 1 ? "" : "s") selected")
                .font(TypeScale.display)
                .foregroundStyle(Palette.ink)
                .contentTransition(.numericText())
            Text("Actions in the toolbar apply to all of them.")
                .font(TypeScale.body)
                .foregroundStyle(Palette.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An `NSMenuItem` that runs a closure.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @MainActor @objc private func fire() { run() }
}
