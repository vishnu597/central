import CentralDesign
import CentralMail
import SwiftUI

struct ConversationListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            header
            if !model.bulk.isEmpty {
                BulkBar()
            }
            list
        }
        .background(Palette.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversations")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(model.scopeTitle)
                    .font(TypeScale.place)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(model.scopeSubtitle)
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)
                Spacer(minLength: Space.s)
                Text(countLine)
                    .font(TypeScale.mono)
                    .foregroundStyle(Palette.inkTertiary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }
            SearchField()
        }
        .padding(.leading, model.sidebarVisible ? Space.l : Metrics.trafficLightsWidth + Space.s)
        .padding(.trailing, Space.l)
        .padding(.top, 15)
        .padding(.bottom, Space.m)
    }

    private var countLine: String {
        if model.isSearching {
            guard let results = model.searchResults else { return "…" }
            let ms = model.searchElapsed.map { d -> String in
                let v = Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
                return " · \(Int(v.rounded())) ms"
            } ?? ""
            return "\(Formatting.count(results.count)) found\(ms)"
        }
        let unread = model.unreadCount(model.scope)
        return unread > 0 ? "\(Formatting.count(unread)) unread" : Formatting.count(model.conversations.count)
    }

    @ViewBuilder private var list: some View {
        let items = model.visibleConversations
        if items.isEmpty && (model.hasLoadedList || model.isSearching) && (model.searchResults != nil || !model.isSearching) {
            emptyState
        } else {
            ScrollViewReader { proxy in
                List {
                    ForEach(items) { c in
                        ConversationRow(
                            conversation: c,
                            isCursor: c.id == model.cursorID,
                            paneFocused: model.focusedPane != .sidebar && model.panesHaveKeyboard,
                            isBulk: model.bulk.contains(c.id),
                            bulkMode: !model.bulk.isEmpty,
                            badge: model.badges[c.id],
                            accountHue: model.isUnifiedScope ? model.account(c.accountID)?.hue : nil,
                            me: model.account(c.accountID)?.emailAddress
                        )
                        .id(c.id)
                        .onAppear {
                            model.loadMoreIfNeeded(c.id)
                            model.listRowsAppeared()
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: Space.xs, bottom: 0, trailing: Space.xs))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, Metrics.conversationRowHeight)
                .onChange(of: model.cursorID) { _, id in
                    guard let id else { return }
                    proxy.scrollTo(id)
                }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        emptyStateContent.onAppear { model.listRowsAppeared() }
    }

    @ViewBuilder private var emptyStateContent: some View {
        if model.isSearching {
            EmptyState(title: "No matches",
                       message: "Nothing in your synced mail matches this search. Remove a filter or try fewer words.",
                       hints: [("Clear search", ["esc"])])
        } else if model.isSnoozedScope {
            EmptyState(title: "Nothing snoozed",
                       message: "Press H on a conversation to set it aside until later. It comes back to the top of your Inbox, unread.",
                       hints: [("Go to Inbox", ["g", "i"])])
        } else {
            EmptyState(title: "\(model.scopeTitle) is clear",
                       message: "New mail appears here as it arrives.",
                       hints: [("New message", model.shortcuts.tokens(.compose)), ("Go to Archive", model.shortcuts.tokens(.goArchive))].filter { !$0.1.isEmpty })
        }
    }
}

struct ConversationRow: View {
    @Environment(AppModel.self) private var model
    let conversation: ConversationSummary
    let isCursor: Bool
    let paneFocused: Bool
    let isBulk: Bool
    let bulkMode: Bool
    let badge: OperationBadgeState?
    let accountHue: Int?
    let me: String?
    @State private var hovering = false

    var body: some View {
        let c = conversation
        HStack(alignment: .top, spacing: 0) {
            ZStack { gutter }
                .frame(width: 20, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(senderLine)
                        .font(c.isUnread ? TypeScale.bodyStrong : TypeScale.bodyMedium)
                        .foregroundStyle(c.isUnread ? Palette.ink : Palette.inkSecondary)
                        .lineLimit(1)
                    if c.messageCount > 1 {
                        Text("\(c.messageCount)")
                            .font(TypeScale.mono)
                            .foregroundStyle(Palette.inkTertiary)
                    }
                    Spacer(minLength: Space.xs)
                    if let badge { OperationBadge(badge) }
                    if c.hasAttachments {
                        Icon(.attachment, size: 10).foregroundStyle(Palette.inkTertiary)
                    }
                    if c.isStarred {
                        Icon(.starFilled, size: 10).foregroundStyle(Palette.marigold)
                    }
                    if let accountHue {
                        Circle().fill(Palette.hue(accountHue)).frame(width: 5, height: 5)
                    }
                    if let until = c.snoozedUntil {
                        Icon(.snoozed, size: 10).foregroundStyle(Palette.marigoldInk)
                        Text(Formatting.listDate(until))
                            .font(TypeScale.mono)
                            .foregroundStyle(Palette.marigoldInk)
                            .fixedSize()
                            .help("Snoozed until \(Formatting.later(until))")
                    } else {
                        Text(Formatting.listDate(c.date))
                            .font(TypeScale.mono)
                            .foregroundStyle(c.isUnread ? Palette.ink : Palette.inkTertiary)
                            .fixedSize()
                    }
                }
                (Text(c.subject).foregroundColor(c.isUnread ? Palette.ink : Palette.inkSecondary)
                    .font(c.isUnread ? TypeScale.calloutStrong : TypeScale.callout)
                 + Text("  " + c.snippet).foregroundColor(Palette.inkTertiary).font(TypeScale.callout))
                    .lineLimit(1)
            }
        }
        .padding(.leading, Space.xs)
        .padding(.trailing, Space.m)
        .padding(.top, 10)
        .frame(height: Metrics.conversationRowHeight, alignment: .top)
        .background(CursorRowBackground(RowState(isCursor: isCursor, paneFocused: paneFocused, isBulkSelected: isBulk, isHovered: hovering)))
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) {
            model.select(c.id)
            model.perform(.open)
        }
        .simultaneousGesture(TapGesture().onEnded {
            if NSEvent.modifierFlags.contains(.command) {
                if model.bulk.contains(c.id) { model.bulk.remove(c.id) } else { model.bulk.insert(c.id) }
            } else {
                model.select(c.id)
            }
        })
        .contextMenu { RowMenu(id: c.id) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isCursor ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: "Archive") { model.perform(.archive, on: [c.id], label: "Archived") }
        .accessibilityAction(named: c.isStarred ? "Unstar" : "Star") { model.perform(.setStarred(!c.isStarred), on: [c.id], label: c.isStarred ? "Unstarred" : "Starred") }
    }

    @ViewBuilder private var gutter: some View {
        Color.clear
        if bulkMode {
            Icon(isBulk ? .selected : .select, size: 11)
                .foregroundStyle(isBulk ? Palette.marigoldInk : Palette.inkTertiary)
                .frame(width: 20, height: 16)
        } else if conversation.isUnread {
            Circle().fill(Palette.marigold).frame(width: 7, height: 7)
        }
    }

    private var senderLine: String {
        let c = conversation
        let names = c.participants.map { p in p.email.lowercased() == me?.lowercased() ? "me" : (c.messageCount > 1 ? p.firstName : p.displayName) }
        var seen = Set<String>()
        let unique = names.filter { seen.insert($0).inserted }
        if unique == ["me"], let to = c.participants.dropFirst().first { return "To: " + to.displayName }
        return unique.prefix(3).joined(separator: ", ")
    }

    private var accessibilityText: String {
        let c = conversation
        var parts: [String] = []
        if c.isUnread { parts.append("Unread") }
        parts.append(senderLine)
        parts.append(c.subject)
        if c.messageCount > 1 { parts.append("\(c.messageCount) messages") }
        if c.isStarred { parts.append("Starred") }
        if c.hasAttachments { parts.append("Has attachments") }
        parts.append(Formatting.readerDate(c.date))
        if let until = c.snoozedUntil { parts.append("Snoozed until \(Formatting.later(until))") }
        if let badge {
            switch badge {
            case .pending: parts.append("Syncing")
            case .queued: parts.append("Queued")
            case .failed(let r): parts.append("Failed: \(r)")
            }
        }
        if isBulk { parts.append("Selected") }
        return parts.joined(separator: ", ")
    }
}

