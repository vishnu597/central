import Foundation

public enum SyncCursorKind: String, Codable, Sendable, Hashable {
    /// Gmail `historyId` (account-wide).
    case gmailHistoryId
    /// Microsoft Graph `@odata.deltaLink` / in-progress `nextLink` (per folder).
    case graphDeltaLink
}

/// An opaque resume point owned by a provider. Persist it in the same transaction as the
/// batch that produced it, and hand every saved cursor back on the next `sync` call.
public struct SyncCursor: Codable, Sendable, Hashable {
    /// Empty for account-wide cursors (Gmail); the folder provider id for per-folder cursors (Graph).
    public var scope: String
    public var kind: SyncCursorKind
    /// Provider-defined value (a history id, or JSON for a Graph checkpoint). Never edit it.
    public var value: String

    public init(scope: String = "", kind: SyncCursorKind, value: String) {
        self.scope = scope
        self.kind = kind
        self.value = value
    }
}

public enum SyncPhase: String, Codable, Sendable, Hashable {
    /// The newest mail (the inbox's first page) on a first sync: show it immediately.
    case initial
    /// Older history, page by page, newest first.
    case backfill
    /// Changes since the last cursor (Gmail history, Graph delta).
    case incremental
}

/// One durable unit of sync work: apply the changes and save `cursor` atomically, and only
/// then return from the event handler (that is the provider's backpressure).
public struct SyncBatch: Sendable, Hashable {
    public var phase: SyncPhase
    /// Empty for account-wide batches (Gmail); the folder provider id for per-folder delta (Graph).
    public var scope: String
    public var upserts: [RemoteMessage]
    /// Messages that no longer exist anywhere in the mailbox.
    public var deletedMessageIDs: [String]
    /// Messages that left `scope` (Graph delta `@removed`: moved out or deleted). Drop that
    /// folder membership; a message left in no folder at all is removed locally.
    public var removedFromScope: [String]
    public var cursor: SyncCursor?
    /// Messages processed so far in this phase, and the provider's estimate of the total.
    public var processed: Int
    public var estimatedTotal: Int?

    public init(phase: SyncPhase, scope: String = "", upserts: [RemoteMessage] = [], deletedMessageIDs: [String] = [],
                removedFromScope: [String] = [], cursor: SyncCursor? = nil, processed: Int = 0, estimatedTotal: Int? = nil) {
        self.phase = phase
        self.scope = scope
        self.upserts = upserts
        self.deletedMessageIDs = deletedMessageIDs
        self.removedFromScope = removedFromScope
        self.cursor = cursor
        self.processed = processed
        self.estimatedTotal = estimatedTotal
    }
}

public enum ProviderSyncEvent: Sendable, Hashable {
    /// A full snapshot of `scope` begins (first sync, or the provider lost its history).
    /// Keep the existing cache; remember which messages the snapshot visits.
    case snapshotStarted(scope: String)
    case batch(SyncBatch)
    /// Every remote message in `scope` was visited since `snapshotStarted`; local messages
    /// that were not seen may be removed.
    case snapshotCompleted(scope: String)
}
