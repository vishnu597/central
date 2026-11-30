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
                if now.timeIntervalSince(sentAt) > configuration.sentRetention {
                    try persistence.deleteOutgoingMessage(message.id)
                    continue
                }
            case .draft, .queued, .failed:
                break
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
        conversationID: ConversationID? = nil
    ) throws -> OutgoingMessage {
        guard isStarted else { throw OutboxError.notStarted }
        let message = OutgoingMessage(
            accountID: account, from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
            attachments: attachments, inReplyTo: inReplyTo, references: references,
            conversationID: conversationID, createdAt: clock.now)
        try persistence.saveOutgoingMessage(message)
        messages[message.id] = message
        events.yield(.outgoingChanged(message))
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
        try persistence.saveOutgoingMessage(message)
        messages[message.id] = message
        events.yield(.outgoingChanged(message))
        return message
    }

    public func discardDraft(_ id: OutgoingMessageID) throws {
        guard let message = messages[id] else { throw OutboxError.messageNotFound(id) }
        guard message.status == .draft || message.status == .failed else {
            throw OutboxError.notEditable(id, message.status)
        }
        try persistence.deleteOutgoingMessage(id)
        messages[id] = nil
        events.yield(.outgoingDiscarded(id))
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
            guard
                let next = messages.values
                    .filter({ isDue($0, at: now) })
                    .sorted(by: { ($0.sendAt ?? .distantPast, $0.createdAt) < ($1.sendAt ?? .distantPast, $1.createdAt) })
                    .first
            else { break }
            await attempt(next.id, report: &report)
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
        messages.values
            .filter { $0.status == .queued && !suspendedAccounts.contains($0.accountID) }
            .map { max($0.sendAt ?? .distantPast, $0.nextAttemptAt ?? .distantPast) }
            .min()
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

    // MARK: - Internals

    private func store(_ message: OutgoingMessage) {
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
