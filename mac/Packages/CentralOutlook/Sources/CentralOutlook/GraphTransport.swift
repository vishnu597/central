import Foundation
import os

public struct GraphHTTPError: Error, Sendable, Equatable {
    public let status: Int
    public let code: String?
    public let message: String?
    public let requestID: String?
    public let retryAfter: TimeInterval?
    public var requiresFullResync: Bool {
        status == 410 || ["syncstatenotfound", "resyncrequired", "invaliddeltatoken"].contains(code?.lowercased() ?? "")
    }
    public var isThrottled: Bool { status == 429 || status == 503 }
    init(status: Int, code: String? = nil, message: String? = nil, requestID: String? = nil, retryAfter: TimeInterval? = nil) {
        self.status = status; self.code = code; self.message = message
        self.requestID = requestID; self.retryAfter = retryAfter
    }
}

public enum OutlookError: Error, Sendable, Equatable {
    case invalidURL, untrustedContinuation, invalidResponse(String), invalidArgument(String)
    case unsupportedAttachment, uploadExpired, missingSendRecord, sendAlreadyInProgress
    case sendOutcomeUnknown, draftCorrelationMismatch
}

public struct GraphRetryPolicy: Sendable {
    public var maximumRetries: Int
    public var baseDelay: TimeInterval
    public var maximumBackoff: TimeInterval
    public var jitter: @Sendable () -> Double
    public var sleep: @Sendable (TimeInterval) async throws -> Void
    public init(maximumRetries: Int = 4, baseDelay: TimeInterval = 1, maximumBackoff: TimeInterval = 60,
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1.5) },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
                    try await Task.sleep(for: .seconds(seconds))
                }) {
        self.maximumRetries = max(0, maximumRetries); self.baseDelay = max(0, baseDelay)
        self.maximumBackoff = max(0, maximumBackoff); self.jitter = jitter; self.sleep = sleep
    }
    func delay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        // Retry-After is a lower bound and is never shortened by the local backoff cap.
        max(retryAfter ?? 0, min(maximumBackoff, baseDelay * pow(2, Double(attempt))) * max(0, jitter()))
    }
    public static func retryAfter(_ value: String?, now: Date = .now) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite { return max(0, seconds) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}

// A continuation or attachment redirect must never forward a bearer token to another host.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GraphResponse: Sendable {
    let data: Data
    let status: Int
    let headers: [String: String]
}

enum RetrySafety: Sendable { case idempotent, never }

struct GraphTransport: Sendable {
    let baseURL: URL
    let accountID: AccountID
    let tokens: any AccessTokenProvider
    let session: URLSession
    let retry: GraphRetryPolicy
    private let redirects = NoRedirects()

