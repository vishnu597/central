import CentralDesign
import CentralMail
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            // Room for the traffic lights and the pinned sidebar toggle (RootView).
            Color.clear.frame(height: Metrics.paneHeaderHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(model.sidebarUnifiedRoles, id: \.self) { role in
                        SidebarRow(scope: .unified(role), icon: AppModel.icon(for: role), title: AppModel.unifiedTitle(role),
                                   count: role == .inbox ? model.unreadCount(.unified(role)) : nil)
                    }
                    Color.clear.frame(height: Space.l)
                    ForEach(model.accounts) { account in
                        AccountSection(account: account)
                    }
                }
                .padding(.horizontal, Space.s)
                .padding(.bottom, Space.l)
            }
            .scrollIndicators(.never)
            SidebarFooter()
        }
        .background {
            ZStack {
                VisualEffectBackground(.sidebar)
                Palette.sidebar
            }
        }
        .contentShape(.rect)
        .simultaneousGesture(TapGesture().onEnded { model.focus(.sidebar) })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mailboxes")
    }
}

/// One account: a single row that opens its inbox, with its folders and labels
/// one disclosure away. Accounts start collapsed so the sidebar lists places,
/// not every folder of every account.
private struct AccountSection: View {
    @Environment(AppModel.self) private var model
    let account: Account
    @State private var hovering = false
    @State private var confirmingRemoval = false

    private var expanded: Bool { model.expandedAccounts.contains(account.id) }
    private var needsReconnect: Bool { model.needsReconnect.contains(account.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            header
                .padding(.top, 1)
                .contextMenu {
                    Button(expanded ? "Hide Folders" : "Show Folders") { toggle() }
                    if model.connector != nil {
                        Divider()
                        Button(model.reconnecting.contains(account.id) ? "Reconnecting…" : "Reconnect…") { model.reconnect(account.id) }
                            .disabled(model.reconnecting.contains(account.id))
                    }
                    Divider()
                    Button("Remove Account…", role: .destructive) { confirmingRemoval = true }
                }
                .accountRemovalConfirmation(account, isPresented: $confirmingRemoval)

            if needsReconnect {
                ReconnectRow(account: account)
            }

            if expanded {
                ForEach(model.primaryMailboxes(account.id).filter { $0.role != .inbox }) { mb in
                    SidebarRow(mailbox: mb, depth: 1, showsIcon: false)
                }
                ForEach(model.userMailboxes(account.id)) { mb in
                    SidebarRow(mailbox: mb, depth: 1, showsIcon: false)
                }
                if model.moreExpanded.contains(account.id) {
                    ForEach(model.secondaryMailboxes(account.id)) { mb in
                        SidebarRow(mailbox: mb, depth: 1, showsIcon: false)
                    }
                }
                if !model.secondaryMailboxes(account.id).isEmpty {
                    MoreToggle(account: account)
                }
            }
        }
    }

    /// The account's row: the arrow shows its folders, the rest opens its inbox.
    @ViewBuilder private var header: some View {
        let inbox = model.inbox(of: account.id)
        let scope = inbox.map { MailboxScope.mailbox(account.id, $0.id) }
        let isCurrent = scope != nil && model.scope == scope && !model.isSearching
        ZStack(alignment: .leading) {
            NavigationRow(icon: nil, title: account.title, count: inbox?.unreadCount,
                          state: RowState(isCursor: isCurrent,
                                          paneFocused: model.focusedPane == .sidebar && model.panesHaveKeyboard,
                                          isHovered: hovering),
                          truncation: .middle)
                .onHover { hovering = $0 }
                .onTapGesture {
                    if let scope { model.go(to: scope); model.focus(.sidebar) } else { toggle() }
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("\(account.title) Inbox, \(account.emailAddress)")
                .accessibilityValue((inbox.map { $0.unreadCount > 0 ? "\($0.unreadCount) unread" : "" } ?? "")
                                    + (needsReconnect ? ", needs reconnecting" : ""))
                .accessibilityAction(named: expanded ? "Hide folders" : "Show folders") { toggle() }
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? Palette.inkSecondary : Palette.inkTertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 18, height: Metrics.sidebarRowHeight)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.leading, Space.m)
            .accessibilityLabel(expanded ? "Hide \(account.title) folders" : "Show \(account.title) folders")
        }
        .help(needsReconnect ? "\(account.emailAddress): sign in again to resume syncing" : account.emailAddress)
    }

    private func toggle() {
        model.setAccountExpanded(account.id, !expanded)
    }
}

private struct MoreToggle: View {
    @Environment(AppModel.self) private var model
    let account: Account
    @State private var hovering = false

