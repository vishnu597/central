import AppKit
import CentralDesign
import CentralMail
import Observation
import SwiftUI

enum Pane: Int, CaseIterable, Sendable {
    case sidebar, list, reader
}

/// A toast on screen. Keyed so a later state of the same thing (an operation,
/// a send) replaces the earlier toast instead of stacking another one.
struct ToastItem: Identifiable {
    let id = UUID()
    var key: String
    var message: String
    var detail: String?
    var tone: ToastTone
    var action: ToastAction?
    var countdown: Double?
    var startedAt: Date = .now
    var lifetime: Double
}

/// The last reversible change, kept so `z` can put it back.
struct UndoEntry {
    /// The operation being undone; the data source reverts it through the sync engine when it can.
    let operation: OperationID
    let action: MailAction
    let ids: [ConversationKey]
    let label: String
    let cursor: ConversationKey?
}

/// All interface state. Lives on the main actor and only ever *awaits* the data
/// source (an actor), so storage, search and sync work never runs here.
@MainActor @Observable
final class AppModel {
    let data: any MailboxDataSource
    /// Developer controls, present only when running on mock data.
    let mock: MockMailboxDataSource?
    /// Real sign-in (CentralAuth). `nil` on mock data, where onboarding is simulated.
    let connector: (any AccountConnecting)?

    // Accounts & mailboxes
    var accounts: [Account] = []
    var mailboxes: [Mailbox] = []
    var syncProgress: [AccountID: SyncProgress] = [:]
    /// Semantic search indexing (background, non-blocking). nil until the index reports.
    var searchIndexProgress: SearchIndexProgress?
    /// Every address each account can send as, primary first, with signatures.
    var identities: [SendIdentity] = []
    /// Accounts whose credentials expired or were revoked; their changes wait for a reconnect.
    var needsReconnect: Set<AccountID> = []
    /// Accounts with a browser sign-in in progress.
    var reconnecting: Set<AccountID> = []
    var isOnline = true
    /// Accounts whose folders and labels are shown. Each account is otherwise a
    /// single sidebar row that opens its inbox.
    var expandedAccounts: Set<AccountID> = []
    /// Accounts whose rarely used mailboxes (Spam, Trash …) are revealed.
    var moreExpanded: Set<AccountID> = []

    // Navigation
    var scope: MailboxScope = .unified(.inbox)
    var sidebarCursor: MailboxScope = .unified(.inbox)
    /// The loaded window of the current mailbox (`window.items`), newest first.
    private(set) var conversations: [ConversationSummary] = []
    var hasLoadedList = false
    /// More rows exist below the loaded window.
    var listHasMore = false
    var cursorID: ConversationKey?
    var bulk: Set<ConversationKey> = []
    var focusedPane: Pane = .list
    var focusMode = false
    var sidebarVisible = true

    // Search
    var searchInput = ""
    var searchTokens: [SearchToken] = []
    var searchResults: [ConversationSummary]?
    var searchElapsed: Duration?
    var searchFocused = false

    // Reader
    var detail: ConversationDetail?
    var imagesAllowed: Set<ConversationKey> = []
    var expandedMessages: Set<MessageID> = []
    var downloads: [AttachmentID: AttachmentDownload] = [:]
    /// Conversations the user explicitly marked unread; the reader won't
    /// silently mark them read again until the cursor leaves.
    var keepUnread: Set<ConversationKey> = []

    // Operations
    var operations: [OperationID: MailOperation] = [:]
    var badges: [ConversationKey: OperationBadgeState] = [:]
    var undoStack: [UndoEntry] = []
    var toasts: [ToastItem] = []
    var silentOperations: Set<OperationID> = []

    // Composer & outbox
    var composer: ComposerModel?
    var outbox: [DraftID: OutboxItem] = [:]

    // Snooze, send later, snippets (AppModel+Later.swift)
    var schedulePicker: SchedulePicker?
    /// Messages waiting for their "Send later" time, for the Scheduled mailbox.
    var scheduledItems: [OutboxItem] = []
    var scheduledCursor: DraftID?
    let snippets = SnippetStore()

    // Overlays
    var paletteVisible = false { didSet { if paletteVisible != oldValue { paletteQuery = ""; paletteIndex = 0 } } }
    var paletteQuery = "" { didSet { if paletteQuery != oldValue { paletteIndex = 0 } } }
    var paletteIndex = 0
    var shortcutsVisible = false
    var onboardingVisible: Bool
    /// First key of a two-key sequence (`g`, `*`).
    var pendingPrefix: KeyStroke?
    /// Every command's effective shortcut: defaults plus the user's overrides.
    let shortcuts: KeyBindingStore

    // Tasks
    @ObservationIgnored private var listToken = UUID()
    @ObservationIgnored private var loadingMore = false
    /// Rows fetched per page. The list never loads a whole mailbox.
    static let pageSize = 200
    /// Keyset-paged slice of the mailbox behind `conversations`.
    @ObservationIgnored private var window = ConversationWindow(pageSize: AppModel.pageSize, prefetchDistance: 100)
    // Signpost intervals for the brief's latency targets (see `Perf`).
    @ObservationIgnored let launchInterval = PerfInterval("Launch")
    @ObservationIgnored private let openInterval = PerfInterval("OpenConversation")
    @ObservationIgnored private let searchInterval = PerfInterval("Search")
    @ObservationIgnored private let actionInterval = PerfInterval("MailboxAction")
    @ObservationIgnored private var firstListRendered = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var markReadTask: Task<Void, Never>?
    @ObservationIgnored private var mailboxRefresh: Task<Void, Never>?
    @ObservationIgnored private var prefixTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledSends: [DraftID: Task<Void, Never>] = [:]
    @ObservationIgnored private var toastTimers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var detailCache: [ConversationKey: ConversationDetail] = [:]
    @ObservationIgnored private var started = false
    /// The operation the "action" (undo) toast describes, so a failure can
    /// replace it instead of leaving a stale "Archived · Undo" on screen.
    @ObservationIgnored private var actionToastOperation: OperationID?

