import Foundation

public enum SyncPhase: String, Codable, Sendable { case initial, incremental }
public struct SyncCheckpoint: Codable, Sendable, Equatable {
    public let folderID: String
    /// Opaque nextLink while a round is in progress. Never reconstruct or edit its query.
    public let nextLink: URL?
    public let deltaLink: URL?
    public let phase: SyncPhase
    /// Mark-and-sweep generation, retained across initial backfill resumes.
    public let generation: String?
    public let processedCount: Int
    public init(folderID: String, nextLink: URL? = nil, deltaLink: URL? = nil, phase: SyncPhase = .incremental,
                generation: String? = nil, processedCount: Int = 0) {
        self.folderID = folderID; self.nextLink = nextLink; self.deltaLink = deltaLink; self.phase = phase
        self.generation = generation; self.processedCount = processedCount
    }
}
public struct SyncPage: Sendable, Equatable {
    public let changes: [MessageChange]
    public let checkpoint: SyncCheckpoint
    public let phase: SyncPhase
    public let isComplete: Bool
    public let processedCount: Int
    /// Exact total isn't provided by delta. UI should display a count with indeterminate progress.
    public var upserts: [MailMessage] { changes.filter { $0.removed == nil }.map(\.message) }
    public var removedIDs: [String] { changes.filter { $0.removed != nil }.map(\.id) }
}
public enum SyncEvent: Sendable, Equatable {
    /// Preserve old cached content while marking a fresh snapshot; sweep absent folder membership only at completion.
    case beginFullResync(folderID: String, generation: String)
    /// Atomically apply changes and checkpoint before returning from the callback (backpressure).
    case page(SyncPage)
}

extension GraphMailProvider {
    public func sync(folderID: String = "inbox", checkpoint: SyncCheckpoint? = nil,
                     onEvent: @Sendable (SyncEvent) async throws -> Void) async throws {
        try await sync(folderID: folderID, checkpoint: checkpoint, pageSize: 50, onEvent: onEvent)
    }
    public func sync(folderID: String, checkpoint initial: SyncCheckpoint?, pageSize: Int,
                     onEvent: @Sendable (SyncEvent) async throws -> Void) async throws {
        guard (1...1000).contains(pageSize), initial == nil || initial?.folderID == folderID else {
            throw OutlookError.invalidArgument("Invalid sync page size or checkpoint folder")
        }
        if let initial, initial.nextLink == nil && initial.deltaLink == nil {
            throw OutlookError.invalidArgument("A saved sync checkpoint must contain a nextLink or deltaLink")
        }
        let path = "me/mailFolders/\(GraphTransport.segment(folderID))/messages/delta"
        let query = [URLQueryItem(name: "$select", value: Self.summaryFields), .init(name: "$top", value: String(pageSize)),
                     .init(name: "$orderby", value: "receivedDateTime desc")]
        var next = initial?.nextLink ?? initial?.deltaLink
        var phase: SyncPhase = initial?.nextLink != nil ? (initial?.phase ?? .initial) : (initial == nil ? .initial : .incremental)
        var generation = phase == .initial ? (initial?.generation ?? UUID().uuidString) : nil
        var count = initial?.nextLink != nil ? (initial?.processedCount ?? 0) : 0
        var resetOnce = false; var seen = Set<URL>()
        if initial == nil, let generation { try await onEvent(.beginFullResync(folderID: folderID, generation: generation)) }
        while true {
            try Task.checkCancellation()
            let page: MailPage<MessageChange>
            do {
                page = try await get(MailPage<MessageChange>.self, path: path, query: query,
                    headers: ["Prefer": "IdType=\"ImmutableId\", odata.maxpagesize=\(pageSize)"], continuation: next)
            } catch let error as GraphHTTPError where error.requiresFullResync && !resetOnce {
                // Ignore Location links supplied with 410: start a known safe endpoint again.
                next = nil; phase = .initial; generation = UUID().uuidString; count = 0; resetOnce = true; seen.removeAll()
                try await onEvent(.beginFullResync(folderID: folderID, generation: generation!)); continue
            }
            guard page.nextLink != nil || page.deltaLink != nil,
                  !(page.nextLink != nil && page.deltaLink != nil) else { throw OutlookError.invalidResponse("Delta response needs exactly one continuation or final deltaLink") }
            if let link = page.nextLink ?? page.deltaLink { try transport.validate(link) }
            if let nextLink = page.nextLink, !seen.insert(nextLink).inserted { throw OutlookError.invalidResponse("Delta paging loop") }
            count += page.value.count
            let complete = page.nextLink == nil
            let saved = SyncCheckpoint(folderID: folderID, nextLink: page.nextLink,
                deltaLink: complete ? page.deltaLink : initial?.deltaLink, phase: complete ? .incremental : phase,
                generation: complete ? nil : generation, processedCount: count)
            try await onEvent(.page(.init(changes: page.value, checkpoint: saved, phase: phase, isComplete: complete, processedCount: count)))
            if complete { return }
            next = page.nextLink
        }
    }
}

/// Host adapters must scope this store by account. Apply page + checkpoint in one transaction.
/// During a full resync keep a generation table; at the final initial page remove unseen *folder membership*,
/// not messages belonging to another folder. Omitted delta properties are patches, not null replacements.
public protocol FolderSyncStore: Sendable {
    func checkpoint(folderID: String) async throws -> SyncCheckpoint?
    func apply(_ event: SyncEvent) async throws
}
