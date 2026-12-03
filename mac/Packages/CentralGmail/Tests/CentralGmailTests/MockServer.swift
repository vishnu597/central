import Foundation
import Testing
import CentralAuth
@testable import CentralGmail

struct MockReply: Sendable {
    let status: Int
    let headers: [String: String]
    let data: Data
    init(_ status: Int = 200, headers: [String: String] = [:], data: Data = Data("{}".utf8)) {
        self.status = status; self.headers = headers; self.data = data
    }
    static func json(_ text: String, status: Int = 200) -> Self { .init(status, data: Data(text.utf8)) }
    static func fixture(_ name: String, status: Int = 200) throws -> Self { .init(status, data: try loadFixture(name)) }
}

final class MockServer: @unchecked Sendable {
    let host = UUID().uuidString.lowercased() + ".test"
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> MockReply?
    init(handler: @escaping @Sendable (URLRequest) throws -> MockReply?) {
        self.handler = handler
        MockProtocol.registry.register(self)
    }
    var requests: [URLRequest] { lock.withLock { recorded } }
    func reply(_ request: URLRequest) throws -> MockReply? {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096), body = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            request.httpBody = body
        }
        lock.withLock { recorded.append(request) }
        return try handler(request)
    }
    func client(tokens: any AccessTokenProvider = TestTokens(), retryPolicy: GmailRetryPolicy = .init(initialDelay: 0),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in }) -> GmailClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        return GmailClient(accountID: "account-a", tokenProvider: tokens, session: URLSession(configuration: config),
                           baseURL: URL(string: "https://\(host)/gmail/v1/users/me")!, retryPolicy: retryPolicy, pacer: .unpaced, sleep: sleep)
    }
}

private final class MockProtocol: URLProtocol, @unchecked Sendable {
    static let registry = Registry()
    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var servers: [String: MockServer] = [:]
        func register(_ server: MockServer) { lock.withLock { servers[server.host] = server } }
        func server(_ host: String) -> MockServer? { lock.withLock { servers[host] } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let server = try #require(Self.registry.server(request.url!.host!))
            guard let reply = try server.reply(request) else { return } // Intentionally pending until cancelled.
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

actor TestTokens: AccessTokenProvider {
    private(set) var refreshCount = 0
    func accessToken(for accountID: AccountID) -> String { "initial-token" }
    func refreshAccessToken(for accountID: AccountID, rejectedToken: String) -> String { refreshCount += 1; return "fresh-token" }
}

actor RecordingSink: GmailSyncSink {
    private(set) var events: [GmailSyncEvent] = []
    private var saved: GmailHistoryCursor?
    init(cursor: GmailHistoryCursor? = nil) { saved = cursor }
    func cursor(for accountID: AccountID) -> GmailHistoryCursor? { saved }
    func receive(_ event: GmailSyncEvent, accountID: AccountID) {
        events.append(event)
        if case let .checkpoint(cursor) = event { saved = cursor }
    }
}

actor Delays {
    private(set) var values: [TimeInterval] = []
    func record(_ value: TimeInterval) { values.append(value) }
}

final class RequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

func loadFixture(_ name: String, extension ext: String = "json") throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")))
}
func query(_ request: URLRequest, _ key: String) -> String? {
    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == key }?.value
}
func jsonBody(_ request: URLRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
}
