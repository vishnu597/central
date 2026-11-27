import Foundation

public enum SendState: String, Codable, Sendable { case ready, submitting, accepted, uncertain, confirmed }
public struct SendRecord: Codable, Sendable, Equatable {
    public let operationID: String
    public let draftID: String
    /// Set only if this header was added at draft creation. Reply/forward drafts can use immutable IDs alone.
    public let correlationID: String?
    public let createdAt: Date
    public var state: SendState
    public var confirmedMessageID: String?
    public init(operationID: String, draftID: String, correlationID: String? = nil, createdAt: Date = .now, state: SendState = .ready, confirmedMessageID: String? = nil) {
        self.operationID = operationID; self.draftID = draftID; self.correlationID = correlationID
        self.createdAt = createdAt; self.state = state; self.confirmedMessageID = confirmedMessageID
    }
}
/// A durable implementation is required in production. Claim must be transactional across all provider instances.
/// Never overwrite an existing operationID on insert; never reset accepted/submitting/uncertain to ready automatically.
public protocol SendLedger: Sendable {
    func insert(_ record: SendRecord) async throws
    func record(operationID: String) async throws -> SendRecord?
    func transition(operationID: String, from: SendState, to: SendState, confirmedMessageID: String?) async throws -> Bool
}

public extension SendLedger {
    func transition(operationID: String, from: SendState, to: SendState) async throws -> Bool {
        try await transition(operationID: operationID, from: from, to: to, confirmedMessageID: nil)
    }
}

/// Test/reference implementation. Does not survive process exit.
public actor MemorySendLedger: SendLedger {
    private var records: [String: SendRecord] = [:]
    public init() {}
    public func insert(_ record: SendRecord) throws {
        guard records[record.operationID] == nil else { throw OutlookError.invalidArgument("Operation already exists") }
        records[record.operationID] = record
    }
    public func record(operationID: String) -> SendRecord? { records[operationID] }
    public func transition(operationID: String, from: SendState, to: SendState, confirmedMessageID: String?) -> Bool {
        guard var record = records[operationID], record.state == from else { return false }
        record.state = to; record.confirmedMessageID = confirmedMessageID; records[operationID] = record; return true
    }
}
public enum SendOutcome: Sendable, Equatable {
    /// Graph accepted the submission. Delivery itself is asynchronous.
    case accepted
    case confirmed(messageID: String)
    /// No automatic resend is safe. Retry reconciliation later; absence from Sent Items is not proof of failure.
    case uncertain
}

actor SendCoordinator {
    private var active = Set<String>()
    func send(operationID: String, ledger: any SendLedger, provider: GraphMailProvider) async throws -> SendOutcome {
        guard active.insert(operationID).inserted else { throw OutlookError.sendAlreadyInProgress }
        defer { active.remove(operationID) }
        guard let record = try await ledger.record(operationID: operationID), !record.draftID.isEmpty else { throw OutlookError.missingSendRecord }
        if record.state != .ready { return try await reconcile(record, ledger: ledger, provider: provider) }
        // Validate a persisted draft before claiming. A new createDraft result alone isn't a send authorization.
        let draft = try await provider.message(id: record.draftID)
        if draft.isDraft == false {
            _ = try await ledger.transition(operationID: operationID, from: .ready, to: .confirmed, confirmedMessageID: draft.id)
            return .confirmed(messageID: draft.id)
        }
        guard draft.isDraft == true else { throw OutlookError.invalidResponse("Missing isDraft on send validation") }
        if let expected = record.correlationID {
            guard draft.internetMessageHeaders?.contains(where: { $0.name.lowercased() == GraphMailProvider.correlationHeader && $0.value == expected }) == true else {
                throw OutlookError.draftCorrelationMismatch
            }
        }
        try Task.checkCancellation()
        guard try await ledger.transition(operationID: operationID, from: .ready, to: .submitting) else { throw OutlookError.sendAlreadyInProgress }
        do {
            _ = try await provider.transport.request(provider.transport.url("me/messages/\(GraphTransport.segment(record.draftID))/send"),
                                                      method: "POST", safety: .never)
        } catch {
            let definitivelyRejected = (error as? GraphHTTPError).map { (400..<500).contains($0.status) && $0.status != 408 } ?? (error is OAuthError)
            _ = try await ledger.transition(operationID: operationID, from: .submitting, to: definitivelyRejected ? .ready : .uncertain)
            if definitivelyRejected || error is CancellationError { throw error }
            // Graph can accept a send before the transport reports failure. Check instead of replaying.
            var uncertain = record; uncertain.state = .uncertain
            return try await reconcile(uncertain, ledger: ledger, provider: provider)
        }
        _ = try await ledger.transition(operationID: operationID, from: .submitting, to: .accepted)
        return .accepted
    }
    func reconcile(_ record: SendRecord, ledger: any SendLedger, provider: GraphMailProvider) async throws -> SendOutcome {
        if record.state == .confirmed { return .confirmed(messageID: record.confirmedMessageID ?? record.draftID) }
        if let found = try await provider.findSentMessage(for: record) {
            _ = try await ledger.transition(operationID: record.operationID, from: record.state, to: .confirmed, confirmedMessageID: found.id)
            return .confirmed(messageID: found.id)
        }
        return record.state == .accepted ? .accepted : .uncertain
    }
}

extension GraphMailProvider {
    /// First check the immutable draft ID, then scan Sent Items headers. Header filtering isn't supported by Graph.
    /// The bounded scan can miss a very busy mailbox; that yields uncertain and never authorizes a resend.
    public func findSentMessage(for record: SendRecord, maximumPages: Int = 20) async throws -> GraphMessage? {
        guard maximumPages > 0 else { throw OutlookError.invalidArgument("maximumPages must be positive") }
        do {
            let existing = try await message(id: record.draftID)
            if existing.isDraft == false { return existing }
        } catch let error as GraphHTTPError where error.status == 404 { /* Sent copy can become visible later. */ }
        guard let correlation = record.correlationID else { return nil }
        return try await findSentMessage(correlationID: correlation, since: record.createdAt.addingTimeInterval(-300),
                                         maximumPages: maximumPages)
    }

    /// Scans Sent Items (newest first, sent on or after `since`) for the correlation header
    /// added at draft creation / `sendMail`. `nil` never proves the message wasn't sent.
    public func findSentMessage(correlationID correlation: String, since date: Date, maximumPages: Int = 20) async throws -> GraphMessage? {
        guard maximumPages > 0 else { throw OutlookError.invalidArgument("maximumPages must be positive") }
        let since = ISO8601DateFormatter().string(from: date)
        var next: URL?; var seen = Set<URL>()
        for _ in 0..<maximumPages {
            let page = try await get(GraphPage<GraphMessage>.self, path: "me/mailFolders/sentitems/messages", query: [
                .init(name: "$select", value: "id,isDraft,sentDateTime,internetMessageHeaders"), .init(name: "$top", value: "100"),
                .init(name: "$filter", value: "sentDateTime ge \(since)"), .init(name: "$orderby", value: "sentDateTime desc")], continuation: next)
            if let match = page.value.first(where: { $0.isDraft == false && $0.internetMessageHeaders?.contains(where: {
                $0.name.lowercased() == Self.correlationHeader && $0.value == correlation
            }) == true }) { return match }
            guard let link = page.nextLink else { return nil }
            guard seen.insert(link).inserted else { throw OutlookError.invalidResponse("Sent Items paging loop") }
            next = link
        }
        return nil
    }
}