    init(data: any MailboxDataSource, mock: MockMailboxDataSource? = nil, connector: (any AccountConnecting)? = nil,
         shortcuts: KeyBindingStore = KeyBindingStore()) {
        self.data = data
        self.shortcuts = shortcuts
        assert(Command.allCases.allSatisfy { shortcuts.resolver.definition($0.bindingID) != nil },
               "Every Command needs an entry in DefaultKeyBindings")
        self.mock = mock
        self.connector = connector
        self.onboardingVisible = !UserDefaults.standard.bool(forKey: "CentralOnboarded")
        launchInterval.begin()
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        Task {
            async let a = data.accounts()
            async let m = data.mailboxes()
            async let i = data.sendIdentities()
            accounts = await a
            mailboxes = await m
            identities = await i
            // Live data with nothing connected yet: sign-in is the only useful first screen.
            if connector != nil && accounts.isEmpty { onboardingVisible = true }
            await reloadList(resetCursor: true)
            // The sidebar lists Scheduled only while something is waiting to send.
            Task { await refreshScheduled() }
            runLaunchScene()
            WindowSnapshot.runIfRequested { self.panesHaveKeyboard }
        }
        let events = data.events()
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    // MARK: - Derived state

    var visibleConversations: [ConversationSummary] { searchResults ?? conversations }
    var isSearching: Bool { !searchTokens.isEmpty || !searchInput.trimmed.isEmpty }

    var cursorIndex: Int? {
        guard let cursorID else { return nil }
        if let searchResults { return searchResults.firstIndex { $0.id == cursorID } }
        return window.position(of: cursorID)
    }

    var cursorConversation: ConversationSummary? {
        guard let i = cursorIndex else { return nil }
        return visibleConversations[i]
    }

    /// The conversations an action applies to: the bulk selection if there is
    /// one, otherwise the row under the cursor.
    var targets: [ConversationSummary] {
        if !bulk.isEmpty { return visibleConversations.filter { bulk.contains($0.id) } }
        return cursorConversation.map { [$0] } ?? []
    }

    var targetsAreStarred: Bool { !targets.isEmpty && targets.allSatisfy(\.isStarred) }
    var targetsAreUnread: Bool { !targets.isEmpty && targets.allSatisfy(\.isUnread) }
    var cursorIsSelected: Bool { cursorID.map { bulk.contains($0) } ?? false }

    /// Whether keystrokes currently land in the panes (no overlay has them).
    /// Only then does a pane show the marigold cursor.
    var panesHaveKeyboard: Bool { !paletteVisible && composer == nil && !shortcutsVisible && !onboardingVisible }

    var readerDetail: ConversationDetail? {
        guard let detail, detail.id == cursorID else { return nil }
        return detail
    }

    func account(_ id: AccountID) -> Account? { accounts.first { $0.id == id } }

    func mailbox(_ account: AccountID, _ id: String) -> Mailbox? {
        mailboxes.first { $0.accountID == account && $0.id == id }
    }

    var scopeTitle: String {
        if isSearching { return "Search" }
        switch scope {
        case .unified(let role): return Self.unifiedTitle(role)
        case .mailbox(let a, let id): return mailbox(a, id)?.name ?? "Mailbox"
        }
    }

    /// The account a mailbox belongs to; nil where the title already says enough
    /// (unified mailboxes, search, or when there's only one account).
    var scopeSubtitle: String? {
        guard !isSearching, accounts.count > 1, case .mailbox(let a, _) = scope else { return nil }
        return account(a)?.displayName
    }

    var isUnifiedScope: Bool {
        if case .unified = scope { return true }
        return isSearching
    }

    static func unifiedTitle(_ role: MailboxRole) -> String {
        switch role {
        case .inbox: "Inbox"
        case .starred: "Starred"
        case .sent: "Sent"
        case .drafts: "Drafts"
        case .archive: "Archive"
        case .trash: "Trash"
        case .spam: "Spam"
        case .snoozed: "Snoozed"
        case .scheduled: "Scheduled"
        case .important: "Important"
        case .label: "Labels"
        case .folder: "Folders"
        }
    }

    func unreadCount(_ scope: MailboxScope) -> Int {
        switch scope {
        case .unified(let role): mailboxes.filter { $0.role == role }.reduce(0) { $0 + $1.unreadCount }
        case .mailbox(let a, let id): mailbox(a, id)?.unreadCount ?? 0
        }
    }

    static let unifiedRoles: [MailboxRole] = [.inbox, .starred, .snoozed, .sent, .drafts, .scheduled, .archive]

    /// The unified mailboxes the sidebar lists. Scheduled appears only while
    /// something is waiting to send (or while you're looking at it).
    var sidebarUnifiedRoles: [MailboxRole] {
        Self.unifiedRoles.filter { $0 != .scheduled || !scheduledItems.isEmpty || scope == .unified(.scheduled) }
    }

    /// An account's inbox: what its sidebar row opens.
    func inbox(of account: AccountID) -> Mailbox? {
        mailboxes.first { $0.accountID == account && $0.role == .inbox }
    }

    /// Shows or hides an account's folders. Hiding them while the cursor is on
    /// one moves the cursor (and the list) to the account's inbox.
    func setAccountExpanded(_ account: AccountID, _ expanded: Bool) {
        withMotion(.quick) {
            if expanded {
                expandedAccounts.insert(account)
            } else {
                expandedAccounts.remove(account)
                if case .mailbox(let a, let id) = sidebarCursor, a == account, mailbox(a, id)?.role != .inbox,
                   let inbox = inbox(of: account) {
                    go(to: .mailbox(account, inbox.id))
                }
            }
        }
    }

    /// Sidebar order, for keyboard navigation.
    var sidebarScopes: [MailboxScope] {
        var result = sidebarUnifiedRoles.map { MailboxScope.unified($0) }
        for account in accounts {
            if let inbox = inbox(of: account.id) { result.append(.mailbox(account.id, inbox.id)) }
            guard expandedAccounts.contains(account.id) else { continue }
            result += visibleMailboxes(account.id).filter { $0.role != .inbox }.map { .mailbox(account.id, $0.id) }
        }
        return result
    }

    static let secondaryRoles: Set<MailboxRole> = [.snoozed, .important, .spam, .trash]

    func primaryMailboxes(_ account: AccountID) -> [Mailbox] {
        mailboxes.filter { $0.accountID == account && !Self.secondaryRoles.contains($0.role) && !$0.isUserDefined }
    }

    func secondaryMailboxes(_ account: AccountID) -> [Mailbox] {
        mailboxes.filter { $0.accountID == account && Self.secondaryRoles.contains($0.role) }
    }

    func userMailboxes(_ account: AccountID) -> [Mailbox] {
        mailboxes.filter { $0.accountID == account && $0.isUserDefined }
    }

    /// Mailboxes shown in the sidebar, in display order.
    func visibleMailboxes(_ account: AccountID) -> [Mailbox] {
        var result = primaryMailboxes(account)
        if moreExpanded.contains(account) { result += secondaryMailboxes(account) }
        result += userMailboxes(account)
        return result
    }

    var syncOverall: SyncProgress? {
        let all = syncProgress.values
        guard !all.isEmpty, all.contains(where: { !$0.isComplete }) else { return nil }
        return SyncProgress(accountID: AccountID("all"), indexed: all.reduce(0) { $0 + $1.indexed }, total: all.reduce(0) { $0 + $1.total })
    }

    /// Semantic indexing still in progress (nil when caught up or unavailable).
    var searchIndexing: SearchIndexProgress? {
        guard let p = searchIndexProgress, p.total > 0, !p.isComplete else { return nil }
        return p
    }

    var waitingChanges: Int {
        badges.values.filter { $0 == .queued }.count + outbox.values.filter { $0.state == .queued }.count
    }

    var failedSends: [OutboxItem] {
        outbox.values.filter { if case .failed = $0.state { true } else { false } }
    }

    // MARK: - Navigation

    func go(to scope: MailboxScope) {
        if isSearching { clearSearch() }
        self.scope = scope
        sidebarCursor = scope
        // A folder opened from the palette or a shortcut is shown where it lives.
        if case .mailbox(let account, let id) = scope, mailbox(account, id)?.role != .inbox {
            expandedAccounts.insert(account)
            if let mb = mailbox(account, id), Self.secondaryRoles.contains(mb.role) { moreExpanded.insert(account) }
        }
        bulk.removeAll()
        hasLoadedList = false
        Task { await reloadList(resetCursor: true) }
    }

    func goUnified(_ role: MailboxRole) {
        go(to: .unified(role))
        focus(.list)
    }

    func reloadList(resetCursor: Bool = false) async {
        let token = UUID()
        listToken = token
        let scope = self.scope
        let previousIndex = cursorIndex
        // A new scope starts at one page; a refresh re-reads only the rows the user reached.
        let limit = resetCursor ? Self.pageSize : window.refreshLimit
        if isScheduledScope { await refreshScheduled() }
        let page = await data.conversations(in: scope, after: nil, limit: limit)
        guard token == listToken else { return }
        if resetCursor { window.clear() }
        window.reset(with: page)
        let items = window.items
        conversations = items
        listHasMore = window.hasMore
        hasLoadedList = true
        guard searchResults == nil else { return }
        if resetCursor {
            setCursor(items.first?.id)
        } else if let cursorID, !items.contains(where: { $0.id == cursorID }) {
            let i = min(previousIndex ?? 0, max(items.count - 1, 0))
            setCursor(items.isEmpty ? nil : items[i].id)
        }
        bulk = bulk.filter { window.contains($0) }
    }

    /// Called as rows appear and as the cursor moves: records how far the user has reached
    /// and prefetches the next keyset page once that is within `prefetchDistance` of the end.
    func loadMoreIfNeeded(_ id: ConversationKey) {
        guard searchResults == nil else { return }
        guard window.reach(id), !loadingMore, let cursor = window.next else { return }
        loadingMore = true
        let token = listToken, scope = self.scope
        Task {
            defer { loadingMore = false }
            let page = await data.conversations(in: scope, after: cursor, limit: Self.pageSize)
            guard token == listToken, window.next == cursor else { return }
            window.append(page)
            conversations = window.items
            listHasMore = window.hasMore
        }
    }

    /// The first list rows have been laid out. Ends the launch interval once.
    func listRowsAppeared() {
        guard !firstListRendered, hasLoadedList else { return }
        firstListRendered = true
        // Next main-queue turn: after SwiftUI has committed this frame.
        DispatchQueue.main.async { [self] in
            let elapsed = launchInterval.end()
            Perf.log.info("first list rendered: \(elapsed?.milliseconds ?? -1, format: .fixed(precision: 1)) ms since init")
            BenchmarkLaunch.firstListRendered(rows: conversations.count)
            scheduleIdleMemoryLog()
        }
    }

    /// Logs idle memory once the launch work has settled.
    private func scheduleIdleMemoryLog() {
        Task {
            try? await Task.sleep(for: .seconds(BenchmarkLaunch.idleDelay))
            let bytes = Perf.physFootprint() ?? 0
            Perf.signposter.emitEvent("IdleMemory", "phys_footprint \(bytes) bytes")
            Perf.log.info("idle phys_footprint: \(Perf.megabytes(bytes), format: .fixed(precision: 1)) MB")
            BenchmarkLaunch.idleMemory(bytes: bytes)
        }
    }

    /// The reader finished loading a message body of the conversation under the cursor.
    func readerContentReady(_ id: ConversationKey) {
        openInterval.end(id)
    }

    func setCursor(_ id: ConversationKey?) {
        if let old = cursorID, old != id { keepUnread.remove(old) }
        cursorID = id
        loadDetail()
    }

    func moveCursor(_ delta: Int) {
        switch focusedPane {
        case .sidebar:
            let scopes = sidebarScopes
            let i = scopes.firstIndex(of: sidebarCursor) ?? 0
            let next = scopes[min(max(i + delta, 0), scopes.count - 1)]
            sidebarCursor = next
            go(to: next)
            focusedPane = .sidebar
        case .list, .reader:
            let items = visibleConversations
            guard !items.isEmpty else { return }
            let i = cursorIndex ?? -1
            let next = items[min(max(i + delta, 0), items.count - 1)].id
            setCursor(next)
            loadMoreIfNeeded(next)
        }
    }

    func select(_ id: ConversationKey) {
        focus(.list)
        setCursor(id)
    }

    func focus(_ pane: Pane) {
        focusedPane = pane
        if pane != .list { searchFocused = false }
    }

    func cyclePane(_ delta: Int) {
        let panes: [Pane] = focusMode ? [.reader] : (sidebarVisible ? [.sidebar, .list, .reader] : [.list, .reader])
        let i = panes.firstIndex(of: focusedPane) ?? 0
        focus(panes[(i + delta + panes.count) % panes.count])
    }

    // MARK: - Reader

    private func loadDetail() {
        detailTask?.cancel()
        markReadTask?.cancel()
        guard let id = cursorID else { detail = nil; openInterval.end(); return }
        if detail?.id != id, !openInterval.isTiming(id) { openInterval.begin(id) }
        if let cached = detailCache[id], let summary = cursorConversation, cached.messages.count == summary.messageCount {
            var d = cached
            d.summary = summary
            showDetail(d)
            return
        }
        detailTask = Task {
            guard let loaded = try? await data.conversation(id), !Task.isCancelled else { return }
            detailCache[id] = loaded
            if detailCache.count > 64 { detailCache.removeValue(forKey: detailCache.keys.first!) }
            showDetail(loaded)
        }
    }

    private func showDetail(_ d: ConversationDetail) {
        if detail?.id != d.id, let last = d.messages.last { expandedMessages = [last.id] }
        detail = d
        guard d.summary.isUnread, !keepUnread.contains(d.id) else { return }
        let id = d.id
        markReadTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, cursorID == id, cursorConversation?.isUnread == true else { return }
            perform(.setUnread(false), on: [id], label: "Marked as read", silent: true)
        }
    }