    var body: some View {
        let expanded = model.moreExpanded.contains(account.id)
        let names = model.secondaryMailboxes(account.id).map(\.name)
        Button {
            withMotion(.quick) {
                if expanded { model.moreExpanded.remove(account.id) } else { model.moreExpanded.insert(account.id) }
            }
        } label: {
            HStack(spacing: Space.s) {
                Color.clear.frame(width: 18)
                Text(expanded ? "Less" : "More")
                    .font(TypeScale.callout)
                    .foregroundStyle(hovering ? Palette.inkSecondary : Palette.inkTertiary)
                Spacer()
            }
            .padding(.leading, Space.m + 14)
            .frame(height: 22)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(names.joined(separator: ", "))
        .accessibilityLabel(expanded ? "Hide \(names.joined(separator: ", "))" : "Show \(names.joined(separator: ", "))")
    }
}

struct SidebarRow: View {
    @Environment(AppModel.self) private var model
    let scope: MailboxScope
    let icon: CentralIcon?
    let title: String
    let count: Int?
    let tint: Color?
    let depth: Int
    @State private var hovering = false

    init(scope: MailboxScope, icon: CentralIcon?, title: String, count: Int?, tint: Color? = nil, depth: Int = 0) {
        self.scope = scope
        self.icon = icon
        self.title = title
        self.count = count
        self.tint = tint
        self.depth = depth
    }

    /// A mailbox inside an expanded account. Only inboxes, labels and folders
    /// show an unread count; nobody needs to know how much spam is unread.
    init(mailbox mb: Mailbox, depth: Int = 0, showsIcon: Bool = true) {
        let showsCount = [.inbox, .label, .folder].contains(mb.role)
        self.init(scope: .mailbox(mb.accountID, mb.id), icon: showsIcon ? AppModel.icon(for: mb.role) : nil, title: mb.name,
                  count: showsCount ? mb.unreadCount : nil,
                  tint: mb.role == .label ? mb.hue.map(Palette.hue) : nil, depth: depth + mb.depth)
    }

    var body: some View {
        let isCurrent = model.scope == scope && !model.isSearching
        NavigationRow(icon: icon, title: title, count: count, tint: tint,
                      state: RowState(isCursor: isCurrent, paneFocused: model.focusedPane == .sidebar && model.panesHaveKeyboard, isHovered: hovering))
            .padding(.leading, CGFloat(depth) * 14)
            .onHover { hovering = $0 }
            .onTapGesture {
                model.go(to: scope)
                model.focus(.sidebar)
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.go(to: scope) }
    }
}

/// Background work, shown where it never gets in the way: sync progress for
/// older mail, and anything waiting in the outbox.
private struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let failed = model.failedSends
        let queued = model.outbox.values.filter { $0.state == .queued }
        if model.syncOverall != nil || model.searchIndexing != nil || !failed.isEmpty || !queued.isEmpty {
            VStack(alignment: .leading, spacing: Space.m) {
                ForEach(failed) { item in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Icon(.failed, size: 10).foregroundStyle(Palette.brick)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Not sent").font(TypeScale.captionStrong).foregroundStyle(Palette.brick)
                            Text(item.draft.subject.isEmpty ? "(No subject)" : item.draft.subject)
                                .font(TypeScale.caption).foregroundStyle(Palette.inkSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Button("Retry") { model.retrySend(item) }
                            .buttonStyle(.central(.secondary, size: .small))
                    }
                }
                if !queued.isEmpty {
                    HStack(spacing: Space.s) {
                        OperationBadge(.queued)
                        Text("\(queued.count) in Outbox").font(TypeScale.caption).foregroundStyle(Palette.inkSecondary)
                    }
                }
                if let sync = model.syncOverall {
                    ProgressRule("Syncing older mail", fraction: sync.fraction)
                        .help("\(Formatting.count(sync.indexed)) of \(Formatting.count(sync.total)) messages")
                } else if let index = model.searchIndexing {
                    ProgressRule("Indexing for search", fraction: index.fraction)
                        .help("\(Formatting.count(index.indexed)) of \(Formatting.count(index.total)) messages")
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .topRule()
        }
    }
}

/// Shown under an account whose credentials stopped working.
private struct ReconnectRow: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        HStack(spacing: Space.s) {
            Icon(.failed, size: 10).foregroundStyle(Palette.brick).frame(width: 18)
            Text("Signed out").font(TypeScale.caption).foregroundStyle(Palette.brick)
            Spacer(minLength: 0)
            if model.connector != nil {
                Button(model.reconnecting.contains(account.id) ? "Reconnecting…" : "Reconnect") { model.reconnect(account.id) }
                    .buttonStyle(.central(.secondary, size: .small))
                    .disabled(model.reconnecting.contains(account.id))
                    .accessibilityHint("Opens your browser to sign in to \(account.emailAddress) again")
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.s)
        .frame(height: 26)
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// The confirmation before an account and its local data are deleted.
    func accountRemovalConfirmation(_ account: Account, isPresented: Binding<Bool>) -> some View {
        modifier(AccountRemovalConfirmation(account: account, isPresented: isPresented))
    }
}

private struct AccountRemovalConfirmation: ViewModifier {
    @Environment(AppModel.self) private var model
    let account: Account
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.alert("Remove \(account.emailAddress)?", isPresented: $isPresented) {
            Button("Remove", role: .destructive) { model.removeAccount(account.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Central deletes this account's mail, attachments, search index, signatures and anything waiting to send from this Mac, and signs it out. Mail on the \(account.provider.displayName) server isn't touched.")
        }
    }
}
