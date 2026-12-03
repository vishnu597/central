import CentralDesign
import CentralMail
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            header
            PaletteLauncher()
                .padding(.horizontal, Space.m)
                .padding(.bottom, Space.s)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(AppModel.unifiedRoles, id: \.self) { role in
                        SidebarRow(scope: .unified(role), icon: AppModel.icon(for: role), title: AppModel.unifiedTitle(role),
                                   count: role == .inbox ? model.unreadCount(.unified(role)) : nil)
                    }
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

    private var header: some View {
        HStack(spacing: Space.xxs) {
            Spacer(minLength: Metrics.trafficLightsWidth)
            IconButton(.sidebar, label: "Hide sidebar", shortcut: ["ctrl", "cmd", "s"]) { model.perform(.toggleSidebar) }
            IconButton(.compose, label: "New message", shortcut: model.shortcuts.tokens(.compose)) { model.perform(.compose) }
        }
        .padding(.horizontal, Space.s)
        .frame(height: Metrics.paneHeaderHeight)
    }
}

/// Looks like a field, opens the command palette. The one obvious door into
/// every action and mailbox.
private struct PaletteLauncher: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        Button { model.perform(.palette) } label: {
            HStack(spacing: Space.s) {
                Icon(.search, size: 11).foregroundStyle(Palette.inkTertiary)
                Text("Go to or do anything")
                    .font(TypeScale.callout)
                    .foregroundStyle(Palette.inkTertiary)
                Spacer(minLength: 0)
                KeyCombo(model.shortcuts.tokens(.palette), style: model.shortcuts.style(.palette))
            }
            .padding(.leading, Space.s)
            .padding(.trailing, 5)
            .frame(height: 28)
            .background(hovering ? Palette.hover : Palette.sunken.opacity(0.55), in: .central(Radius.m))
            .overlay { RoundedRectangle.central(Radius.m).strokeBorder(Palette.rule, lineWidth: 0.5) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Command palette")
        .accessibilityHint("Shortcut Command K")
    }
}

private struct AccountSection: View {
    @Environment(AppModel.self) private var model
    let account: Account
    @State private var hovering = false
    @State private var confirmingRemoval = false

    private var collapsed: Bool { model.collapsedAccounts.contains(account.id) }
    private var needsReconnect: Bool { model.needsReconnect.contains(account.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button {
                withMotion(.quick) {
                    if collapsed { model.collapsedAccounts.remove(account.id) } else { model.collapsedAccounts.insert(account.id) }
                }
            } label: {
                HStack(spacing: Space.s) {
                    Circle().fill(Palette.hue(account.hue)).frame(width: 7, height: 7).frame(width: 18)
                    // The provider tag gives way before the account name does.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.s) { accountName; ProviderTag(account.provider.displayName) }
                        accountName
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.inkTertiary)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .opacity(hovering || collapsed ? 1 : 0)
                }
                .padding(.leading, Space.m)
                .padding(.trailing, Space.s + 2)
                .frame(height: 24)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .padding(.top, Space.l)
            .accessibilityLabel("\(account.displayName), \(account.provider.displayName), \(account.emailAddress)")
            .accessibilityValue((collapsed ? "Collapsed" : "Expanded") + (needsReconnect ? ", needs reconnecting" : ""))
            .help(needsReconnect ? "\(account.emailAddress) — sign in again to resume syncing" : account.emailAddress)
            .contextMenu {
                if model.connector != nil {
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

            if !collapsed {
                ForEach(model.primaryMailboxes(account.id)) { mb in
                    SidebarRow(mailbox: mb)
                }
                if model.moreExpanded.contains(account.id) {
                    ForEach(model.secondaryMailboxes(account.id)) { mb in
                        SidebarRow(mailbox: mb)
                    }
                }
                MoreToggle(account: account)
                let user = model.userMailboxes(account.id)
                if !user.isEmpty {
                    SectionLabel(account.provider == .gmail ? "Labels" : "Folders")
                        .padding(.top, Space.xs)
                    ForEach(user) { mb in
                        SidebarRow(mailbox: mb)
                    }
                }
            }
        }
    }
}

extension AccountSection {
    fileprivate var accountName: some View {
        Text(account.displayName)
            .font(TypeScale.calloutStrong)
            .foregroundStyle(Palette.inkSecondary)
            .lineLimit(1)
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
                Icon(.more, size: 12).foregroundStyle(Palette.inkTertiary)
                Text(expanded ? "Less" : "More")
                    .font(TypeScale.callout)
                    .foregroundStyle(hovering ? Palette.inkSecondary : Palette.inkTertiary)
                Spacer()
            }
            .padding(.leading, Space.m)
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
    let icon: CentralIcon
    let title: String
    let count: Int?
    let tint: Color?
    let depth: Int
    @State private var hovering = false

    init(scope: MailboxScope, icon: CentralIcon, title: String, count: Int?, tint: Color? = nil, depth: Int = 0) {
        self.scope = scope
        self.icon = icon
        self.title = title
        self.count = count
        self.tint = tint
        self.depth = depth
    }

    init(mailbox mb: Mailbox) {
        let showsCount = [.inbox, .label, .folder, .spam, .important].contains(mb.role)
        self.init(scope: .mailbox(mb.accountID, mb.id), icon: AppModel.icon(for: mb.role), title: mb.name,
                  count: showsCount ? mb.unreadCount : nil,
                  tint: mb.role == .label ? mb.hue.map(Palette.hue) : nil, depth: mb.depth)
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
                    ProgressRule("Syncing older mail",
                                 detail: "\(Formatting.count(sync.indexed)) of \(Formatting.count(sync.total)) messages",
                                 fraction: sync.fraction)
                } else if let index = model.searchIndexing {
                    ProgressRule("Indexing for search",
                                 detail: "\(Formatting.count(index.indexed)) of \(Formatting.count(index.total)) messages",
                                 fraction: index.fraction)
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