    func toggleExpanded(_ message: MessageID) {
        if expandedMessages.contains(message) { expandedMessages.remove(message) } else { expandedMessages.insert(message) }
    }

    func loadImages() {
        guard let id = readerDetail?.id else { return }
        imagesAllowed.insert(id)
    }

    func download(_ attachment: AttachmentSummary) {
        if case .downloaded(let url) = downloads[attachment.id] {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        if case .downloading = downloads[attachment.id] { return }
        downloads[attachment.id] = .downloading(0)
        let stream = data.download(attachment.id)
        Task {
            do {
                for try await state in stream { downloads[attachment.id] = state }
            } catch {
                downloads[attachment.id] = .failed("Download didn't finish. Try again.")
            }
        }
    }

    // MARK: - Mailbox actions

    /// Applies a change to the visible list immediately, then hands it to the
    /// data source's durable queue. The list never waits for the network.
    func perform(_ action: MailAction, on ids: [ConversationKey], label: String, silent: Bool = false) {
        guard !ids.isEmpty else { return }
        actionInterval.begin()
        defer { DispatchQueue.main.async { [actionInterval] in actionInterval.end() } }
        let removes = removesFromView(action)
        let idSet = Set(ids)
        let startIndex = cursorIndex
        let firstSubject = visibleConversations.first { $0.id == ids[0] }?.subject

        if removes {
            if window.remove(idSet) > 0 { conversations = window.items }
            searchResults?.removeAll { idSet.contains($0.id) }
            bulk.subtract(idSet)
            if let cursorID, idSet.contains(cursorID) {
                let items = visibleConversations
                let i = min(startIndex ?? 0, max(items.count - 1, 0))
                setCursor(items.isEmpty ? nil : items[i].id)
            }
        } else {
            mutate(idSet) { c in
                switch action {
                case .setStarred(let v): c.isStarred = v
                case .setUnread(let v): c.isUnread = v
                default: break
                }
            }
        }
        if case .setUnread(true) = action { keepUnread.formUnion(idSet) }

        let op = MailOperation(action: action, conversationIDs: ids)
        operations[op.id] = op
        if silent { silentOperations.insert(op.id) }
        Task {
            await data.enqueue(op)
            if removes { await reloadList() }
        }
        guard !silent else { return }
        if action.inverse != nil {
            undoStack.append(UndoEntry(operation: op.id, action: action, ids: ids, label: label, cursor: removes ? ids.first : cursorID))
            if undoStack.count > 20 { undoStack.removeFirst() }
        }
        let count = ids.count
        let subject = count == 1 ? firstSubject : nil
        actionToastOperation = op.id
        showToast(
            key: "action",
            message: count == 1 ? label : "\(label) · \(count) conversations",
            detail: removes ? subject : nil,
            action: action.inverse == nil ? nil : ToastAction("Undo", key: "z") { [weak self] in self?.undo() },
            countdown: Motion.undoWindow
        )
    }

    private func mutate(_ ids: Set<ConversationKey>, _ change: (inout ConversationSummary) -> Void) {
        window.update(ids, change)
        conversations = window.items
        if searchResults != nil {
            for i in searchResults!.indices where ids.contains(searchResults![i].id) { change(&searchResults![i]) }
        }
        if let d = detail, ids.contains(d.id) { change(&detail!.summary) }
    }

    private func removesFromView(_ action: MailAction) -> Bool {
        let role: MailboxRole? = switch scope {
        case .unified(let r): r
        case .mailbox(let a, let id): mailbox(a, id)?.role
        }
        switch action {
        case .archive: return role != .archive || isSearching
        case .trash: return role != .trash
        case .markSpam: return role != .spam
        case .move: return true
        case .restore, .unarchive: return role == .trash || role == .spam || role == .archive
        case .setStarred(let v): return !v && role == .starred && !isSearching
        case .setUnread, .addLabel, .removeLabel: return false
        case .snooze: return true
        case .unsnooze: return role == .snoozed && !isSearching
        }
    }

    func undo() {
        guard let entry = undoStack.popLast(), let inverse = entry.action.inverse else {
            showToast(key: "action", message: "Nothing to undo", lifetime: 1.6)
            return
        }
        let op = MailOperation(action: inverse, conversationIDs: entry.ids)
        operations[op.id] = op
        if case .setStarred(let v) = inverse { mutate(Set(entry.ids)) { $0.isStarred = v } }
        if case .setUnread(let v) = inverse { mutate(Set(entry.ids)) { $0.isUnread = v } }
        showToast(key: "action", message: "Undid \(entry.label.lowercased())", tone: .success, lifetime: 2)
        Task {
            // Prefer the engine's undo (restores each conversation's prior state, or cancels
            // the change before it ever reaches the server); fall back to the inverse action.
            if await !data.undo(entry.operation) { await data.enqueue(op) }
            await reloadList()
            if let c = entry.cursor, visibleConversations.contains(where: { $0.id == c }) { setCursor(c) }
        }
    }

    func retry(_ id: OperationID) {
        Task { await data.retry(id) }
    }

    // MARK: - Commands

    func canPerform(_ command: Command) -> Bool {
        switch command {
        case .reply, .replyAll, .forward: return readerDetail != nil
        case .archive, .trash, .markSpam, .toggleStar, .toggleUnread: return !targets.isEmpty
        case .toggleSelect: return cursorID != nil
        case .selectAll: return !visibleConversations.isEmpty
        case .clearSelection: return !bulk.isEmpty
        case .undo: return !undoStack.isEmpty
        case .loadImages:
            guard let d = readerDetail else { return false }
            return !imagesAllowed.contains(d.id) && d.messages.contains(where: \.hasRemoteContent)
        case .open: return cursorID != nil && !focusMode
        case .back: return focusMode
        case .snooze: return !targets.isEmpty
        case .unsnooze: return targets.contains { $0.snoozedUntil != nil }
        case .sendLater, .insertSnippet: return composer != nil
        case .devToggleOffline, .devFailNextAction, .devFailNextSend, .devDeliverMail: return mock != nil
        default: return true
        }
    }

    func perform(_ command: Command) {
        guard canPerform(command) else { return }
        let ids = targets.map(\.id)
        switch command {
        case .compose: openComposer(.new)
        case .reply: if let d = readerDetail { openComposer(.reply(d.id)) }
        case .replyAll: if let d = readerDetail { openComposer(.replyAll(d.id)) }
        case .forward: if let d = readerDetail { openComposer(.forward(d.id)) }
        case .sendLater: if let composer { openSendLaterPicker(composer) }
        case .insertSnippet: composer?.openSnippetPicker(target: nil)
        case .manageSnippets: openSnippetSettings()
        case .snooze: openSnoozePicker()
        case .unsnooze: perform(.unsnooze, on: targets.filter { $0.snoozedUntil != nil }.map(\.id), label: "Moved back to Inbox")
        case .goSnoozed: goUnified(.snoozed)
        case .goScheduled: goUnified(.scheduled)
        case .archive: perform(.archive, on: ids, label: "Archived")
        case .trash: perform(.trash, on: ids, label: "Moved to trash")
        case .markSpam: perform(.markSpam, on: ids, label: "Reported as spam")
        case .toggleStar:
            let star = !targetsAreStarred
            perform(.setStarred(star), on: ids, label: star ? "Starred" : "Unstarred")
        case .toggleUnread:
            let unread = !targetsAreUnread
            perform(.setUnread(unread), on: ids, label: unread ? "Marked as unread" : "Marked as read")
        case .toggleSelect:
            guard let id = cursorID else { return }
            if bulk.contains(id) { bulk.remove(id) } else { bulk.insert(id) }
        case .selectAll: bulk = Set(visibleConversations.map(\.id))
        case .clearSelection: bulk.removeAll()
        case .undo: undo()
        case .next: moveCursor(1)
        case .previous: moveCursor(-1)
        case .open:
            if isDraftsScope, let id = cursorID { resumeDraft(id) }
            else { withMotion(.settle) { focusMode = true; focusedPane = .reader } }
        case .back: withMotion(.settle) { focusMode = false; focusedPane = .list }
        case .search: focus(.list); searchFocused = true
        case .palette: paletteVisible.toggle()
        case .focusNextPane: cyclePane(1)
        case .focusPreviousPane: cyclePane(-1)
        case .goInbox: goUnified(.inbox)
        case .goStarred: goUnified(.starred)
        case .goSent: goUnified(.sent)
        case .goDrafts: goUnified(.drafts)
        case .goArchive: goUnified(.archive)
        case .loadImages: loadImages()
        case .toggleFocusMode:
            withMotion(.settle) {
                focusMode.toggle()
                focusedPane = focusMode ? .reader : .list
            }
        case .toggleSidebar: withMotion(.settle) { sidebarVisible.toggle() }
        case .showShortcuts: shortcutsVisible.toggle()
        case .addAccount: showAddAccount()
        case .devToggleOffline:
            let next = !isOnline
            Task { await mock?.setOnline(next) }
        case .devFailNextAction:
            Task { await mock?.failNextOperation() }
            showToast(key: "dev", message: "The next mailbox change will fail", lifetime: 2.5)
        case .devFailNextSend:
            Task { await mock?.failNextSend() }
            showToast(key: "dev", message: "The next message you send will fail", lifetime: 2.5)
        case .devDeliverMail: Task { await mock?.deliverNewMail() }
        case .devShowOnboarding: onboardingVisible = true
        }
    }

    // MARK: - Two-key sequences

    func beginPrefix(_ key: KeyStroke) {
        pendingPrefix = key
        prefixTask?.cancel()
        prefixTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            pendingPrefix = nil
        }
    }