private struct RowMenu: View {
    @Environment(AppModel.self) private var model
    let id: ConversationKey

    var body: some View {
        let c = model.visibleConversations.first { $0.id == id }
        Button("Archive") { model.perform(.archive, on: [id], label: "Archived") }
        Button("Snooze…") { model.select(id); model.perform(.snooze) }
        if c?.snoozedUntil != nil {
            Button("Unsnooze") { model.perform(.unsnooze, on: [id], label: "Moved back to Inbox") }
        }
        Button("Move to trash") { model.perform(.trash, on: [id], label: "Moved to trash") }
        Divider()
        Button(c?.isStarred == true ? "Unstar" : "Star") {
            let star = !(c?.isStarred ?? false)
            model.perform(.setStarred(star), on: [id], label: star ? "Starred" : "Unstarred")
        }
        Button(c?.isUnread == true ? "Mark as read" : "Mark as unread") {
            let unread = !(c?.isUnread ?? false)
            model.perform(.setUnread(unread), on: [id], label: unread ? "Marked as unread" : "Marked as read")
        }
        Divider()
        Button(model.bulk.contains(id) ? "Deselect" : "Select") {
            if model.bulk.contains(id) { model.bulk.remove(id) } else { model.bulk.insert(id) }
        }
        Divider()
        Button("Report spam") { model.perform(.markSpam, on: [id], label: "Reported as spam") }
    }
}

/// Shown while conversations are multi-selected with `x`.
private struct BulkBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.m) {
            Text("\(model.bulk.count) selected")
                .font(TypeScale.calloutStrong)
                .foregroundStyle(Palette.marigoldInk)
                .contentTransition(.numericText())
            Spacer(minLength: 0)
            IconButton(.archive, label: "Archive", shortcut: model.shortcuts.tokens(.archive)) { model.perform(.archive) }
            IconButton(.trash, label: "Move to trash", shortcut: model.shortcuts.tokens(.trash)) { model.perform(.trash) }
            IconButton(.starred, label: "Star", shortcut: model.shortcuts.tokens(.toggleStar)) { model.perform(.toggleStar) }
            IconButton(.markRead, label: "Mark as read or unread", shortcut: model.shortcuts.tokens(.toggleUnread)) { model.perform(.toggleUnread) }
            IconButton(.close, label: "Clear selection", shortcut: model.shortcuts.tokens(.clearSelection)) { model.perform(.clearSelection) }
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.s)
        .frame(height: 36)
        .background(Palette.selectionBulk)
        .topRule()
        .bottomRule()
    }
}
