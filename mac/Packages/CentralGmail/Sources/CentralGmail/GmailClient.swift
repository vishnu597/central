import Foundation
import CentralAuth
import os
import Synchronization

public struct GmailRetryPolicy: Sendable {
    public let maximumRetries: Int
    public let initialDelay: TimeInterval
    public let maximumDelay: TimeInterval
    public let jitter: @Sendable () -> Double
    public init(maximumRetries: Int = 6, initialDelay: TimeInterval = 1, maximumDelay: TimeInterval = 60,
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1) }) {
        self.maximumRetries = max(0, maximumRetries)
        self.initialDelay = initialDelay.isFinite ? max(0, initialDelay) : 1
        self.maximumDelay = maximumDelay.isFinite ? max(0, maximumDelay) : 60
        self.jitter = jitter
    }
}

public struct GmailClient: GmailAPI {
    public let accountID: AccountID
    private let tokens: any AccessTokenProvider
    private let session: URLSession
    private let baseURL: URL
    private let retryPolicy: GmailRetryPolicy
    /// Shared by every client for the account (sync, mutations, sends), so they draw on one budget.
    private let pacer: GmailRequestPacer?
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(accountID: AccountID, tokenProvider: any AccessTokenProvider, session: URLSession? = nil,
                baseURL: URL = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me")!,
                retryPolicy: GmailRetryPolicy = .init(),
                pacer: GmailRequestPacer? = nil,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.accountID = accountID; self.tokens = tokenProvider
        let transport = URLSessionConfiguration.ephemeral
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: transport)
        self.baseURL = baseURL; self.retryPolicy = retryPolicy; self.pacer = pacer ?? .shared(for: accountID); self.sleep = sleep
    }

    public func profile() async throws -> GmailProfile { try await request(["profile"]) }
    public func labels() async throws -> [GmailLabel] { try await (request(["labels"]) as LabelsResponse).labels ?? [] }
    /// `users.settings.sendAs.list`: the primary address and every send-as alias, with signatures.
    public func sendAs() async throws -> [GmailSendAs] { try await (request(["settings", "sendAs"]) as SendAsResponse).sendAs ?? [] }

    public func listMessages(query: String? = nil, labelIDs: [String] = [], pageToken: String? = nil, pageSize: Int = 50, includeSpamTrash: Bool = false) async throws -> GmailPage<GmailMessage> {
        let page: MessagesResponse = try await request(["messages"], query: listQuery(query, labelIDs, pageToken, pageSize, includeSpamTrash))
        return .init(items: page.messages ?? [], nextPageToken: page.nextPageToken, estimatedTotal: page.resultSizeEstimate)
    }
    public func getMessage(id: String, format: MessageFormat = .full) async throws -> GmailMessage {
        try await request(["messages", id], query: [URLQueryItem(name: "format", value: format.rawValue)])
    }
    public func listThreads(query: String? = nil, labelIDs: [String] = [], pageToken: String? = nil, pageSize: Int = 50, includeSpamTrash: Bool = false) async throws -> GmailPage<GmailThread> {
        let page: ThreadsResponse = try await request(["threads"], query: listQuery(query, labelIDs, pageToken, pageSize, includeSpamTrash))
        return .init(items: page.threads ?? [], nextPageToken: page.nextPageToken, estimatedTotal: page.resultSizeEstimate)
    }
    public func getThread(id: String, format: MessageFormat = .full) async throws -> GmailThread {
        guard format != .raw else { throw GmailError.invalidArgument("Gmail threads.get does not support raw; fetch each message instead") }
        return try await request(["threads", id], query: [URLQueryItem(name: "format", value: format.rawValue)])
    }
    public func attachment(messageID: String, attachmentID: String) async throws -> Data {
        let body: MIMEBody = try await request(["messages", messageID, "attachments", attachmentID])
        guard let data = body.data else { throw GmailError.invalidResponse }
        return try Base64URL.decode(data)
    }
    public func modifyMessage(id: String, mutation: LabelMutation) async throws -> GmailMessage {
        try await request(["messages", id, "modify"], method: "POST", body: encode(mutation))
    }
    public func modifyThread(id: String, mutation: LabelMutation) async throws -> GmailThread {
        try await request(["threads", id, "modify"], method: "POST", body: encode(mutation))
    }
    public func batchModify(ids: [String], mutation: LabelMutation) async throws {
        guard ids.count <= 1000 else { throw GmailError.invalidArgument("Gmail batchModify accepts at most 1000 IDs") }
        guard !ids.isEmpty else { return }
        let _: EmptyResponse = try await request(["messages", "batchModify"], method: "POST", body: encode(BatchMutation(ids: ids, addLabelIds: mutation.addLabelIDs, removeLabelIds: mutation.removeLabelIDs)))
    }
    public func trashMessage(id: String) async throws -> GmailMessage { try await request(["messages", id, "trash"], method: "POST") }
    public func untrashMessage(id: String) async throws -> GmailMessage { try await request(["messages", id, "untrash"], method: "POST") }
    public func trashThread(id: String) async throws -> GmailThread { try await request(["threads", id, "trash"], method: "POST") }
    public func untrashThread(id: String) async throws -> GmailThread { try await request(["threads", id, "untrash"], method: "POST") }
    public func createDraft(_ message: RFC5322Message, threadID: String? = nil) async throws -> GmailDraft {
        try await request(["drafts"], method: "POST", body: encode(DraftRequest(message: RawMessage(raw: message.base64URL, threadId: threadID))), retryable: false)
    }
    public func updateDraft(id: String, message: RFC5322Message, threadID: String? = nil) async throws -> GmailDraft {
        try await request(["drafts", id], method: "PUT", body: encode(DraftRequest(message: RawMessage(raw: message.base64URL, threadId: threadID))))
    }
    public func getDraft(id: String, format: MessageFormat = .full) async throws -> GmailDraft {
        try await request(["drafts", id], query: [URLQueryItem(name: "format", value: format.rawValue)])
    }
    /// `users.drafts.list`. `query` uses Gmail search syntax (e.g. `rfc822msgid:<id>`).
    public func listDrafts(query: String? = nil, pageToken: String? = nil, pageSize: Int = 100) async throws -> GmailPage<GmailDraft> {
        var items = [URLQueryItem(name: "maxResults", value: String(min(500, max(1, pageSize))))]
        if let query { items.append(.init(name: "q", value: query)) }
        if let pageToken { items.append(.init(name: "pageToken", value: pageToken)) }
        let page: DraftsResponse = try await request(["drafts"], query: items)
        return .init(items: page.drafts ?? [], nextPageToken: page.nextPageToken, estimatedTotal: page.resultSizeEstimate)
    }
    public func deleteDraft(id: String) async throws {
        let _: EmptyResponse = try await request(["drafts", id], method: "DELETE")
    }
    public func sendDraft(id: String, messageID: String) async throws -> GmailMessage {
        try await sendRequest(["drafts", "send"], body: encode(DraftSend(id: id)), messageID: messageID)
    }
    public func send(_ message: RFC5322Message, threadID: String? = nil) async throws -> GmailMessage {
        try await sendRequest(["messages", "send"], body: encode(RawMessage(raw: message.base64URL, threadId: threadID)), messageID: message.messageID)
    }
    /// A found message proves delivery. An empty result is NOT proof of failure (indexing is eventual).
    public func findSentMessage(messageID: String) async throws -> GmailPage<GmailMessage> {
        guard !messageID.contains(where: { $0.isWhitespace || $0 == "\"" }) else { throw GmailError.invalidArgument("Invalid Message-ID") }
        return try await listMessages(query: "in:sent rfc822msgid:\(messageID)")
    }
    public func sync(from cursor: GmailHistoryCursor? = nil, receive: @Sendable (GmailSyncEvent) async throws -> Void) async throws {
        // Sync runs at background priority so the user's own actions keep a share of the budget.
        try await GmailRequestPacer.$isBackground.withValue(true) {
            try await GmailSyncEngine(client: self).sync(from: cursor, receive: receive)
        }
    }

    func history(startHistoryID: String, pageToken: String?) async throws -> HistoryPage {
        var query = [URLQueryItem(name: "startHistoryId", value: startHistoryID), URLQueryItem(name: "maxResults", value: "500")]
        if let pageToken { query.append(.init(name: "pageToken", value: pageToken)) }
        do { return try await request(["history"], query: query) }
        catch GmailError.http(status: 404, message: _, retryAfter: _) { throw GmailError.historyExpired }
    }

    public func watch(topicName: String, labelIDs: [String] = []) async throws -> WatchRegistration {
        guard topicName.hasPrefix("projects/"), topicName.contains("/topics/") else { throw GmailError.invalidArgument("Expected a full Pub/Sub topic resource name") }
        return try await request(["watch"], method: "POST", body: encode(WatchRequest(topicName: topicName, labelIds: labelIDs.isEmpty ? nil : labelIDs, labelFilterBehavior: labelIDs.isEmpty ? nil : "include")))
    }
    public func stopWatch() async throws { let _: EmptyResponse = try await request(["stop"], method: "POST") }

    private func sendRequest(_ path: [String], body: Data, messageID: String) async throws -> GmailMessage {
        do { return try await request(path, method: "POST", body: body, retryable: false) }
        catch let error as GmailError {
            if case let .http(status, _, _) = error, status >= 500 { throw GmailError.deliveryUncertain(messageID: messageID, status: status) }
            if error == .invalidResponse { throw GmailError.deliveryUncertain(messageID: messageID, status: nil) }
            throw error
        } catch let error as OAuthError { throw error }
        catch { throw GmailError.deliveryUncertain(messageID: messageID, status: nil) }
    }

    private func listQuery(_ query: String?, _ labelIDs: [String], _ pageToken: String?, _ pageSize: Int, _ includeSpamTrash: Bool) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "maxResults", value: String(min(500, max(1, pageSize))))]
        if includeSpamTrash { items.append(.init(name: "includeSpamTrash", value: "true")) }
        items += labelIDs.map { URLQueryItem(name: "labelIds", value: $0) }
        if let query { items.append(.init(name: "q", value: query)) }
        if let pageToken { items.append(.init(name: "pageToken", value: pageToken)) }
        return items
    }
    private func encode<T: Encodable>(_ body: T) throws -> Data { try JSONEncoder().encode(body) }

    private func request<T: Decodable & Sendable>(_ path: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil, retryable: Bool = true) async throws -> T {
        guard baseURL.scheme == "https" else { throw GmailError.invalidArgument("Gmail requires HTTPS") }
        var url = baseURL
        for segment in path {
            guard !segment.isEmpty, !segment.contains("/"), segment != ".", segment != ".." else { throw GmailError.invalidArgument("Invalid resource ID") }
            url.appendPathComponent(segment)
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        var token = try await tokens.accessToken(for: accountID)
        var refreshed = false
        var attempt = 0
        while true {
            try Task.checkCancellation()
            try await pacer?.acquire()
            var request = URLRequest(url: components.url!)
            request.httpMethod = method; request.httpBody = body
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if body != nil { request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type") }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw GmailError.invalidResponse }
            if response.statusCode == 401 {
                guard !refreshed else { throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .rejectedByProvider) }
                token = try await tokens.refreshAccessToken(for: accountID, rejectedToken: token)
                refreshed = true
                continue
            }
            if (200..<300).contains(response.statusCode) {
                await pacer?.succeeded()
                if T.self == EmptyResponse.self { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
                return try JSONDecoder().decode(T.self, from: data)
            }
            let after = retryAfter(response.value(forHTTPHeaderField: "Retry-After"))
            let failure = try? JSONDecoder().decode(APIError.self, from: data)
            let status = response.statusCode
            let rateLimited = Self.isRateLimited(status: status, failure: failure, body: data)
            Self.log.notice("Gmail \(method, privacy: .public) \(path.first ?? "", privacy: .public) -> HTTP \(status, privacy: .public) \(failure?.error.errors?.first?.reason ?? failure?.error.status ?? "", privacy: .public) attempt \(attempt, privacy: .public)")
            // A throttled request was rejected before Gmail acted on it, so even non-idempotent calls
            // (drafts, sends) can safely wait and retry. Server errors are retried only when idempotent.
            if (rateLimited || (retryable && (500...599).contains(status))), attempt < retryPolicy.maximumRetries {
                // Retry-After is a provider lower bound, not capped by our exponential backoff ceiling.
                let exponential = min(retryPolicy.maximumDelay, retryPolicy.initialDelay * pow(2, Double(attempt)))
                let delay = max(after ?? 0, exponential * min(1, max(0, retryPolicy.jitter())))
                attempt += 1
                // Hold every other request for this account too; otherwise the parallel fetches
                // keep spending the per-user budget and the limit never clears.
                if rateLimited { await pacer?.throttled(pause: delay) }
                try await sleep(delay)
                continue
            }
            // Gmail reports its per-user limits as 403 rateLimitExceeded. Normalize to 429 so callers
            // treat it as throttling (retry later), not as a permanent rejection of the change.
            throw GmailError.http(status: rateLimited ? 429 : status, message: failure?.error.message, retryAfter: after)
        }
    }

    static let log = Logger(subsystem: "studio.central.mac", category: "gmail")

    /// Gmail signals throttling as 429, or as 403 with a rate-limit reason. Newer error bodies
    /// sometimes omit `errors[]`, so the text is checked too.
    static func isRateLimited(status: Int, failure: APIError?, body: Data) -> Bool {
        if status == 429 { return true }
        guard status == 403 else { return false }
        let reasons: Set<String> = ["rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded", "RATE_LIMIT_EXCEEDED"]
        if failure?.error.errors?.contains(where: { reasons.contains($0.reason) }) == true { return true }
        if failure?.error.status == "RESOURCE_EXHAUSTED" { return true }
        let text = String(decoding: body.prefix(8192), as: UTF8.self)
        return text.contains("Quota exceeded") || text.contains("ateLimitExceeded") || text.contains("RATE_LIMIT_EXCEEDED")
    }

    private func retryAfter(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

private struct LabelsResponse: Decodable, Sendable { let labels: [GmailLabel]? }
private struct SendAsResponse: Decodable, Sendable { let sendAs: [GmailSendAs]? }
private struct MessagesResponse: Decodable, Sendable { let messages: [GmailMessage]?; let nextPageToken: String?; let resultSizeEstimate: Int? }
private struct ThreadsResponse: Decodable, Sendable { let threads: [GmailThread]?; let nextPageToken: String?; let resultSizeEstimate: Int? }
private struct DraftsResponse: Decodable, Sendable { let drafts: [GmailDraft]?; let nextPageToken: String?; let resultSizeEstimate: Int? }
private struct EmptyResponse: Decodable, Sendable {}
private struct RawMessage: Encodable { let raw: String; let threadId: String? }
private struct DraftRequest: Encodable { let message: RawMessage }
private struct DraftSend: Encodable { let id: String }
private struct BatchMutation: Encodable { let ids: [String]; let addLabelIds: [String]; let removeLabelIds: [String] }
private struct WatchRequest: Encodable { let topicName: String; let labelIds: [String]?; let labelFilterBehavior: String? }
struct APIError: Decodable {
    let error: Detail
    struct Detail: Decodable { let message: String?; let status: String?; let errors: [Reason]? }
    struct Reason: Decodable { let reason: String }
}

/// Client-side pacing for one Gmail account, shared by every client for it.
///
/// Gmail's per-user limit depends on the Cloud project's quota, and live runs saw it cut in at
/// about 140 calls a minute, far below the documented default. So the rate adapts: it starts
/// under that, halves (and every request for the account pauses) whenever Gmail throttles,
/// and creeps back up after a run of successes. Background sync keeps a few tokens in reserve
/// so the user's own actions (mark read, archive, drafts, sends) aren't stuck behind a backfill.
public actor GmailRequestPacer {
    private static let registry = Mutex<[AccountID: GmailRequestPacer]>([:])
    /// The one pacer for an account; Gmail's limit is per user, not per client instance.
    public static func shared(for accountID: AccountID) -> GmailRequestPacer {
        registry.withLock { pacers in
            if let pacer = pacers[accountID] { return pacer }
            let pacer = GmailRequestPacer()
            pacers[accountID] = pacer
            return pacer
        }
    }
    /// Disables pacing (tests against local fakes).
    public static let unpaced = GmailRequestPacer(requestsPerSecond: .infinity, burst: Int.max)

    /// Set for requests made by background work such as sync.
    @TaskLocal public static var isBackground = false

    public let minimumRate: Double
    public let maximumRate: Double
    private let burst: Double
    private let reserve: Double
    private let minimumPause: TimeInterval
    private let successesPerStep: Int
    public private(set) var rate: Double
    private var tokens: Double
    private var last = ContinuousClock.now
    private var pausedUntil: ContinuousClock.Instant?
    private var successes = 0

    public init(requestsPerSecond: Double = 2, minimumRate: Double = 1, maximumRate: Double = 20,
                burst: Int = 10, interactiveReserve: Int = 3, minimumPause: TimeInterval = 10, successesPerStep: Int = 30) {
        self.rate = max(0.01, requestsPerSecond)
        self.minimumRate = min(max(0.01, minimumRate), self.rate)
        self.maximumRate = max(maximumRate, self.rate)
        self.burst = Double(max(1, burst))
        self.reserve = Double(max(0, min(interactiveReserve, burst - 1)))
        self.tokens = Double(max(1, burst))
        self.minimumPause = max(0, minimumPause)
        self.successesPerStep = max(1, successesPerStep)
    }

    public func acquire() async throws {
        guard rate.isFinite else { return }
        // Background work leaves `reserve` tokens for interactive requests.
        let needed = Self.isBackground ? 1 + reserve : 1
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            if let pausedUntil, pausedUntil > now {
                try await Task.sleep(until: pausedUntil, clock: .continuous)
                continue
            }
            tokens = min(burst, tokens + (now - last).seconds * rate)
            last = now
            if tokens >= needed { tokens -= 1; return }
            try await Task.sleep(for: .seconds((needed - tokens) / rate))
        }
    }

    /// A request succeeded: after enough in a row, allow a little more.
    public func succeeded() {
        guard rate.isFinite else { return }
        successes += 1
        if successes >= successesPerStep {
            successes = 0
            rate = min(maximumRate, rate + 0.25)
        }
    }

    /// Gmail throttled a request: slow down and hold every request for the account.
    public func throttled(pause seconds: TimeInterval) {
        guard rate.isFinite else { return }
        // Requests already in flight get throttled together; count that as one signal, not several.
        if let pausedUntil, pausedUntil > ContinuousClock.now {
            pause(for: seconds)
            return
        }
        successes = 0
        rate = max(minimumRate, rate / 2)
        tokens = 0
        pause(for: max(seconds, minimumPause))
    }

    public func pause(for seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        let until = ContinuousClock.now + .seconds(seconds)
        if pausedUntil.map({ $0 < until }) ?? true { pausedUntil = until }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