    init(baseURL: URL, accountID: AccountID, tokens: any AccessTokenProvider, session: URLSession, retry: GraphRetryPolicy) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil,
              baseURL.query == nil, baseURL.fragment == nil else { throw OutlookError.invalidURL }
        self.baseURL = baseURL; self.accountID = accountID; self.tokens = tokens; self.session = session; self.retry = retry
    }
    static func segment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? ""
    }
    func url(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw OutlookError.invalidURL }
        c.percentEncodedPath = c.percentEncodedPath.trimmingTrailingSlash + "/" + path
        c.queryItems = query.isEmpty ? nil : query
        guard let url = c.url else { throw OutlookError.invalidURL }; return url
    }
    func validate(_ url: URL) throws {
        guard url.scheme == "https", url.host?.lowercased() == baseURL.host?.lowercased(),
              url.port == baseURL.port, url.user == nil, url.password == nil, url.fragment == nil,
              url.path.hasPrefix(baseURL.path.trimmingTrailingSlash + "/") else {
            throw OutlookError.untrustedContinuation
        }
    }
    func request(_ url: URL, method: String = "GET", body: Data? = nil,
                 headers: [String: String] = [:], safety: RetrySafety = .idempotent,
                 authenticated: Bool = true) async throws -> GraphResponse {
        try await perform(url, method: method, body: body, headers: headers, safety: safety,
                          authenticated: authenticated) { request in
            let (data, response) = try await session.data(for: request, delegate: redirects)
            return (data, response)
        }
    }
    /// URLSession streams to a temporary file, avoiding a full large-attachment allocation.
    func download(_ url: URL, to destination: URL) async throws {
        let result: (URL, HTTPURLResponse) = try await perform(url, method: "GET", body: nil, headers: [:],
                                                               safety: .idempotent, authenticated: true) { request in
            let (file, response) = try await session.download(for: request, delegate: redirects)
            return (file, response)
        }
        defer { try? FileManager.default.removeItem(at: result.0) }
        // Use a caller-owned fresh path. Never silently replace an existing local attachment.
        try FileManager.default.moveItem(at: result.0, to: destination)
    }
    private func makeRequest(_ url: URL, method: String, body: Data?, headers: [String: String],
                             authenticated: Bool, rejectedToken: String?) async throws -> (URLRequest, String?) {
        if authenticated { try validate(url) }
        else {
            guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { throw OutlookError.invalidURL }
        }
        var request = URLRequest(url: url); request.httpMethod = method; request.httpBody = body
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var token: String?
        if authenticated {
            // A rejected token is handed back so concurrent 401s share one refresh (CentralAuth).
            let bearer = if let rejectedToken {
                try await tokens.refreshAccessToken(for: accountID, rejectedToken: rejectedToken)
            } else {
                try await tokens.accessToken(for: accountID)
            }
            token = bearer
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            request.setValue("IdType=\"ImmutableId\"", forHTTPHeaderField: "Prefer")
        }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return (request, token)
    }
    private func perform<T: Sendable>(
        _ url: URL, method: String, body: Data?, headers: [String: String], safety: RetrySafety, authenticated: Bool,
        execute: (URLRequest) async throws -> (T, URLResponse)
    ) async throws -> (T, HTTPURLResponse) {
        var attempt = 0; var refreshed = false; var rejectedToken: String?
        while true {
            try Task.checkCancellation()
            let (request, token) = try await makeRequest(url, method: method, body: body, headers: headers,
                                                         authenticated: authenticated, rejectedToken: rejectedToken)
            rejectedToken = nil
            let (value, response) = try await execute(request)
            guard let http = response as? HTTPURLResponse else { throw OutlookError.invalidResponse("Non-HTTP response") }
            if (200..<300).contains(http.statusCode) { return (value, http) }
            // Download failures also need cleanup; don't read an arbitrarily large response into memory.
            let errorData: Data?
            if let data = value as? Data { errorData = data }
            else if let file = value as? URL {
                errorData = try? Data(contentsOf: file, options: .mappedIfSafe)
                try? FileManager.default.removeItem(at: file)
            } else { errorData = nil }
            if authenticated && http.statusCode == 401 {
                if refreshed { throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .rejectedByProvider) }
                refreshed = true; rejectedToken = token ?? ""; continue
            }
            let error = Self.error(http, data: errorData)
            Self.log.error("Graph \(method, privacy: .public) \(url.path, privacy: .public) -> HTTP \(http.statusCode) \(error.code ?? "-", privacy: .public): \(error.message ?? "-", privacy: .public) attempt \(attempt)")
            if safety == .idempotent && error.isThrottled && attempt < retry.maximumRetries {
                try await retry.sleep(retry.delay(attempt: attempt, retryAfter: error.retryAfter))
                attempt += 1; continue
            }
            throw error
        }
    }
    private static let log = Logger(subsystem: "studio.central.mac", category: "outlook")
    private static func error(_ response: HTTPURLResponse, data: Data?) -> GraphHTTPError {
        let json = data.flatMap { try? Wire.decoder().decode(JSONValue.self, from: $0) }
        return GraphHTTPError(status: response.statusCode, code: json?["error"]?["code"]?.string,
                              message: json?["error"]?["message"]?.string,
                              requestID: response.value(forHTTPHeaderField: "request-id"),
                              retryAfter: GraphRetryPolicy.retryAfter(response.value(forHTTPHeaderField: "Retry-After")))
    }
}

private extension GraphTransport {
    // Keep one retry/auth loop for both in-memory JSON and streamed file downloads.
    func perform(_ url: URL, method: String, body: Data?, headers: [String: String], safety: RetrySafety,
                 authenticated: Bool, execute: (URLRequest) async throws -> (Data, URLResponse)) async throws -> GraphResponse {
        let result: (Data, HTTPURLResponse) = try await perform(url, method: method, body: body, headers: headers,
                                                               safety: safety, authenticated: authenticated, execute: execute)
        var fields: [String: String] = [:]
        for (key, value) in result.1.allHeaderFields { fields[String(describing: key).lowercased()] = String(describing: value) }
        return GraphResponse(data: result.0, status: result.1.statusCode, headers: fields)
    }
}

private extension String {
    var trimmingTrailingSlash: String { hasSuffix("/") ? String(dropLast()) : self }
}
