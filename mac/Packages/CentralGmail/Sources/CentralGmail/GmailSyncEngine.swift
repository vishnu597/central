import Foundation

public struct GmailHistoryCursor: Codable, Sendable, Equatable {
    public let accountID: AccountID
    public let historyID: String
    public init(accountID: AccountID, historyID: String) { self.accountID = accountID; self.historyID = historyID }
}

public enum GmailSyncPhase: String, Codable, Sendable { case inbox, backfill, incremental }

public enum GmailSyncEvent: Sendable, Equatable {
    /// Begin a snapshot generation; do not delete the old cache at this point.
    case snapshotStarted
    case upsert(messages: [GmailMessage], phase: GmailSyncPhase, processed: Int, estimatedTotal: Int?)
    case deleted(messageIDs: [String])
    /// All remote IDs were visited; the consumer may remove records unseen in this generation.
    case snapshotCompleted
    case historyExpired
    /// Persist atomically with all prior events, only after their writes succeed.
    case checkpoint(GmailHistoryCursor)
    case completed
}

struct HistoryPage: Decodable, Sendable {
    let history: [HistoryRecord]?
    let nextPageToken: String?
    let historyId: String
}
struct HistoryRecord: Decodable, Sendable {
    let messages: [GmailMessage]?
    let messagesAdded: [MessageChange]?
    let messagesDeleted: [MessageChange]?
    let labelsAdded: [LabelChange]?
    let labelsRemoved: [LabelChange]?
    struct MessageChange: Decodable, Sendable { let message: GmailMessage }
    struct LabelChange: Decodable, Sendable { let message: GmailMessage; let labelIds: [String]? }
}

/// The async sink provides backpressure and a durable boundary without coupling to a database.
public struct GmailSyncEngine: Sendable {
    public let client: GmailClient
    public let pageSize: Int
    public let parallelFetches: Int
    public init(client: GmailClient, pageSize: Int = 50, parallelFetches: Int = 4) {
        self.client = client; self.pageSize = min(500, max(1, pageSize)); self.parallelFetches = min(20, max(1, parallelFetches))
    }

    public func sync(from cursor: GmailHistoryCursor? = nil, receive: @Sendable (GmailSyncEvent) async throws -> Void) async throws {
        if let cursor {
            guard cursor.accountID == client.accountID else { throw GmailError.invalidArgument("Sync cursor belongs to another account") }
            do {
                try await incremental(from: cursor.historyID, receive: receive)
                try await receive(.completed)
                return
            } catch GmailError.historyExpired { try await receive(.historyExpired) }
        }
        // Capture the baseline before listing; replay changes that occur during a long backfill.
        let profile = try await client.profile()
        let baseline = profile.historyID
        try await receive(.snapshotStarted)
        // One running count across both phases, against the whole mailbox (the backfill lists
        // spam and trash too), so progress only moves forward and ends at the real total.
        let mailboxTotal = profile.messagesTotal
        var fetched = Set<String>(), processed = 0
        let inbox = try await client.listMessages(labelIDs: ["INBOX"], pageSize: pageSize)
        let first = try await fetch(inbox.items.map(\.id))
        fetched.formUnion(inbox.items.map(\.id))
        processed += first.messages.count
        try await receive(.upsert(messages: first.messages, phase: .inbox, processed: processed, estimatedTotal: mailboxTotal ?? inbox.estimatedTotal))
        if !first.deleted.isEmpty { try await receive(.deleted(messageIDs: first.deleted)) }
        var pageToken: String?
        repeat {
            try Task.checkCancellation()
            let page = try await client.listMessages(pageToken: pageToken, pageSize: pageSize, includeSpamTrash: true)
            // The inbox page was fetched (and marked seen for the sweep) above; don't spend quota on it twice.
            let ids = page.items.map(\.id).filter { !fetched.contains($0) }
            fetched.formUnion(ids)
            let batch = try await fetch(ids)
            processed += batch.messages.count
            try await receive(.upsert(messages: batch.messages, phase: .backfill, processed: processed, estimatedTotal: mailboxTotal ?? page.estimatedTotal))
            if !batch.deleted.isEmpty { try await receive(.deleted(messageIDs: batch.deleted)) }
            pageToken = page.nextPageToken
        } while pageToken != nil
        try await receive(.snapshotCompleted)
        // If a very long backfill itself outlives history retention, fail without a checkpoint;
        // the caller schedules another snapshot instead of accepting a gap in the mailbox.
        try await incremental(from: baseline, receive: receive)
        try await receive(.completed)
    }

    private func incremental(from historyID: String, receive: @Sendable (GmailSyncEvent) async throws -> Void) async throws {
        var pageToken: String?, latest = historyID, processed = 0
        repeat {
            try Task.checkCancellation()
            let page = try await client.history(startHistoryID: historyID, pageToken: pageToken)
            var changed = Set<String>(), deleted = Set<String>()
            for record in page.history ?? [] {
                for message in record.messages ?? [] { changed.insert(message.id) }
                for change in record.messagesAdded ?? [] { changed.insert(change.message.id) }
                for change in record.labelsAdded ?? [] { changed.insert(change.message.id) }
                for change in record.labelsRemoved ?? [] { changed.insert(change.message.id) }
                for change in record.messagesDeleted ?? [] { deleted.insert(change.message.id) }
            }
            // Re-fetch current state instead of applying stale label deltas out of order.
            let batch = try await fetch(Array(changed.subtracting(deleted)).sorted())
            processed += batch.messages.count
            if !batch.messages.isEmpty { try await receive(.upsert(messages: batch.messages, phase: .incremental, processed: processed, estimatedTotal: nil)) }
            deleted.formUnion(batch.deleted)
            if !deleted.isEmpty { try await receive(.deleted(messageIDs: deleted.sorted())) }
            latest = page.historyId; pageToken = page.nextPageToken
        } while pageToken != nil
        try await receive(.checkpoint(.init(accountID: client.accountID, historyID: latest)))
    }

    private func fetch(_ ids: [String]) async throws -> (messages: [GmailMessage], deleted: [String]) {
        var messages: [GmailMessage] = [], deleted: [String] = []
        // Bounded batches avoid a task per message across an entire mailbox.
        for offset in stride(from: 0, to: ids.count, by: parallelFetches) {
            let batch = Array(ids[offset..<min(offset + parallelFetches, ids.count)])
            let results = try await withThrowingTaskGroup(of: (Int, GmailMessage?).self) { group in
                for (index, id) in batch.enumerated() {
                    group.addTask {
                        do { return (index, try await client.getMessage(id: id)) }
                        catch GmailError.http(status: 404, message: _, retryAfter: _) { return (index, nil) }
                    }
                }
                var values: [(Int, GmailMessage?)] = []
                for try await value in group { values.append(value) }
                return values.sorted { $0.0 < $1.0 }
            }
            for (index, message) in results {
                if let message { messages.append(message) } else { deleted.append(batch[index]) }
            }
        }
        return (messages, deleted)
    }
}
