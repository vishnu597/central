import Foundation
import CentralAuth

public struct GmailRetryPolicy: Sendable {
    public let maximumRetries: Int
    public let initialDelay: TimeInterval
    public let maximumDelay: TimeInterval
    public let jitter: @Sendable () -> Double
    public init(maximumRetries: Int = 4, initialDelay: TimeInterval = 1, maximumDelay: TimeInterval = 60,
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
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(accountID: AccountID, tokenProvider: any AccessTokenProvider, session: URLSession? = nil,
                baseURL: URL = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me")!,
                retryPolicy: GmailRetryPolicy = .init(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.accountID = accountID; self.tokens = tokenProvider
        let transport = URLSessionConfiguration.ephemeral
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: transport)
        self.baseURL = baseURL; self.retryPolicy = retryPolicy; self.sleep = sleep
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
        try await GmailSyncEngine(client: self).sync(from: cursor, receive: receive)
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
                if T.self == EmptyResponse.self { return try JSONDecoder().decode(T.self, from: Data("{}".utf8)) }
                return try JSONDecoder().decode(T.self, from: data)
            }
            let after = retryAfter(response.value(forHTTPHeaderField: "Retry-After"))
            let failure = try? JSONDecoder().decode(APIError.self, from: data)
            let status = response.statusCode
            let rateLimited = status == 429 || (status == 403 && failure?.error.errors?.contains(where: { ["rateLimitExceeded", "userRateLimitExceeded"].contains($0.reason) }) == true)
            if retryable, (rateLimited || (500...599).contains(status)), attempt < retryPolicy.maximumRetries {
                // Retry-After is a provider lower bound, not capped by our exponential backoff ceiling.
                let exponential = min(retryPolicy.maximumDelay, retryPolicy.initialDelay * pow(2, Double(attempt)))
                let delay = max(after ?? 0, exponential * min(1, max(0, retryPolicy.jitter())))
                attempt += 1
                try await sleep(delay)
                continue
            }
            throw GmailError.http(status: status, message: failure?.error.message, retryAfter: after)
        }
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
private struct APIError: Decodable {
    let error: Detail
    struct Detail: Decodable { let message: String?; let errors: [Reason]? }
    struct Reason: Decodable { let reason: String }
}
