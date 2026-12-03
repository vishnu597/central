import CentralCore
import Foundation

public enum OutboxError: Error, Sendable, Hashable {
    case notStarted
    case messageNotFound(OutgoingMessageID)
    /// The message is queued/sending/sent; cancel the send first.
    case notEditable(OutgoingMessageID, OutgoingStatus)
    case noRecipients
    case invalidTransition(OutgoingMessageID, from: OutgoingStatus)
}

public enum CancelSendResult: Sendable, Hashable {
    /// Back to draft; nothing was sent.
    case cancelled(OutgoingMessage)
    /// Already sending/sent (or possibly sent); can't be recalled.
    case tooLate(OutgoingStatus)
}

public struct OutboxProcessReport: Sendable, Hashable {
    /// Server-draft uploads (create or update) that succeeded.
    public var draftsUploaded = 0
    /// Server drafts deleted after a send or a discard.
    public var draftsDeleted = 0
    public var attempted = 0
    public var sent = 0
    /// Ambiguous attempts resolved by finding the message already on the server.
    public var verifiedAlreadySent = 0
    public var retried = 0
    public var failed = 0
    public var encounteredOffline = false
    public var authenticationRequired: Set<AccountID> = []
}

/// Durable outbox with idempotent sends.
///
/// Guarantees:
/// - Drafts and queued messages are persisted on every change, so content is never lost.
/// - Each message has one client-generated Message-ID for its lifetime. Before any attempt
///   that *might* duplicate an earlier one (crash while `sending`, timeout, dropped
///   connection), the provider is asked whether that Message-ID was already sent.
/// - Undo send: a queued message isn't eligible until `sendAt`; `cancelSend` before then
///   returns it to `draft` without any network traffic.
public actor Outbox {
    public struct Configuration: Sendable {
        /// Default undo-send window.
        public var undoSendDelay: TimeInterval = 10
        public var retryPolicy = RetryPolicy(baseDelay: 2, maxDelay: 600, maxAttempts: 10)
        public var offlineRetryDelay: TimeInterval = 5
        public var authRetryDelay: TimeInterval = 60
        /// Sent records are kept this long (for "Sent ✓" UI / diagnostics) then pruned.
        public var sentRetention: TimeInterval = 24 * 60 * 60
        /// Server drafts: how long after an edit the latest revision is uploaded. Saves
        /// inside the window coalesce, so continuous typing uploads at most once per window.
        public var draftUploadDelay: TimeInterval = 2
        /// Server-draft upload/delete backoff. After `maxAttempts` the draft is marked
        /// `failed` (still safe locally) until the next edit or `retryDraftSync`.
        public var draftRetryPolicy = RetryPolicy(baseDelay: 5, maxDelay: 600, maxAttempts: 8)

        public init() {}
    }

    public nonisolated let configuration: Configuration
    public nonisolated let events: Broadcaster<SyncEvent>

    private let persistence: any OperationPersistence
    private let provider: any MailProviderClient
    private let clock: any SyncClock
    private let random: RandomSource

    private var messages: [OutgoingMessageID: OutgoingMessage] = [:]
    private var isStarted = false
    public private(set) var isPaused = false
    public private(set) var suspendedAccounts: Set<AccountID> = []
    private var removedAccounts: Set<AccountID> = []
    private var isProcessing = false
    private var workAvailable: (@Sendable () -> Void)?

    public init(
        persistence: any OperationPersistence,
        provider: any MailProviderClient,
        clock: any SyncClock = SystemClock(),
        configuration: Configuration = Configuration(),
        random: RandomSource = .system,
        events: Broadcaster<SyncEvent> = Broadcaster()
    ) {
        self.persistence = persistence
        self.provider = provider
        self.clock = clock
        self.configuration = configuration
        self.random = random
        self.events = events
    }

    public func setWorkAvailableHandler(_ handler: (@Sendable () -> Void)?) {
        workAvailable = handler
    }

    // MARK: - Lifecycle

    /// Loads persisted messages. A message found in `sending` means the app died mid-send:
    /// it's re-queued with `requiresVerification` so it's looked up before any re-send.
    public func start() throws {
        guard !isStarted else { return }
        let now = clock.now
        for var message in try persistence.loadOutgoingMessages() {
            switch message.status {
            case .sending:
                message.status = .queued
                message.requiresVerification = true
                message.nextAttemptAt = now
                try persistence.saveOutgoingMessage(message)
            case .sent:
                let sentAt = message.receipt?.sentAt ?? message.updatedAt
                // Keep a sent record until its server draft is cleaned up (bounded).
                let cleanupPending = message.serverDraft?.mayExistOnServer == true
                    && now.timeIntervalSince(sentAt) < 7 * 24 * 60 * 60
                if now.timeIntervalSince(sentAt) > configuration.sentRetention, !cleanupPending {
                    try persistence.deleteOutgoingMessage(message.id)
                    continue
                }
            case .draft, .queued, .failed, .discarded:
                break
            }
            // An upload interrupted by the crash is retried (and verified, if it was a create).
            if message.serverDraft?.status == .syncing {
                message.serverDraft?.status = .pending
                message.serverDraft?.nextAttemptAt = now
                try persistence.saveOutgoingMessage(message)
            }
            messages[message.id] = message
        }
        isStarted = true
        signalWork()
    }

    public func pause() { isPaused = true }

    public func resume() {
        isPaused = false
        signalWork()
    }

    public func resume(account: AccountID) {
        suspendedAccounts.remove(account)
        signalWork()
    }

    // MARK: - Drafts

    /// Creates and persists a new draft with a fresh Message-ID.
    public func createDraft(
        id: OutgoingMessageID = OutgoingMessageID(),
        account: AccountID,
        from: EmailAddress,
        to: [EmailAddress] = [],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        subject: String = "",
        body: MessageBody = MessageBody(plainText: ""),
        attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil,
        references: [String] = [],
        conversationID: ConversationID? = nil,
        context: DraftContext? = nil
    ) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        if messages[id] != nil { throw OutboxError.invalidTransition(id, from: messages[id]!.status) }
        var message = OutgoingMessage(
            id: id, accountID: account, from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
            attachments: attachments, inReplyTo: inReplyTo, references: references,
            conversationID: conversationID, createdAt: clock.now)
        message.context = context
        message.serverDraft = ServerDraftSync(
            domain: from.domain, nextAttemptAt: clock.now.addingTimeInterval(configuration.draftUploadDelay))
        try persistence.saveOutgoingMessage(message)
        messages[message.id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
        return message
    }

    /// Persists the composer's latest content (autosave). Allowed for drafts and failed
    /// messages (editing a failed message turns it back into a draft).
    @discardableResult
    public func saveDraft(_ edited: OutgoingMessage) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        guard var message = messages[edited.id] else { throw OutboxError.messageNotFound(edited.id) }
        guard message.status == .draft || message.status == .failed else {
            throw OutboxError.notEditable(message.id, message.status)
        }
        message.updateContent(from: edited)
        message.status = .draft
        message.failureReason = nil
        message.revision += 1
        message.updatedAt = clock.now
        scheduleUpload(&message)
        try persistence.saveOutgoingMessage(message)
        messages[message.id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
        return message
    }

    /// Discards a draft. If a server copy exists (or may exist), the record stays as a
    /// `discarded` tombstone until that copy is deleted, so the draft can't reappear.
    public func discardDraft(_ id: OutgoingMessageID) throws {
        guard var message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard message.status == .draft || message.status == .failed else {
            throw OutboxError.notEditable(id, message.status)
        }
        guard message.serverDraft?.mayExistOnServer == true || message.serverDraft?.status == .syncing else {
            try persistence.deleteOutgoingMessage(id)
            messages[id] = nil
            events.yield(.outgoingDiscarded(id))
            return
        }
        message.status = .discarded
        message.updatedAt = clock.now
        message.serverDraft?.attempts = 0
        message.serverDraft?.nextAttemptAt = clock.now
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingDiscarded(id))
        signalWork()
    }

    // MARK: - Sending

    /// Queues a draft for sending after `delay` (default: the undo-send window).
    /// Works offline: the message waits in `queued` until connectivity returns.
    @discardableResult
    public func send(_ id: OutgoingMessageID, delay: TimeInterval? = nil) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        guard var message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard message.status == .draft || message.status == .failed else {
            throw OutboxError.invalidTransition(id, from: message.status)
        }
        guard !message.allRecipients.isEmpty else { throw OutboxError.noRecipients }
        let now = clock.now
        message.status = .queued
        message.sendAt = now.addingTimeInterval(max(0, delay ?? configuration.undoSendDelay))
        message.scheduledSendAt = nil
        message.nextAttemptAt = now
        message.attempts = 0
        message.failureReason = nil
        message.updatedAt = now
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
        return message
    }

    /// "Send later": queues a draft to send at `date`. Same durable path and Message-ID as an
    /// ordinary send, so a scheduled message can never go out twice; it simply isn't eligible
    /// until `date`. A message whose time passed while the app wasn't running (or the Mac was
    /// asleep) is sent at the next `start()`/wake once it is due. Cancel or edit with `cancelSend`.
    @discardableResult
    public func schedule(_ id: OutgoingMessageID, at date: Date) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        guard let current = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard current.status == .draft || current.status == .failed else {
            throw OutboxError.invalidTransition(id, from: current.status)
        }
        guard !current.allRecipients.isEmpty else { throw OutboxError.noRecipients }
        let now = clock.now
        var message = current
        message.status = .queued
        message.sendAt = max(date, now)
        message.scheduledSendAt = date
        message.nextAttemptAt = now
        message.attempts = 0
        message.failureReason = nil
        message.updatedAt = now
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
        return message
    }

    /// Undo send. Succeeds only while the message is queued and no attempt could have
    /// reached the provider.
    public func cancelSend(_ id: OutgoingMessageID) throws -> CancelSendResult {
        guard var message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard message.status == .queued, !message.requiresVerification else {
            return .tooLate(message.status)
        }
        message.status = .draft
        message.sendAt = nil
        message.scheduledSendAt = nil
        message.nextAttemptAt = nil
        message.updatedAt = clock.now
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingChanged(message))
        return .cancelled(message)
    }

    /// Retry a failed message now (keeps its Message-ID).
    @discardableResult
    public func retry(_ id: OutgoingMessageID) throws -> OutgoingMessage {
        guard let message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard message.status == .failed else { throw OutboxError.invalidTransition(id, from: message.status) }
        return try send(id, delay: 0)
    }

    /// Sends everything that's due. Sequential by design: sends are few, and ordering
    /// (a reply after its parent) matters more than parallelism.
    @discardableResult
    public func processDue() async -> OutboxProcessReport {
        var report = OutboxProcessReport()
        guard isStarted, !isPaused, !isProcessing else { return report }
        isProcessing = true
        defer { isProcessing = false }

        while !isPaused, !report.encounteredOffline {
            let now = clock.now
            // Sends first: they're what the user is waiting on. Draft uploads/cleanup after.
            if let next = messages.values
                .filter({ isDue($0, at: now) })
                .sorted(by: { ($0.sendAt ?? .distantPast, $0.createdAt) < ($1.sendAt ?? .distantPast, $1.createdAt) })
                .first
            {
                await attempt(next.id, report: &report)
                continue
            }
            guard let draft = messages.values
                .filter({ draftWork(for: $0, at: now) != nil })
                .sorted(by: { ($0.serverDraft?.nextAttemptAt ?? .distantPast, $0.createdAt)
                    < ($1.serverDraft?.nextAttemptAt ?? .distantPast, $1.createdAt) })
                .first
            else { break }
            await performDraftWork(draft.id, report: &report)
        }
        return report
    }

    private func isDue(_ message: OutgoingMessage, at now: Date) -> Bool {
        message.status == .queued
            && !suspendedAccounts.contains(message.accountID)
            && (message.sendAt ?? .distantPast) <= now
            && (message.nextAttemptAt ?? .distantPast) <= now
    }

    private func attempt(_ id: OutgoingMessageID, report: inout OutboxProcessReport) async {
        guard var message = messages[id] else { return }
        report.attempted += 1

        // Write-ahead: from here on, a crash means "maybe sent".
        message.status = .sending
        message.updatedAt = clock.now
        guard persistOrAbort(message) else { return }

        do {
            if message.requiresVerification,
                let receipt = try await provider.findSentMessage(
                    messageIDHeader: message.messageIDHeader, account: message.accountID)
            {
                markSent(&message, receipt: receipt)
                report.verifiedAlreadySent += 1
                return
            }
            let receipt = try await provider.send(message)
            markSent(&message, receipt: receipt)
            report.sent += 1
        } catch {
            handleFailure(&message, error: MailProviderError.classify(error), report: &report)
        }
    }

    private func markSent(_ message: inout OutgoingMessage, receipt: SentMessageReceipt) {
        message.status = .sent
        // Exactly one message went out; now remove the server draft it was written in.
        if message.serverDraft?.mayExistOnServer == true {
            message.serverDraft?.attempts = 0
            message.serverDraft?.nextAttemptAt = clock.now
        }
        message.receipt = receipt
        message.requiresVerification = false
        message.lastError = nil
        message.updatedAt = clock.now
        store(message)
    }

    private func handleFailure(
        _ message: inout OutgoingMessage, error: MailProviderError, report: inout OutboxProcessReport
    ) {
        let now = clock.now
        message.lastError = error.description
        message.updatedAt = now
        message.status = .queued
        switch error {
        case .offline:
            message.nextAttemptAt = now.addingTimeInterval(configuration.offlineRetryDelay)
            report.encounteredOffline = true
        case .authenticationRequired:
            message.nextAttemptAt = now.addingTimeInterval(configuration.authRetryDelay)
            if suspendedAccounts.insert(message.accountID).inserted {
                events.yield(.authenticationRequired(message.accountID))
            }
            report.authenticationRequired.insert(message.accountID)
        case .timedOut, .transient:
            // A timeout or a 5xx after the request left the client may still have been
            // accepted by the provider; verify by Message-ID before re-sending.
            message.requiresVerification = true
            message.attempts += 1
            let policy = configuration.retryPolicy
            if message.attempts >= policy.maxAttempts {
                message.status = .failed
                message.failureReason =
                    "Couldn't send after \(message.attempts) attempts: \(error.description)"
                report.failed += 1
            } else {
                var delay = policy.delay(afterAttempt: message.attempts, unitRandom: random.next())
                if case .transient(_, let retryAfter?) = error { delay = max(delay, retryAfter) }
                message.nextAttemptAt = now.addingTimeInterval(delay)
                report.retried += 1
            }
        case .notFound, .conflict, .permanent:
            message.status = .failed
            message.failureReason = error.description
            report.failed += 1
        }
        store(message)
    }

    public func nextEligibleDate() -> Date? {
        let sends = messages.values
            .filter { $0.status == .queued && !suspendedAccounts.contains($0.accountID) }
            .map { max($0.sendAt ?? .distantPast, $0.nextAttemptAt ?? .distantPast) }
        let drafts = messages.values
            .filter { draftWork(for: $0, at: .distantFuture) != nil }
            .map { $0.serverDraft?.nextAttemptAt ?? .distantPast }
        return (sends + drafts).min()
    }

    // MARK: - Server drafts

    enum DraftWork { case upload, delete }

    private func draftWork(for message: OutgoingMessage, at now: Date) -> DraftWork? {
        guard let sync = message.serverDraft, sync.status != .syncing,
              !suspendedAccounts.contains(message.accountID),
              (sync.nextAttemptAt ?? .distantPast) <= now else { return nil }
        switch message.status {
        case .draft, .failed:
            return sync.status == .pending && message.hasUnsyncedEdits ? .upload : nil
        case .sent:
            return sync.mayExistOnServer ? .delete : nil
        case .discarded:
            return .delete
        case .queued, .sending:
            // Sending supersedes the draft copy; it's deleted once the send succeeds.
            return nil
        }
    }

    /// Marks the latest revision for upload. Saves inside the upload window coalesce into one
    /// upload; an upload already in flight picks up the newer revision when it completes.
    private func scheduleUpload(_ message: inout OutgoingMessage) {
        var sync = message.serverDraft ?? ServerDraftSync(domain: message.from.domain)
        if sync.status != .syncing {
            let due = clock.now.addingTimeInterval(configuration.draftUploadDelay)
            if sync.status != .pending || (sync.nextAttemptAt ?? .distantFuture) > due { sync.nextAttemptAt = due }
            if sync.status == .failed { sync.attempts = 0 }
            sync.status = .pending
        }
        message.serverDraft = sync
    }

    private func performDraftWork(_ id: OutgoingMessageID, report: inout OutboxProcessReport) async {
        guard let message = messages[id], let work = draftWork(for: message, at: clock.now) else { return }
        switch work {
        case .upload: await uploadDraft(message, report: &report)
        case .delete: await deleteServerDraft(message, report: &report)
        }
    }

    /// Uploads the current revision: create on first upload (with a write-ahead marker so a
    /// crash or timeout is resolved by lookup, never by a duplicate create), update afterwards.
    private func uploadDraft(_ snapshot: OutgoingMessage, report: inout OutboxProcessReport) async {
        var message = snapshot
        var sync = message.serverDraft ?? ServerDraftSync(domain: message.from.domain)
        let revision = message.revision
        let priorAmbiguity = sync.createMayHaveSucceeded
        var existing = sync.ref
        sync.status = .syncing
        if existing == nil { sync.createMayHaveSucceeded = true }
        message.serverDraft = sync
        guard persistDraftState(message) else { return }
        do {
            if existing == nil, priorAmbiguity,
               let found = try await provider.findDraft(messageIDHeader: message.draftMessageIDHeader, account: message.accountID) {
                existing = found
            }
            let ref = try await provider.saveDraft(message, replacing: existing)
            draftUploaded(message.id, ref: ref, revision: revision, report: &report)
        } catch {
            draftUploadFailed(message.id, error: MailProviderError.classify(error), updating: existing != nil,
                              priorAmbiguity: priorAmbiguity, report: &report)
        }
    }

    private func draftUploaded(_ id: OutgoingMessageID, ref: RemoteDraftRef, revision: Int, report: inout OutboxProcessReport) {
        guard var current = messages[id] else { return }
        let now = clock.now
        var sync = current.serverDraft ?? ServerDraftSync(domain: current.from.domain)
        sync.ref = ref
        sync.createMayHaveSucceeded = false
        sync.syncedRevision = max(sync.syncedRevision, revision)
        sync.remember(ref.version)
        sync.syncedAt = now
        sync.attempts = 0
        sync.lastError = nil
        let editable = current.status == .draft || current.status == .failed
        switch current.status {
        case _ where editable && current.revision > sync.syncedRevision:
            // Edited while uploading: only that newest revision goes up next.
            sync.status = .pending
            sync.nextAttemptAt = now.addingTimeInterval(configuration.draftUploadDelay)
        case .sent, .discarded:
            sync.status = .synced
            sync.nextAttemptAt = now
        default:
            sync.status = .synced
            sync.nextAttemptAt = nil
        }
        current.serverDraft = sync
        report.draftsUploaded += 1
        store(current)
    }

    private func draftUploadFailed(
        _ id: OutgoingMessageID, error: MailProviderError, updating: Bool, priorAmbiguity: Bool,
        report: inout OutboxProcessReport
    ) {
        guard var current = messages[id] else { return }
        let now = clock.now
        var sync = current.serverDraft ?? ServerDraftSync(domain: current.from.domain)
        sync.lastError = error.description
        sync.status = .pending
        // A failure that definitely didn't create anything restores the earlier ambiguity.
        let definite = updating ? sync.createMayHaveSucceeded : priorAmbiguity
        switch error {
        case .notFound where updating:
            // Deleted on the server (another device discarded or sent it) while we still have
            // edits: create it again rather than lose them.
            sync.ref = nil
            sync.createMayHaveSucceeded = false
            sync.nextAttemptAt = now
        case .offline:
            sync.createMayHaveSucceeded = definite
            sync.nextAttemptAt = now.addingTimeInterval(configuration.offlineRetryDelay)
            report.encounteredOffline = true
        case .authenticationRequired:
            sync.createMayHaveSucceeded = definite
            sync.nextAttemptAt = now.addingTimeInterval(configuration.authRetryDelay)
            if suspendedAccounts.insert(current.accountID).inserted {
                events.yield(.authenticationRequired(current.accountID))
            }
            report.authenticationRequired.insert(current.accountID)
        case .timedOut, .transient:
            // Leave `createMayHaveSucceeded` set: the next attempt looks the draft up first.
            sync.attempts += 1
            let policy = configuration.draftRetryPolicy
            if sync.attempts >= policy.maxAttempts {
                sync.status = .failed
                sync.nextAttemptAt = nil
            } else {
                var delay = policy.delay(afterAttempt: sync.attempts, unitRandom: random.next())
                if case .transient(_, let retryAfter?) = error { delay = max(delay, retryAfter) }
                sync.nextAttemptAt = now.addingTimeInterval(delay)
            }
        case .notFound, .conflict, .permanent:
            sync.createMayHaveSucceeded = definite
            sync.status = .failed
            sync.nextAttemptAt = nil
        }
        if current.status == .sent || current.status == .discarded {
            // No longer needs uploading; let cleanup run.
            sync.nextAttemptAt = sync.nextAttemptAt ?? now
        }
        current.serverDraft = sync
        store(current)
    }

    /// Deletes the server copy of a sent or discarded draft, then finishes the tombstone.
    private func deleteServerDraft(_ message: OutgoingMessage, report: inout OutboxProcessReport) async {
        let id = message.id
        let sync = message.serverDraft ?? ServerDraftSync(domain: message.from.domain)
        guard sync.mayExistOnServer else {
            finishServerDelete(id, deleted: false, report: &report)
            return
        }
        do {
            var ref = sync.ref
            if ref == nil {
                ref = try await provider.findDraft(messageIDHeader: message.draftMessageIDHeader, account: message.accountID)
            }
            guard let ref else {
                // Not found yet isn't proof (search indexing is eventual): look again a few times.
                retryServerDelete(id, error: .transient("draft not found yet"), maxAttempts: 3)
                return
            }
            do { try await provider.deleteDraft(ref.draftID, account: message.accountID) }
            catch let error as MailProviderError where error == .notFound {}
            finishServerDelete(id, deleted: true, report: &report)
        } catch {
            let classified = MailProviderError.classify(error)
            if classified == .offline { report.encounteredOffline = true }
            if classified == .notFound {
                finishServerDelete(id, deleted: false, report: &report)
            } else {
                retryServerDelete(id, error: classified, maxAttempts: configuration.draftRetryPolicy.maxAttempts)
            }
        }
    }

    private func finishServerDelete(_ id: OutgoingMessageID, deleted: Bool, report: inout OutboxProcessReport) {
        guard var current = messages[id] else { return }
        if deleted { report.draftsDeleted += 1 }
        if current.status == .discarded {
            do { try persistence.deleteOutgoingMessage(id) } catch {
                events.yield(.persistenceError("outbox: \(error)"))
                return
            }
            messages[id] = nil
            return
        }
        if current.status == .draft || current.status == .failed {
            // Restored after a discard while the delete was in flight: upload it again.
            detach(&current)
        } else {
            current.serverDraft?.ref = nil
            current.serverDraft?.createMayHaveSucceeded = false
            current.serverDraft?.nextAttemptAt = nil
            current.serverDraft?.status = .synced
        }
        store(current)
    }

    /// Undo a discard. Returns `nil` if the tombstone is already gone (the caller creates the
    /// draft again under the same id).
    @discardableResult
    public func restoreDiscardedDraft(_ id: OutgoingMessageID) throws -> OutgoingMessage? {
        guard var message = messages[id] else { return nil }
        guard message.status == .discarded else { return message }
        message.status = .draft
        message.updatedAt = clock.now
        if message.serverDraft?.ref == nil { detach(&message) }
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
        return message
    }

    private func retryServerDelete(_ id: OutgoingMessageID, error: MailProviderError, maxAttempts: Int) {
        guard var current = messages[id], var sync = current.serverDraft else { return }
        let now = clock.now
        sync.lastError = error.description
        switch error {
        case .offline:
            sync.nextAttemptAt = now.addingTimeInterval(configuration.offlineRetryDelay)
        case .authenticationRequired:
            sync.nextAttemptAt = now.addingTimeInterval(configuration.authRetryDelay)
            if suspendedAccounts.insert(current.accountID).inserted {
                events.yield(.authenticationRequired(current.accountID))
            }
        default:
            sync.attempts += 1
            if sync.attempts >= maxAttempts || { if case .permanent = error { true } else { false } }() {
                // Give up on the server copy; it may linger in the provider's Drafts folder.
                sync.ref = nil
                sync.createMayHaveSucceeded = false
                sync.nextAttemptAt = now
            } else {
                sync.nextAttemptAt = now.addingTimeInterval(
                    configuration.draftRetryPolicy.delay(afterAttempt: sync.attempts, unitRandom: random.next()))
            }
        }
        current.serverDraft = sync
        store(current)
    }

    private func persistDraftState(_ message: OutgoingMessage) -> Bool {
        do {
            try persistence.saveOutgoingMessage(message)
            messages[message.id] = message
            events.yield(.outgoingChanged(message))
            return true
        } catch {
            events.yield(.persistenceError("outbox draft write-ahead: \(error)"))
            return false
        }
    }

    /// Retry a draft whose server copy failed (e.g. after the user taps "Retry").
    public func retryDraftSync(_ id: OutgoingMessageID) throws {
        guard var message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard var sync = message.serverDraft, sync.status == .failed else { return }
        sync.status = .pending
        sync.attempts = 0
        sync.nextAttemptAt = clock.now
        message.serverDraft = sync
        try persistence.saveOutgoingMessage(message)
        messages[id] = message
        events.yield(.outgoingChanged(message))
        signalWork()
    }

    // MARK: - Drafts edited elsewhere

    /// What `reconcileServerDrafts` found. The caller fetches content where needed
    /// (`adoptRemoteDraft`, `forkConflictedDraft`); removals and detaches are already applied.
    public struct DraftReconciliation: Sendable, Hashable {
        /// Changed on the server and untouched here: adopt the server version.
        public var changedRemotely: [OutgoingMessageID] = []
        /// Changed on the server while edited (or open) here: keep both (`forkConflictedDraft`).
        public var conflicts: [OutgoingMessageID] = []
        /// Gone from the server and untouched here (sent or discarded elsewhere): removed locally.
        public var removed: [OutgoingMessageID] = []
        /// Gone from the server while edited (or open) here: detached, and re-created on the next upload.
        public var detached: [OutgoingMessageID] = []
        /// Server drafts this Mac doesn't track (created elsewhere).
        public var untracked: [RemoteDraftRef] = []

        public init() {}
        public var isEmpty: Bool {
            changedRemotely.isEmpty && conflicts.isEmpty && removed.isEmpty && detached.isEmpty && untracked.isEmpty
        }
    }

    /// Compares a full server listing with the local drafts of `account`.
    ///
    /// Last-writer rules (nothing is ever dropped silently):
    /// - server changed, local clean and not open → the server version wins (adopt it);
    /// - server changed, local edited or open → both are kept: the server version becomes a
    ///   separate local draft linked to the server draft, and the local version is detached
    ///   and uploaded as a new server draft;
    /// - server deleted, local clean and not open → deleted locally (it was sent or discarded elsewhere);
    /// - server deleted, local edited or open → the local version is re-created on the server.
    ///
    /// `listedAt` is when the listing was requested; drafts this Mac uploaded after that are
    /// left alone, as are versions this Mac produced itself and drafts with an upload in flight.
    public func reconcileServerDrafts(
        account: AccountID, remote: [RemoteDraftRef], listedAt: Date, open: Set<OutgoingMessageID> = []
    ) -> DraftReconciliation {
        var result = DraftReconciliation()
        let byDraftID = Dictionary(remote.map { ($0.draftID, $0) }, uniquingKeysWith: { a, _ in a })
        var tracked = Set<String>()
        for message in messages.values.sorted(by: { $0.createdAt < $1.createdAt }) where message.accountID == account {
            guard let sync = message.serverDraft, let ref = sync.ref else { continue }
            tracked.insert(ref.draftID)
            guard message.status == .draft || message.status == .failed, sync.status != .syncing,
                  (sync.syncedAt ?? .distantPast) < listedAt else { continue }
            let busy = message.hasUnsyncedEdits || open.contains(message.id)
            if let server = byDraftID[ref.draftID] {
                guard !sync.knownVersions.contains(server.version) else { continue }
                if busy { result.conflicts.append(message.id) } else { result.changedRemotely.append(message.id) }
            } else if busy {
                var detached = message
                detach(&detached)
                store(detached)
                result.detached.append(message.id)
            } else {
                do { try persistence.deleteOutgoingMessage(message.id) } catch {
                    events.yield(.persistenceError("outbox: \(error)"))
                    continue
                }
                messages[message.id] = nil
                events.yield(.outgoingDiscarded(message.id))
                result.removed.append(message.id)
            }
        }
        result.untracked = remote.filter { !tracked.contains($0.draftID) }
        if !result.detached.isEmpty { signalWork() }
        return result
    }

    /// Unlinks a draft from its server copy so the next upload creates a new one.
    private func detach(_ message: inout OutgoingMessage) {
        var sync = ServerDraftSync(domain: message.from.domain, nextAttemptAt: clock.now)
        sync.status = .pending
        message.serverDraft = sync
    }

    /// Replaces a clean local draft with the server's version (`into`), or starts tracking a
    /// server draft created elsewhere (`into: nil`; returns the existing record if it's
    /// already tracked). `attachments` are the server attachments, already staged on disk.
    @discardableResult
    public func adoptRemoteDraft(
        _ remote: RemoteDraft, into id: OutgoingMessageID? = nil, account: AccountID, from fallback: EmailAddress,
        attachments: [OutgoingAttachment] = []
    ) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        let now = clock.now
        var message: OutgoingMessage
        if let id {
            guard let existing = messages[id] else { throw OutboxError.messageNotFound(id) }
            guard existing.status == .draft || existing.status == .failed else {
                throw OutboxError.notEditable(id, existing.status)
            }
            message = existing
            message.revision += 1
        } else {
            if let tracked = messages.values.first(where: {
                $0.accountID == account && $0.serverDraft?.ref?.draftID == remote.ref.draftID && $0.status != .discarded
            }) {
                return tracked
            }
            message = OutgoingMessage(accountID: account, from: remote.message.from ?? fallback, createdAt: now)
        }
        let content = remote.message
        message.from = content.from ?? message.from
        message.to = content.to
        message.cc = content.cc
        message.bcc = content.bcc
        message.subject = content.subject
        message.body = MessageBody(plainText: content.bodyText ?? content.snippet, html: content.bodyHTML)
        message.attachments = attachments
        message.inReplyTo = content.inReplyTo
        message.references = content.references
        let isReply = content.inReplyTo != nil
        message.conversationID = isReply ? remote.ref.conversationID ?? ConversationID(content.providerThreadId) : nil
        if message.context == nil {
            message.context = DraftContext(kind: isReply ? .reply : .new, source: message.conversationID)
        }
        message.status = .draft
        message.updatedAt = now
        var sync = ServerDraftSync(ref: remote.ref, header: remote.ref.messageIDHeader, domain: message.from.domain,
                                   syncedRevision: message.revision, status: .synced)
        sync.remember(remote.ref.version)
        sync.syncedAt = now
        message.serverDraft = sync
        try persistence.saveOutgoingMessage(message)
        messages[message.id] = message
        events.yield(.outgoingChanged(message))
        return message
    }

    /// Keeps both versions of a draft edited here and elsewhere: the server version becomes
    /// a separate local draft linked to the server draft; the local version is detached and
    /// uploaded as a new server draft. Returns `(local, serverCopy)`.
    @discardableResult
    public func forkConflictedDraft(
        _ id: OutgoingMessageID, remote: RemoteDraft, from fallback: EmailAddress, attachments: [OutgoingAttachment] = []
    ) throws -> (local: OutgoingMessage, serverCopy: OutgoingMessage) {
        guard var local = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard local.status == .draft || local.status == .failed else { throw OutboxError.notEditable(id, local.status) }
        detach(&local)
        local.updatedAt = clock.now
        try persistence.saveOutgoingMessage(local)
        messages[id] = local
        events.yield(.outgoingChanged(local))
        let copy = try adoptRemoteDraft(remote, into: nil, account: local.accountID, from: fallback, attachments: attachments)
        signalWork()
        return (local, copy)
    }

    /// The local draft tracking a server draft (by draft id or current message id).
    public func trackedDraft(account: AccountID, serverDraftID: String? = nil, serverMessageID: String? = nil) -> OutgoingMessage? {
        messages.values.first { message in
            guard message.accountID == account, let ref = message.serverDraft?.ref else { return false }
            return ref.draftID == serverDraftID || ref.messageID == serverMessageID
        }
    }

    // MARK: - Queries

    public func message(_ id: OutgoingMessageID) -> OutgoingMessage? { messages[id] }

    public func allMessages() -> [OutgoingMessage] {
        messages.values.sorted { $0.createdAt < $1.createdAt }
    }

    public func messages(withStatus status: OutgoingStatus) -> [OutgoingMessage] {
        allMessages().filter { $0.status == status }
    }

    /// Messages waiting for their "Send later" time, soonest first.
    public func scheduledMessages() -> [OutgoingMessage] {
        messages.values.filter(\.isScheduled)
            .sorted { ($0.sendAt ?? .distantPast, $0.createdAt) < ($1.sendAt ?? .distantPast, $1.createdAt) }
    }

    // MARK: - Account removal

    /// Deletes every outgoing message of `account` (drafts, queued, failed, sent records)
    /// and returns them so the caller can delete staged attachment files. A send already
    /// in flight can't be recalled; its result is discarded instead of re-saved.
    @discardableResult
    public func removeMessages(for account: AccountID) throws -> [OutgoingMessage] {
        removedAccounts.insert(account)
        let removed = messages.values.filter { $0.accountID == account }
        for message in removed {
            try persistence.deleteOutgoingMessage(message.id)
            messages[message.id] = nil
            events.yield(.outgoingDiscarded(message.id))
        }
        suspendedAccounts.remove(account)
        return removed
    }

    /// Lets a removed account's address be added again later.
    public func allowAccount(_ account: AccountID) { removedAccounts.remove(account) }

    // MARK: - Internals

    private func store(_ message: OutgoingMessage) {
        guard !removedAccounts.contains(message.accountID) else { return }
        messages[message.id] = message
        do {
            try persistence.saveOutgoingMessage(message)
        } catch {
            events.yield(.persistenceError("outbox: \(error)"))
        }
        events.yield(.outgoingChanged(message))
    }

    /// The `sending` marker must be durable before the network call; if it can't be
    /// written, don't send (we couldn't recover idempotently after a crash).
    private func persistOrAbort(_ message: OutgoingMessage) -> Bool {
        do {
            try persistence.saveOutgoingMessage(message)
            messages[message.id] = message
            events.yield(.outgoingChanged(message))
            return true
        } catch {
            events.yield(.persistenceError("outbox write-ahead: \(error)"))
            var queued = message
            queued.status = .queued
            queued.nextAttemptAt = clock.now.addingTimeInterval(configuration.offlineRetryDelay)
            messages[message.id] = queued
            return false
        }
    }

    private func signalWork() {
        workAvailable?()
    }
}