    func endPrefix() {
        prefixTask?.cancel()
        pendingPrefix = nil
    }

    // MARK: - Search

    func searchInputChanged() {
        searchInterval.begin()
        let (tokens, rest) = SearchQuery.extractTokens(from: searchInput)
        if !tokens.isEmpty {
            for t in tokens where !searchTokens.contains(t) { searchTokens.append(t) }
            searchInput = rest
        }
        runSearch()
    }

    func addSearchToken(_ raw: String) {
        if raw.hasSuffix(":") {
            searchInput = (searchInput.trimmed.isEmpty ? "" : searchInput.trimmed + " ") + raw
        } else if let token = SearchQuery.parse(raw).tokens.first, !searchTokens.contains(token) {
            searchTokens.append(token)
            runSearch()
        }
        searchFocused = true
    }

    func removeSearchToken(_ token: SearchToken) {
        searchTokens.removeAll { $0 == token }
        runSearch()
    }

    func removeLastSearchToken() {
        guard !searchTokens.isEmpty else { return }
        searchTokens.removeLast()
        runSearch()
    }

    private func runSearch() {
        searchTask?.cancel()
        guard isSearching else {
            if searchResults != nil {
                searchResults = nil
                searchElapsed = nil
                setCursor(conversations.first?.id)
            }
            return
        }
        let query = SearchQuery(tokens: searchTokens, text: searchInput.trimmed)
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            let clock = ContinuousClock()
            let start = clock.now
            var first = true
            for await results in data.searchUpdates(query, in: nil) {
                guard !Task.isCancelled else { return }
                if first {
                    first = false
                    searchElapsed = start.duration(to: clock.now)
                    searchResults = results
                    bulk.removeAll()
                    setCursor(results.first?.id)
                    // After this frame commits, the first results are on screen.
                    DispatchQueue.main.async { [searchInterval] in searchInterval.end() }
                } else {
                    // Later updates only append below what's shown (the data source keeps the
                    // prefix), so the cursor and any selection stay where they are.
                    searchResults = results
                    if cursorID == nil { setCursor(results.first?.id) }
                }
            }
        }
    }

    func clearSearch() {
        searchTask?.cancel()
        searchInput = ""
        searchTokens = []
        searchResults = nil
        searchElapsed = nil
        searchFocused = false
        setCursor(conversations.first?.id)
    }

    /// Esc in the search field: clear text first, then leave the field.
    func escapeSearch() {
        if isSearching { clearSearch() } else { searchFocused = false }
        focus(.list)
    }

    // MARK: - Composer

    func openComposer(_ mode: ComposeMode) {
        if let composer, !composer.draft.isEmpty { composer.finish() }
        let fallback = accounts.first?.id ?? AccountID("work")
        var draft = ComposeDraft(mode: mode, fromAccountID: fallback)
        if case .new = mode, case .mailbox(let a, _) = scope { draft.fromAccountID = a }
        if let d = readerDetail, mode != .new {
            let summary = d.summary
            draft.fromAccountID = summary.accountID
            let me = account(summary.accountID)?.emailAddress.lowercased()
            let last = d.messages.last(where: { !$0.isFromUser }) ?? d.messages.last
            let base = summary.subject.replacingOccurrences(of: #"^(re|fwd?):\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            switch mode {
            case .reply:
                draft.to = [last?.from.email ?? summary.sender.email]
                draft.subject = "Re: " + base
            case .replyAll:
                draft.to = [last?.from.email ?? summary.sender.email]
                let others = ((last?.to ?? []) + (last?.cc ?? [])).map(\.email)
                draft.cc = Array(Set(others.filter { $0.lowercased() != me && !draft.to.contains($0) })).sorted()
                draft.subject = "Re: " + base
            case .forward:
                draft.subject = "Fwd: " + base
                if let last {
                    draft.body = "\n\n—— Forwarded message ——\nFrom: \(last.from.displayName) <\(last.from.email)>\nDate: \(Formatting.readerDate(last.date))\nSubject: \(summary.subject)\n\n\(last.preview)"
                }
            case .new: break
            }
        }
        // From: the alias the conversation was addressed to, else the account's default.
        var identity = defaultIdentity(for: draft.fromAccountID)
        if let d = readerDetail, mode != .new {
            let addressed = Set(d.messages.flatMap { $0.to + $0.cc }.map { $0.email.lowercased() })
            if let alias = identities(for: draft.fromAccountID).first(where: { addressed.contains($0.address.lowercased()) }) { identity = alias }
        }
        draft.fromAddress = identity.flatMap { $0.isPrimary ? nil : $0.address }
        draft.body = ComposeSignature.insert(identity?.signature ?? "", into: draft.body)
        composer = ComposerModel(draft: draft, data: data, identity: identity)
        paletteVisible = false
    }

    /// Esc or the close button. Non-empty drafts are kept, never lost.
    func closeComposer() {
        guard let composer else { return }
        if composer.draft.isEmpty {
            Task { await data.discardDraft(composer.draft.id) }
        } else {
            composer.finish()
            showToast(key: "draft", message: "Draft saved", detail: composer.draft.subject.isEmpty ? nil : composer.draft.subject, tone: .success, lifetime: 2.4)
        }
        withMotion(.present) { self.composer = nil }
    }

    func discardComposer() {
        guard let composer else { return }
        let draft = composer.draft
        Task { await data.discardDraft(draft.id) }
        withMotion(.present) { self.composer = nil }
        showToast(key: "draft", message: "Draft discarded", action: ToastAction("Undo", key: "z") { [weak self] in
            self?.restoreDraft(draft)
        }, countdown: Motion.undoWindow)
    }

    private func restoreDraft(_ draft: ComposeDraft) {
        composer = ComposerModel(draft: draft, data: data, identity: identity(of: draft))
        composer?.flushSave() // the discard deleted it; save it again
        dismissToast(key: "draft")
    }

    func send(_ composer: ComposerModel) {
        let draft = composer.draft
        guard !draft.to.isEmpty || !draft.cc.isEmpty || !draft.bcc.isEmpty else {
            composer.problem = "Add at least one recipient."
            return
        }
        composer.cancelAutosave()
        withMotion(.present) { self.composer = nil }
        outbox[draft.id] = OutboxItem(draft: draft, state: .scheduled(until: .now.addingTimeInterval(Motion.undoSendWindow)))
        let key = "send-\(draft.id.raw)"
        showToast(key: key, message: isOnline ? "Sending" : "Sending when you're back online",
                  detail: draft.subject.isEmpty ? "(No subject)" : draft.subject, tone: .working,
                  action: ToastAction("Undo", key: "z") { [weak self] in self?.undoSend(draft.id) },
                  countdown: Motion.undoSendWindow, lifetime: Motion.undoSendWindow)
        scheduledSends[draft.id] = Task {
            try? await Task.sleep(for: .seconds(Motion.undoSendWindow))
            guard !Task.isCancelled else { return }
            scheduledSends[draft.id] = nil
            await data.send(draft)
        }
    }

    func undoSend(_ id: DraftID) {
        guard let task = scheduledSends.removeValue(forKey: id), let item = outbox.removeValue(forKey: id) else { return }
        task.cancel()
        dismissToast(key: "send-\(id.raw)")
        composer = ComposerModel(draft: item.draft, data: data, identity: identity(of: item.draft))
    }

    /// The identity a draft is sending from.
    func identity(of draft: ComposeDraft) -> SendIdentity? {
        let own = identities(for: draft.fromAccountID)
        guard let address = draft.fromAddress else { return own.first(where: \.isPrimary) ?? own.first }
        return own.first { $0.matches(address) }
    }

    var pendingUndoSend: DraftID? { scheduledSends.keys.first }

    func retrySend(_ item: OutboxItem) {
        Task { await data.send(item.draft) }
    }

    // MARK: - Onboarding

    /// A real sign-in finished: show the account and its first synced page.
    func accountConnected(_ account: Account) async {
        accounts = await data.accounts()
        mailboxes = await data.mailboxes()
        await reloadList(resetCursor: cursorID == nil)
    }

    func reloadAccounts() async {
        async let a = data.accounts()
        async let m = data.mailboxes()
        async let i = data.sendIdentities()
        let fresh = await a
        accounts = fresh
        mailboxes = await m
        identities = await i
        let ids = Set(fresh.map(\.id))
        needsReconnect.formIntersection(ids)
        expandedAccounts.formIntersection(ids)
        moreExpanded.formIntersection(ids)
        // The list was showing a mailbox of an account that's gone.
        if case .mailbox(let account, _) = scope, !ids.contains(account) { go(to: .unified(.inbox)) }
        if case .mailbox(let account, _) = sidebarCursor, !ids.contains(account) { sidebarCursor = .unified(.inbox) }
    }

    /// Signs the account in again in the browser and resumes its sync and queued changes.
    func reconnect(_ id: AccountID) {
        guard let connector, let account = account(id), !reconnecting.contains(id) else { return }
        reconnecting.insert(id)
        dismissToast(key: "auth-\(id)")
        Task {
            defer { reconnecting.remove(id) }
            do {
                _ = try await connector.reconnect(account)
                needsReconnect.remove(id)
                showToast(key: "auth-\(id)", message: "Reconnected \(account.emailAddress)", detail: "Syncing and sending waiting changes.",
                          tone: .success, lifetime: 3)
                await reloadAccounts()
            } catch {
                if Self.isCancellation(error) { return }
                showToast(key: "auth-\(id)", message: "Couldn't reconnect \(account.emailAddress)", detail: error.localizedDescription,
                          tone: .failure, action: ToastAction("Try again") { self.reconnect(id) }, lifetime: 10)
            }
        }
    }

    /// Removes the account and all of its local data. The caller has already confirmed.
    func removeAccount(_ id: AccountID) {
        guard let account = account(id) else { return }
        if let composer, composer.draft.fromAccountID == id { withMotion(.present) { self.composer = nil } }
        accounts.removeAll { $0.id == id }
        mailboxes.removeAll { $0.accountID == id }
        identities.removeAll { $0.accountID == id }
        conversations.removeAll { $0.accountID == id }
        searchResults?.removeAll { $0.accountID == id }
        syncProgress[id] = nil
        needsReconnect.remove(id)
        if case .mailbox(let a, _) = scope, a == id { go(to: .unified(.inbox)) }
        if let cursorID, cursorID.account == id { setCursor(visibleConversations.first?.id) }
        Task {
            do {
                if let connector { try await connector.remove(id) } else { await mock?.removeAccount(id) }
                showToast(key: "account-\(id)", message: "Removed \(account.emailAddress)",
                          detail: "Its mail and settings were deleted from this Mac.", tone: .success, lifetime: 3)
            } catch {
                showToast(key: "account-\(id)", message: "Couldn't finish removing \(account.emailAddress)",
                          detail: error.localizedDescription, tone: .failure, lifetime: 8)
            }
            await reloadAccounts()
            await reloadList(resetCursor: true)
        }
    }

    func setSignature(_ signature: String?, for identity: SendIdentity) {
        if let i = identities.firstIndex(where: { $0.id == identity.id }) { identities[i].customSignature = signature }
        Task { await data.setSignature(signature, account: identity.accountID, address: identity.address) }
    }

    func identities(for account: AccountID) -> [SendIdentity] {
        let own = identities.filter { $0.accountID == account }
        if !own.isEmpty { return own }
        guard let a = self.account(account) else { return [] }
        return [SendIdentity(accountID: a.id, address: a.emailAddress, displayName: a.displayName, isPrimary: true, isDefault: true)]
    }

    /// The From for a new message on this account: Gmail's default send-as, else the primary.
    func defaultIdentity(for account: AccountID) -> SendIdentity? {
        let own = identities(for: account)
        return own.first(where: \.isDefault) ?? own.first(where: \.isPrimary) ?? own.first
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == "com.apple.AuthenticationServices.WebAuthenticationSession" && ns.code == 1
    }

    /// Shows the connect screen over the inbox so another Gmail or Outlook account can be added.
    func showAddAccount() {
        withMotion(.present) { onboardingVisible = true }
    }

    func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: "CentralOnboarded")
        withMotion(.present) { onboardingVisible = false }
    }

    // MARK: - Toasts

    func showToast(key: String, message: String, detail: String? = nil, tone: ToastTone = .neutral,
                   action: ToastAction? = nil, countdown: Double? = nil, lifetime: Double? = nil) {
        let item = ToastItem(key: key, message: message, detail: detail, tone: tone, action: action,
                             countdown: countdown, lifetime: lifetime ?? countdown ?? 3)
        withMotion(.quick) {
            if let i = toasts.firstIndex(where: { $0.key == key }) {
                toastTimers.removeValue(forKey: toasts[i].id)?.cancel()
                toasts[i] = item
            } else {
                toasts.append(item)
                if toasts.count > 3 { toasts.removeFirst() }
            }
        }
        let id = item.id
        toastTimers[id] = Task {
            try? await Task.sleep(for: .seconds(item.lifetime))
            guard !Task.isCancelled else { return }
            dismissToast(id: id)
        }
    }

    func dismissToast(id: UUID) {
        toastTimers.removeValue(forKey: id)?.cancel()
        withMotion(.quick) { toasts.removeAll { $0.id == id } }
    }

    func dismissToast(key: String) {
        if let t = toasts.first(where: { $0.key == key }) { dismissToast(id: t.id) }
    }

    // MARK: - Events

    private func handle(_ event: MailEvent) {
        switch event {
        case .operation(let id, let state):
            guard let op = operations[id] else { return }
            let silent = silentOperations.contains(id)
            switch state {
            case .pending:
                if !silent { for c in op.conversationIDs { badges[c] = .pending } }
            case .queued:
                for c in op.conversationIDs { badges[c] = .queued }
            case .completed:
                for c in op.conversationIDs where badges[c] != nil { badges[c] = nil }
                operations[id] = nil
                silentOperations.remove(id)
            case .failed(let reason):
                for c in op.conversationIDs { badges[c] = .failed(reason) }
                if actionToastOperation == id {
                    dismissToast(key: "action")
                    actionToastOperation = nil
                }
                showToast(key: "fail-\(id)", message: "Couldn't \(Self.verb(op.action))", detail: reason, tone: .failure,
                          action: ToastAction("Retry") { [weak self] in
                              guard let self else { return }
                              for c in op.conversationIDs { self.badges[c] = .pending }
                              self.retry(id)
                              self.dismissToast(key: "fail-\(id)")
                          }, lifetime: 8)
                undoStack.removeAll { $0.ids == op.conversationIDs && $0.action == op.action }
                Task { await reloadList() }
            }
        case .sync(let p):
            syncProgress[p.accountID] = p
        case .searchIndex(let p):
            searchIndexProgress = p
        case .connectivity(let online):
            withMotion(.quick) { isOnline = online }
            if online {
                let waiting = waitingChanges
                showToast(key: "net", message: "Back online", detail: waiting > 0 ? "Sending \(waiting) waiting change\(waiting == 1 ? "" : "s")" : nil, tone: .success, lifetime: 2.5)
            } else {
                dismissToast(key: "net")
            }
        case .newConversation:
            Task { await reloadList() }
            scheduleMailboxRefresh()
        case .mailboxesChanged:
            scheduleMailboxRefresh()
        case .outbox(let item):
            handleOutbox(item)
        case .conversationsChanged:
            Task { await reloadList() }
            scheduleMailboxRefresh()
        case .authenticationRequired(let id):
            // Every failed sync or send reports this; tell the user once, keep the sidebar badge.
            guard needsReconnect.insert(id).inserted else { return }
            let name = account(id)?.emailAddress ?? "an account"
            showToast(key: "auth-\(id)", message: "Reconnect \(name)", detail: "Changes are saved and will sync after you sign in again.",
                      tone: .failure, action: connector == nil ? nil : ToastAction("Reconnect") { [weak self] in self?.reconnect(id) },
                      lifetime: 12)
        case .accountsChanged:
            Task { await reloadAccounts() }
        case .draftSync(let id, let state):
            handleDraftSync(id, state)
        case .draftChangedElsewhere(let id, let newer, let keptBoth):
            handleDraftChangedElsewhere(id, newer: newer, keptBoth: keptBoth)
        }
    }

    // MARK: - Drafts

    var isDraftsScope: Bool {
        switch scope {
        case .unified(let role): role == .drafts
        case .mailbox(let account, let id): mailbox(account, id)?.role == .drafts
        }
    }

    /// Reopens the draft under the cursor (Return / double-click in Drafts).
    func resumeDraft(_ id: ConversationKey) {
        Task {
            guard let draft = await data.resumeDraft(id) else {
                withMotion(.settle) { focusMode = true; focusedPane = .reader }
                return
            }
            if let composer, composer.id != draft.id, !composer.draft.isEmpty { composer.finish() }
            composer = ComposerModel(resuming: draft, data: data, identity: identity(of: draft))
            paletteVisible = false
        }
    }

    private func handleDraftSync(_ id: DraftID, _ state: DraftSyncState) {
        if let composer, composer.id == id { composer.serverState = state }
        guard let row = conversations.first(where: { $0.id.localDraftID == id })?.id else { return }
        switch state {
        case .savedLocally, .syncing: badges[row] = isOnline ? .pending : .queued
        case .synced: badges[row] = nil
        case .failed(let reason): badges[row] = .failed("Saved on this Mac only: \(reason)")
        }
    }

    /// Last-writer rules live in the outbox; here we only keep an open composer honest:
    /// a clean composer shows the newer version, an edited one keeps its text (both kept).
    private func handleDraftChangedElsewhere(_ id: DraftID, newer: ComposeDraft?, keptBoth: Bool) {
        if let composer, composer.id == id {
            if keptBoth {
                showToast(key: "draft-conflict", message: "Draft edited on another device",
                          detail: "Both versions are kept in Drafts.", tone: .neutral, lifetime: 6)
            } else if let newer, !composer.hasUnsavedEdits {
                composer.replaceContent(newer)
                showToast(key: "draft-conflict", message: "Draft updated from another device", tone: .neutral, lifetime: 3)
            }
        } else if keptBoth {
            showToast(key: "draft-conflict", message: "A draft was edited here and on another device",
                      detail: "Both versions are kept in Drafts.", tone: .neutral, lifetime: 6)
        }
        if isDraftsScope { Task { await reloadList() } }
    }

    private func handleOutbox(_ item: OutboxItem) {
        let key = "send-\(item.id.raw)"
        let subject = item.draft.subject.isEmpty ? "(No subject)" : item.draft.subject
        Task { await refreshScheduled() }
        switch item.state {
        case .scheduledLater:
            // The "Scheduled for …" toast came from `sendLater`; nothing new to say.
            outbox[item.id] = item
        case .scheduled, .sending:
            outbox[item.id] = item
            showToast(key: key, message: "Sending", detail: subject, tone: .working, lifetime: 20)
        case .queued:
            outbox[item.id] = item
            showToast(key: key, message: "Queued in Outbox", detail: "Sends when you're back online", tone: .neutral, lifetime: 4)
        case .sent:
            outbox[item.id] = nil
            showToast(key: key, message: "Sent", detail: subject, tone: .success, lifetime: 2.5)
            Task { await reloadList() }
        case .failed(let reason):
            outbox[item.id] = item
            showToast(key: key, message: "Couldn't send “\(subject)”", detail: reason, tone: .failure,
                      action: ToastAction("Retry") { [weak self] in self?.retrySend(item) }, lifetime: 10)
        }
    }

    private func scheduleMailboxRefresh() {
        mailboxRefresh?.cancel()
        mailboxRefresh = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let fresh = await data.mailboxes()
            guard !Task.isCancelled else { return }
            mailboxes = fresh
        }
    }

    static func verb(_ action: MailAction) -> String {
        switch action {
        case .archive: "archive"
        case .unarchive: "move back to Inbox"
        case .trash: "move to trash"
        case .restore: "restore"
        case .setStarred(let v): v ? "star" : "unstar"
        case .setUnread(let v): v ? "mark as unread" : "mark as read"
        case .move: "move"
        case .snooze: "snooze"
        case .unsnooze: "move back to Inbox"
        case .addLabel: "add the label"
        case .removeLabel: "remove the label"
        case .markSpam: "report spam"
        }
    }
}
