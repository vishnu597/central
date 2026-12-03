import Foundation

/// In-memory stand-in for the real store + sync engine.
///
/// It behaves like the real thing from the UI's point of view: reads are
/// instant, writes commit locally and then "reach the server" after a short
/// simulated latency, offline changes queue and flush on reconnect, sends are
/// idempotent per draft, and failures roll the local store back.
public actor MockMailboxDataSource: MailboxDataSource {
    // Store
    private var store: [ConversationKey: ConversationSummary] = [:]
    private var order: [ConversationKey] = []
    private var meta: [ConversationKey: Meta] = [:]
    private var details: [ConversationKey: ConversationDetail] = [:]
    private var attachmentNames: [AttachmentID: String] = [:]
    private let mailboxTemplate: [Mailbox]
    private var nextID: Int

    // Sync
    private var online = true
    private var failNextOperation = false
    private var failNextSend = false
    private var queued: [MailOperation] = []
    private var snapshots: [OperationID: [ConversationSummary]] = [:]
    private var failed: [OperationID: MailOperation] = [:]
    private var progress: [AccountID: SyncProgress] = [:]
    private var drafts: [DraftID: ComposeDraft] = [:]
    private var outbox: [DraftID: OutboxItem] = [:]
    private var deliveredDrafts: Set<DraftID> = []
    private var snoozeTimers: [ConversationKey: Task<Void, Never>] = [:]
    private var scheduled: [DraftID: (item: OutboxItem, timer: Task<Void, Never>)] = [:]
    private var backgroundStarted = false
    private var removedAccounts: Set<AccountID> = []
    private var signatures: [String: String] = [:]
    private let conversationCount: Int
    private let buildDate: Date
    private var isBuilt = false

    private let stream: AsyncStream<MailEvent>
    private let continuation: AsyncStream<MailEvent>.Continuation
    /// Simulated round-trip to the provider.
    private let latency: ClosedRange<Double>

    struct Meta: Sendable {
        var kind: MockCorpus.Kind
        var recipients: [Person]
        var attachments: [String]
        var haystack: String
    }

    public init(conversationCount: Int = 6_000, now: Date = .now, latency: ClosedRange<Double> = 0.35...0.9, startsBackgroundActivity: Bool = true) {
        let (stream, continuation) = AsyncStream<MailEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        self.stream = stream
        self.continuation = continuation
        self.latency = latency
        self.mailboxTemplate = MockCorpus.mailboxes()
        self.conversationCount = conversationCount
        self.buildDate = now
        self.nextID = conversationCount + 1
        self.progress = [
            AccountID("work"): SyncProgress(accountID: AccountID("work"), indexed: 6_900, total: 48_210),
            AccountID("home"): SyncProgress(accountID: AccountID("home"), indexed: 6_700, total: 21_904),
            AccountID("harbor"): SyncProgress(accountID: AccountID("harbor"), indexed: 3_100, total: 33_118),
        ]
        if startsBackgroundActivity {
            Task { [weak self] in await self?.startBackgroundActivity() }
        }
    }

    /// The corpus is generated lazily on the actor's executor, so creating the
    /// data source on the main thread at launch costs nothing.
    private func ensureBuilt() {
        guard !isBuilt else { return }
        isBuilt = true
        let built = MockMailboxDataSource.build(count: conversationCount, now: buildDate)
        store = built.store
        order = built.order
        meta = built.meta
    }

    // MARK: - Reads

    public func accounts() -> [Account] { MockCorpus.accounts.filter { !removedAccounts.contains($0.id) } }

    public func mailboxes() -> [Mailbox] {
        ensureBuilt()
        var counts: [String: Int] = [:]
        for c in store.values where c.isUnread {
            for mb in mailboxTemplate where mb.accountID == c.accountID && mb.role != .sent && mb.role != .drafts && mb.role != .trash && mb.role != .archive {
                if belongs(c, to: mb) { counts[key(mb), default: 0] += 1 }
            }
        }
        return mailboxTemplate.filter { !removedAccounts.contains($0.accountID) }.map { mb in
            var m = mb
            m.unreadCount = counts[key(mb)] ?? 0
            return m
        }
    }

    public func conversations(in scope: MailboxScope, after cursor: ListCursor?, limit: Int) -> ConversationPage {
        ensureBuilt()
        let targets = resolve(scope)
        // The mock pages by position in its newest-first order.
        let start = cursor.map { Int($0.token) } ?? 0
        var items: [ConversationSummary] = []
        var index = start
        while index < order.count, items.count < limit {
            if let c = store[order[index]], targets.contains(where: { $0.accountID == c.accountID && belongs(c, to: $0) }) {
                items.append(c)
            }
            index += 1
        }
        return ConversationPage(items: items, next: index < order.count ? ListCursor(date: .distantPast, token: Int64(index)) : nil)
    }

    public func conversation(_ id: ConversationKey) throws -> ConversationDetail {
        ensureBuilt()
        guard let summary = store[id] else { throw MailDataError.notFound }
        if var cached = details[id], cached.messages.count == summary.messageCount {
            cached.summary = summary
            return cached
        }
        let detail = makeDetail(summary)
        details[id] = detail
        return detail
    }

    public func search(_ query: SearchQuery, in scope: MailboxScope?) -> [ConversationSummary] {
        ensureBuilt()
        let names = Dictionary(mailboxTemplate.map { ("\($0.accountID.rawValue)/\($0.id)", $0.name) }, uniquingKeysWith: { a, _ in a })
        let accountsByID = Dictionary(uniqueKeysWithValues: MockCorpus.accounts.map { ($0.id, $0) })
        let targets = scope.map(resolve)
        let now = Date.now
        var results: [ConversationSummary] = []
        for id in order {
            guard let c = store[id], let m = meta[id], let account = accountsByID[c.accountID] else { continue }
            if let targets, !targets.contains(where: { $0.accountID == c.accountID && belongs(c, to: $0) }) { continue }
            // Search excludes spam & trash unless asked for with in:.
            if !query.tokens.contains(where: { $0.key == .in }),
               c.mailboxIDs.contains("SPAM") || c.mailboxIDs.contains("TRASH") || c.mailboxIDs.contains("junkemail") || c.mailboxIDs.contains("deleteditems") { continue }
            var mailboxNames: [String: String] = [:]
            for mbID in c.mailboxIDs { mailboxNames[mbID] = names["\(c.accountID.rawValue)/\(mbID)"] }
            let context = SearchContext(accountEmail: account.emailAddress, accountName: account.displayName,
                                        mailboxNames: mailboxNames, recipients: m.recipients, haystack: m.haystack)
            if query.matches(c, context: context, now: now) { results.append(c) }
        }
        return results
    }

    // MARK: - Writes

    public func enqueue(_ operation: MailOperation) {
        ensureBuilt()
        snapshots[operation.id] = operation.conversationIDs.compactMap { store[$0] }
        apply(operation)
        continuation.yield(.mailboxesChanged)
        if online {
            continuation.yield(.operation(operation.id, .pending))
            deliver(operation)
        } else {
            queued.append(operation)
            continuation.yield(.operation(operation.id, .queued))
        }
    }

    public func retry(_ id: OperationID) {
        guard let op = failed.removeValue(forKey: id) else { return }
        enqueue(op)
    }

    public func saveDraft(_ draft: ComposeDraft) async throws -> Date {
        drafts[draft.id] = draft
        try await Task.sleep(for: .milliseconds(120))
        return .now
    }

    public func discardDraft(_ id: DraftID) { drafts[id] = nil }

    public func send(_ draft: ComposeDraft) {
        guard !deliveredDrafts.contains(draft.id) else { return } // idempotent
        drafts[draft.id] = draft
        if !online {
            publishOutbox(OutboxItem(draft: draft, state: .queued))
            return
        }
        publishOutbox(OutboxItem(draft: draft, state: .sending))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            await self?.finishSend(draft.id)
        }
    }

    public func scheduleSend(_ draft: ComposeDraft, at date: Date) async throws {
        guard !deliveredDrafts.contains(draft.id), scheduled[draft.id] == nil else { return } // idempotent
        drafts[draft.id] = draft
        let item = OutboxItem(draft: draft, state: .scheduledLater(at: date))
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.sendScheduled(draft.id)
        }
        scheduled[draft.id] = (item, timer)
        publishOutbox(item)
    }

    public func scheduledSends() async -> [OutboxItem] {
        scheduled.values.map(\.item).sorted { Self.sendDate($0) < Self.sendDate($1) }
    }

    public func cancelScheduledSend(_ id: DraftID) async -> ComposeDraft? {
        guard let entry = scheduled.removeValue(forKey: id) else { return nil }
        entry.timer.cancel()
        outbox[id] = nil
        return entry.item.draft
    }

    private func sendScheduled(_ id: DraftID) {
        guard let entry = scheduled.removeValue(forKey: id) else { return }
        send(entry.item.draft)
    }

    private static func sendDate(_ item: OutboxItem) -> Date {
        if case .scheduledLater(let at) = item.state { return at }
        return .distantFuture
    }

    public nonisolated func download(_ attachment: AttachmentID) -> AsyncThrowingStream<AttachmentDownload, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let name = await self.attachmentName(attachment)
                for step in 1...14 {
                    try await Task.sleep(for: .milliseconds(80))
                    continuation.yield(.downloading(Double(step) / 14))
                }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Central Attachments", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(name)
                try Data("Mock attachment \(name) from Central.\n".utf8).write(to: url)
                continuation.yield(.downloaded(url))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public nonisolated func events() -> AsyncStream<MailEvent> { stream }

    // MARK: - Developer controls

    // MARK: - Accounts, identities, contacts

    /// The mock's stand-in for signing out: forgets the account's conversations.
    public func removeAccount(_ id: AccountID) {
        ensureBuilt()
        removedAccounts.insert(id)
        for key in store.keys where key.account == id { store[key] = nil; details[key] = nil }
        order.removeAll { $0.account == id }
        continuation.yield(.accountsChanged)
        continuation.yield(.conversationsChanged)
        continuation.yield(.mailboxesChanged)
    }

    public func sendIdentities() -> [SendIdentity] {
        accounts().flatMap { account -> [SendIdentity] in
            var result = [SendIdentity(accountID: account.id, address: account.emailAddress, displayName: MockCorpus.user.name,
                                       isPrimary: true, isDefault: true, providerSignature: "\(MockCorpus.user.name)\n\(account.displayName)")]
            if account.id == AccountID("work") {
                result.append(SendIdentity(accountID: account.id, address: "hello@fieldnote.studio", displayName: "Fieldnote",
                                           providerSignature: "The Fieldnote team"))
            }
            return result.map { identity in
                var identity = identity
                identity.customSignature = signatures[identity.id]
                return identity
            }
        }
    }

    public func setSignature(_ signature: String?, account: AccountID, address: String) {
        signatures[account.rawValue + "|" + address.lowercased()] = signature
    }

    public func contactSuggestions(_ text: String, limit: Int) -> [Person] {
        ensureBuilt()
        let needle = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return [] }
        var counts: [String: (person: Person, count: Int)] = [:]
        let own = Set(MockCorpus.accounts.map { $0.emailAddress.lowercased() })
        for c in store.values {
            for p in c.participants where !own.contains(p.email.lowercased()) {
                let words = (p.name + " " + p.email).lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) })
                guard words.contains(where: { $0.hasPrefix(needle) }) else { continue }
                counts[p.email.lowercased(), default: (p, 0)].count += 1
            }
        }
        return counts.values.sorted { $0.count > $1.count }.prefix(limit).map(\.person)
    }

    public func setOnline(_ isOnline: Bool) {
        guard online != isOnline else { return }
        online = isOnline
        continuation.yield(.connectivity(isOnline: isOnline))
        guard isOnline else { return }
        let flush = queued
        queued.removeAll()
        for op in flush {
            continuation.yield(.operation(op.id, .pending))
            deliver(op)
        }
        for item in outbox.values where item.state == .queued {
            send(item.draft)
        }
    }

    public func isOnline() -> Bool { online }
    public func failNextOperation(_ fail: Bool = true) { failNextOperation = fail }
    public func failNextSend(_ fail: Bool = true) { failNextSend = fail }

    /// Push a new conversation into the work inbox, as if it just arrived.
    public func deliverNewMail(now: Date = .now) {
        ensureBuilt()
        let id = ConversationKey.mock(nextID, AccountID("work"))
        nextID += 1
        var rng = SplitMix64(seed: UInt64(id.mockNumber))
        let sender = rng.pick(MockCorpus.colleagues)
        let subject = rng.pick([
            "Quick check on tomorrow", "Re: Q3 budget — final numbers before Friday", "Copy deck for review",
            "Updated estimate attached", "Lunch Thursday?", "Can you approve this PO?",
        ])
        let snippet = rng.pick(MockCorpus.snippetPool)
        let c = ConversationSummary(id: id, accountID: AccountID("work"), subject: subject, snippet: snippet,
                                    participants: [sender, MockCorpus.user], date: now, messageCount: 1, isUnread: true,
                                    isStarred: false, hasAttachments: false, mailboxIDs: ["INBOX", "ALL"], labelIDs: [],
                                    userReplied: false)
        store[id] = c
        order.insert(id, at: 0)
        meta[id] = Meta(kind: .personal, recipients: [MockCorpus.user], attachments: [], haystack: SearchContext.haystack(for: c, body: ""))
        continuation.yield(.newConversation(c))
        continuation.yield(.mailboxesChanged)
    }

    // MARK: - Internals

    private func key(_ mb: Mailbox) -> String { "\(mb.accountID.rawValue)/\(mb.id)" }

    private func resolve(_ scope: MailboxScope) -> [Mailbox] {
        switch scope {
        case .unified(let role): mailboxTemplate.filter { $0.role == role }
        case .mailbox(let account, let id): mailboxTemplate.filter { $0.accountID == account && $0.id == id }
        }
    }

    private func belongs(_ c: ConversationSummary, to mb: Mailbox) -> Bool {
        guard c.accountID == mb.accountID else { return false }
        let isGmail = MockCorpus.accounts.first { $0.id == c.accountID }?.provider == .gmail
        switch mb.role {
        case .starred:
            return c.isStarred && !c.mailboxIDs.contains("TRASH") && !c.mailboxIDs.contains("deleteditems")
        case .archive where isGmail:
            return !c.mailboxIDs.contains("SPAM") && !c.mailboxIDs.contains("TRASH")
        default:
            return c.mailboxIDs.contains(mb.id)
        }
    }

    private func provider(_ account: AccountID) -> ProviderKind {
        MockCorpus.accounts.first { $0.id == account }?.provider ?? .gmail
    }

    private func apply(_ op: MailOperation) {
        for id in op.conversationIDs {
            guard var c = store[id] else { continue }
            let gmail = provider(c.accountID) == .gmail
            switch op.action {
            case .archive:
                if gmail { c.mailboxIDs.remove("INBOX") } else { c.mailboxIDs = ["archive"] }
            case .unarchive:
                if gmail { c.mailboxIDs.insert("INBOX") } else { c.mailboxIDs = ["inbox"] }
            case .trash:
                if gmail { c.mailboxIDs.subtract(["INBOX", "ALL"]); c.mailboxIDs.insert("TRASH") } else { c.mailboxIDs = ["deleteditems"] }
            case .restore:
                if gmail { c.mailboxIDs.remove("TRASH"); c.mailboxIDs.formUnion(["INBOX", "ALL"]) } else { c.mailboxIDs = ["inbox"] }
            case .setStarred(let v): c.isStarred = v
            case .setUnread(let v): c.isUnread = v
            case .move(let target):
                if gmail { c.mailboxIDs.remove("INBOX"); c.mailboxIDs.insert(target) } else { c.mailboxIDs = [target] }
            case .addLabel(let l): c.mailboxIDs.insert(l); if !c.labelIDs.contains(l) { c.labelIDs.append(l) }
            case .removeLabel(let l): c.mailboxIDs.remove(l); c.labelIDs.removeAll { $0 == l }
            case .markSpam:
                c.mailboxIDs = gmail ? ["SPAM"] : ["junkemail"]
            case .snooze(let until):
                if gmail { c.mailboxIDs.remove("INBOX") } else { c.mailboxIDs = ["archive"] }
                c.mailboxIDs.insert("SNOOZED")
                c.snoozedUntil = until
                scheduleReturn(id, at: until)
            case .unsnooze:
                c.mailboxIDs.remove("SNOOZED")
                if gmail { c.mailboxIDs.insert("INBOX") } else { c.mailboxIDs = ["inbox"] }
                c.snoozedUntil = nil
                snoozeTimers.removeValue(forKey: id)?.cancel()
            }
            store[id] = c
        }
    }

    private func scheduleReturn(_ id: ConversationKey, at date: Date) {
        snoozeTimers[id]?.cancel()
        snoozeTimers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.returnFromSnooze(id)
        }
    }

    /// The snooze fired: back to the top of the inbox, unread.
    private func returnFromSnooze(_ id: ConversationKey) {
        snoozeTimers[id] = nil
        guard var c = store[id], c.snoozedUntil != nil else { return }
        let gmail = provider(c.accountID) == .gmail
        c.mailboxIDs.remove("SNOOZED")
        if gmail { c.mailboxIDs.insert("INBOX") } else { c.mailboxIDs = ["inbox"] }
        c.snoozedUntil = nil
        c.isUnread = true
        c.date = .now
        store[id] = c
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        continuation.yield(.conversationsChanged)
        continuation.yield(.mailboxesChanged)
    }

    private func deliver(_ op: MailOperation) {
        let delay = Double.random(in: latency)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.settle(op)
        }
    }

    private func settle(_ op: MailOperation) {
        if !online {
            queued.append(op)
            continuation.yield(.operation(op.id, .queued))
            return
        }
        if failNextOperation {
            failNextOperation = false
            for c in snapshots[op.id] ?? [] { store[c.id] = c }
            snapshots[op.id] = nil
            failed[op.id] = op
            let providerName = op.conversationIDs.first.flatMap { store[$0] }.map { provider($0.accountID).displayName } ?? "The server"
            continuation.yield(.operation(op.id, .failed(reason: "\(providerName) didn't accept the change.")))
            continuation.yield(.mailboxesChanged)
            return
        }
        snapshots[op.id] = nil
        continuation.yield(.operation(op.id, .completed))
    }

    private func publishOutbox(_ item: OutboxItem) {
        outbox[item.id] = item
        continuation.yield(.outbox(item))
    }

    private func finishSend(_ id: DraftID) {
        guard let draft = drafts[id] else { return }
        if !online {
            publishOutbox(OutboxItem(draft: draft, state: .queued))
            return
        }
        if failNextSend {
            failNextSend = false
            publishOutbox(OutboxItem(draft: draft, state: .failed(reason: "The server didn't respond. Your message is safe in Outbox.")))
            return
        }
        deliveredDrafts.insert(id)
        drafts[id] = nil
        recordSent(draft)
        publishOutbox(OutboxItem(draft: draft, state: .sent))
        continuation.yield(.mailboxesChanged)
    }

    private func recordSent(_ draft: ComposeDraft) {
        let gmail = provider(draft.fromAccountID) == .gmail
        let sentBox = gmail ? "SENT" : "sentitems"
        let snippet = String(draft.body.prefix(140)).replacingOccurrences(of: "\n", with: " ")
        let replyTarget: ConversationKey? = switch draft.mode {
        case .reply(let cid), .replyAll(let cid): cid
        case .new, .forward: nil
        }
        if let cid = replyTarget, var c = store[cid] {
            c.messageCount += 1
            c.date = .now
            c.userReplied = true
            c.snippet = snippet
            c.mailboxIDs.insert(sentBox)
            store[cid] = c
            order.removeAll { $0 == cid }
            order.insert(cid, at: 0)
            details[cid]?.messages.append(MessageDetail(
                id: MessageID("\(cid)-sent-\(draft.id.raw.uuidString.prefix(6))"), from: MockCorpus.userAddress(draft.fromAccountID),
                to: draft.to.map { Person(name: "", email: $0) }, cc: draft.cc.map { Person(name: "", email: $0) }, date: .now,
                html: draft.body.split(separator: "\n", omittingEmptySubsequences: false).map { "<p>\(MockBodies.escape(String($0)))</p>" }.joined(),
                preview: snippet, attachments: [], hasRemoteContent: false, isDesigned: false, isFromUser: true))
            details[cid]?.summary = c
            return
        }
        do {
            let id = ConversationKey.mock(nextID, draft.fromAccountID)
            nextID += 1
            let c = ConversationSummary(id: id, accountID: draft.fromAccountID, subject: draft.subject.isEmpty ? "(No subject)" : draft.subject,
                                        snippet: snippet, participants: [MockCorpus.userAddress(draft.fromAccountID)] + draft.to.map { Person(name: "", email: $0) },
                                        date: .now, messageCount: 1, isUnread: false, isStarred: false, hasAttachments: !draft.attachments.isEmpty,
                                        mailboxIDs: gmail ? [sentBox, "ALL"] : [sentBox], labelIDs: [], userReplied: true)
            store[id] = c
            order.insert(id, at: 0)
            meta[id] = Meta(kind: .personal, recipients: draft.to.map { Person(name: "", email: $0) }, attachments: draft.attachments.map(\.filename),
                            haystack: SearchContext.haystack(for: c, body: draft.body))
        }
    }

    private func attachmentName(_ id: AttachmentID) -> String {
        attachmentNames[id] ?? "attachment"
    }

    private func startBackgroundActivity() async {
        guard !backgroundStarted else { return }
        backgroundStarted = true
        Task { [weak self] in
            while let self, await self.tickSync() {
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(55))
                guard let self else { return }
                await self.deliverNewMail()
            }
        }
    }

    /// Advances background indexing. Returns false once everything is indexed.
    private func tickSync() -> Bool {
        guard online else { return true }
        var anyRemaining = false
        for (id, var p) in progress where !p.isComplete {
            p.indexed = min(p.total, p.indexed + max(1, p.total / 260) + Int.random(in: 0...40))
            progress[id] = p
            continuation.yield(.sync(p))
            anyRemaining = anyRemaining || !p.isComplete
        }
        return anyRemaining
    }

    // MARK: - Corpus

    private static func build(count: Int, now: Date) -> (store: [ConversationKey: ConversationSummary], order: [ConversationKey], meta: [ConversationKey: Meta]) {
        var store: [ConversationKey: ConversationSummary] = [:]
        var meta: [ConversationKey: Meta] = [:]
        store.reserveCapacity(count)
        meta.reserveCapacity(count)
        var rng = SplitMix64(seed: 0xC3_47_2A1)

        func mailboxes(account: String, recent: Bool, kind: MockCorpus.Kind, labels: [String], replied: Bool, rng: inout SplitMix64) -> Set<String> {
            if account == "harbor" {
                if recent { return ["inbox"] }
                if rng.chance(0.06) { return ["deleteditems"] }
                if rng.chance(0.03) { return ["junkemail"] }
                if let folder = labels.first(where: { $0.hasPrefix("f_") }) { return [folder] }
                if rng.chance(0.25) { return [rng.pick(["f_projects", "f_pier9", "f_finance", "f_vendors"])] }
                return replied && rng.chance(0.3) ? ["sentitems"] : ["archive"]
            }
            var set: Set<String> = ["ALL"]
            if rng.chance(0.012) { return ["SPAM"] }
            if rng.chance(0.03) { return ["TRASH"] }
            if recent || rng.chance(0.04) { set.insert("INBOX") }
            if replied { set.insert("SENT") }
            if kind == .personal && rng.chance(0.18) { set.insert("IMPORTANT") }
            if rng.chance(0.004) { set.insert("SNOOZED"); set.remove("INBOX") }
            if rng.chance(0.003) { set.insert("DRAFT") }
            set.formUnion(labels)
            return set
        }

        // Curated head.
        for (i, seed) in MockCorpus.curated.enumerated() {
            let id = ConversationKey.mock(i + 1, AccountID(seed.account))
            let user = MockCorpus.userAddress(AccountID(seed.account))
            var participants = [seed.from]
            if seed.messages > 1 { participants.append(user) }
            if seed.messages > 3 { participants.append(MockCorpus.colleagues[(i + 2) % MockCorpus.colleagues.count]) }
            let mboxes = mailboxes(account: seed.account, recent: true, kind: seed.kind, labels: seed.labels, replied: seed.replied, rng: &rng)
            let c = ConversationSummary(
                id: id, accountID: AccountID(seed.account), subject: seed.subject, snippet: seed.snippet, participants: participants,
                date: now.addingTimeInterval(-seed.minutesAgo * 60), messageCount: seed.messages, isUnread: seed.unread,
                isStarred: seed.starred, hasAttachments: !seed.attachments.isEmpty,
                mailboxIDs: seed.account == "harbor" ? ["inbox"] : mboxes,
                labelIDs: seed.labels, userReplied: seed.replied)
            store[id] = c
            meta[id] = Meta(kind: seed.kind, recipients: [user], attachments: seed.attachments,
                            haystack: SearchContext.haystack(for: c, body: MockCorpus.paragraphs.joined(separator: " ")))
        }

        // Generated tail.
        let start = MockCorpus.curated.count + 1
        if count >= start {
            for raw in start...count {
                let i = raw - start
                let roll = Double.random(in: 0..<1, using: &rng)
                let account = roll < 0.5 ? "work" : (roll < 0.8 ? "harbor" : "home")
                let id = ConversationKey.mock(raw, AccountID(account))
                let kindRoll = Double.random(in: 0..<1, using: &rng)
                let kind: MockCorpus.Kind = kindRoll < 0.68 ? .personal : (kindRoll < 0.8 ? .newsletter : (kindRoll < 0.92 ? .receipt : .notification))
                let sender: Person
                let subjectTemplate: String
                switch (account, kind) {
                case (_, .newsletter): sender = rng.pick([MockCorpus.services[2], MockCorpus.services[3]]); subjectTemplate = "Issue \(300 - i % 290): " + rng.pick(["Slow software", "Notes on maps", "The long table", "Small tools", "Paper still wins"])
                case (_, .receipt): sender = rng.pick([MockCorpus.services[0], MockCorpus.services[4], MockCorpus.services[7]]); subjectTemplate = "Your receipt #\(4000 + i)"
                case (_, .notification): sender = MockCorpus.services[5]; subjectTemplate = rng.pick(["New comment on “{client} homepage”", "You were mentioned in “{client} brief”"])
                case ("harbor", _): sender = rng.pick(MockCorpus.harborPeople); subjectTemplate = rng.pick(MockCorpus.harborSubjects)
                case ("home", _): sender = rng.pick(MockCorpus.family); subjectTemplate = rng.pick(MockCorpus.homeSubjects)
                default: sender = rng.pick(MockCorpus.colleagues); subjectTemplate = rng.pick(MockCorpus.workSubjects)
                }
                let subject = subjectTemplate
                    .replacingOccurrences(of: "{client}", with: rng.pick(MockCorpus.clients))
                    .replacingOccurrences(of: "{site}", with: rng.pick(MockCorpus.sites))
                    .replacingOccurrences(of: "{n}", with: String(Int.random(in: 10...99, using: &rng)))
                let minutes = MockCorpus.minutesAgo(index: i)
                let recent = minutes < 60 * 24 * 9
                let messages = kind == .personal ? Int.random(in: 1...5, using: &rng) : 1
                let replied = kind == .personal && messages > 1 && rng.chance(0.7)
                let hasAttachment = kind == .personal && rng.chance(0.2)
                let labelPool: [String] = account == "work" ? ["Label_clients", "Label_northwind", "Label_crit", "Label_hiring", "Label_receipts"]
                    : (account == "home" ? ["Label_travel", "Label_family", "Label_reading"] : [])
                var labels: [String] = []
                if !labelPool.isEmpty, rng.chance(0.28) { labels.append(rng.pick(labelPool)) }
                if kind == .receipt, account == "work" { labels = ["Label_receipts"] }
                let user = MockCorpus.userAddress(AccountID(account))
                var participants = [sender]
                if messages > 1 { participants.append(user) }
                let unreadP = recent ? 0.3 : 0.015
                let c = ConversationSummary(
                    id: id, accountID: AccountID(account), subject: subject, snippet: rng.pick(MockCorpus.snippetPool), participants: participants,
                    date: now.addingTimeInterval(-minutes * 60 - Double.random(in: 0...600, using: &rng)), messageCount: messages,
                    isUnread: rng.chance(unreadP), isStarred: rng.chance(0.05), hasAttachments: hasAttachment,
                    mailboxIDs: mailboxes(account: account, recent: recent, kind: kind, labels: labels, replied: replied, rng: &rng),
                    labelIDs: labels, userReplied: replied)
                store[id] = c
                let attachments = hasAttachment ? [rng.pick(MockCorpus.attachmentCatalog).0] : []
                meta[id] = Meta(kind: kind, recipients: [user], attachments: attachments,
                                haystack: SearchContext.haystack(for: c, body: rng.pick(MockCorpus.paragraphs)))
            }
        }
        let order = store.values.sorted { $0.date > $1.date }.map(\.id)
        return (store, order, meta)
    }

    private func makeDetail(_ summary: ConversationSummary) -> ConversationDetail {
        var rng = SplitMix64(seed: UInt64(summary.id.mockNumber) &* 7919)
        let m = meta[summary.id] ?? Meta(kind: .personal, recipients: [], attachments: [], haystack: "")
        let user = MockCorpus.userAddress(summary.accountID)
        let sender = summary.sender
        var messages: [MessageDetail] = []
        let count = max(1, summary.messageCount)
        for index in 0..<count {
            let isLast = index == count - 1
            // Alternate: sender, user, sender … ending on the sender (unless the user replied last).
            let fromUser = summary.userReplied && (count - 1 - index) % 2 == 1
            let from = fromUser ? user : (index % 3 == 2 && summary.participants.count > 2 ? summary.participants[2] : sender)
            let to = fromUser ? [sender] : [user]
            let date = summary.date.addingTimeInterval(-Double(count - 1 - index) * Double.random(in: 1800...14_000, using: &rng))
            var attachments: [AttachmentSummary] = []
            if isLast {
                for (ai, name) in m.attachments.enumerated() {
                    let (size, mime) = MockCorpus.attachmentInfo(name)
                    let aid = AttachmentID("\(summary.id)-\(ai)")
                    attachmentNames[aid] = name
                    attachments.append(AttachmentSummary(id: aid, filename: name, byteCount: size, mimeType: mime))
                }
            }
            let html: String
            let preview: String
            var remote = false
            var designed = false
            switch m.kind {
            case .newsletter:
                html = MockBodies.newsletter(id: summary.id.mockNumber, title: summary.subject, dek: summary.snippet, sender: sender)
                preview = summary.snippet; remote = true; designed = true
            case .receipt:
                html = MockBodies.receipt(id: summary.id.mockNumber, vendor: sender, lines: [("Item", "$8.20"), ("Item", "$3.20"), ("Tax", "$0.00")], total: "$11.40")
                preview = summary.snippet; remote = true; designed = true
            case .invite:
                html = MockBodies.invite(title: "Design sync", when: "Tuesday, December 2 · 10:00 – 10:45", organizer: sender, agenda: summary.snippet)
                preview = summary.snippet
            case .notification:
                html = MockBodies.notification(text: summary.snippet, link: "https://example.com/n/\(summary.id.mockNumber)")
                preview = summary.snippet
            case .personal:
                let opening = isLast ? summary.snippet : rng.pick(MockCorpus.snippetPool)
                let extra = Array(MockCorpus.paragraphs.shuffled(using: &rng).prefix(isLast ? 2 : 1))
                html = MockBodies.personal(greeting: "Hi \(fromUser ? sender.firstName : user.firstName),", opening: opening, extra: extra,
                                           signoff: "— \(from.firstName)")
                preview = opening
            }
            messages.append(MessageDetail(id: MessageID("\(summary.id)-\(index)"), from: from, to: to,
                                    cc: index == 0 && summary.participants.count > 2 ? [summary.participants[2]] : [],
                                    date: date, html: html, preview: preview, attachments: attachments,
                                    hasRemoteContent: remote, isDesigned: designed, isFromUser: fromUser))
        }
        return ConversationDetail(summary: summary, messages: messages)
    }
}
