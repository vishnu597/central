import Foundation
import Testing
@testable import CentralOutlook

actor TokenStub: AccessTokenProvider {
    /// `false` for a plain token read, `true` for a refresh after a rejected token.
    var refreshes: [Bool] = []
    var failRefresh = false
    func accessToken(for accountID: AccountID) throws -> String {
        refreshes.append(false)
        return "access-token"
    }
    func refreshAccessToken(for accountID: AccountID, rejectedToken: String) throws -> String {
        refreshes.append(true)
        if failRefresh { throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .revokedOrExpired) }
        return "refreshed-token"
    }
}

struct MockStep: Sendable {
    var status = 200
    var headers: [String: String] = ["Content-Type": "application/json"]
    var body: Data = Data("{}".utf8)
    var error: URLError?
    var check: @Sendable (URLRequest) throws -> Void = { _ in }
    init(_ json: String = "{}", status: Int = 200, headers: [String: String] = [:], error: URLError? = nil,
         check: @escaping @Sendable (URLRequest) throws -> Void = { _ in }) {
        self.status = status; self.headers.merge(headers) { _, new in new }; body = Data(json.utf8)
        self.error = error; self.check = check
    }
    static func fixture(_ name: String, check: @escaping @Sendable (URLRequest) throws -> Void = { _ in }) throws -> Self {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
        return MockStep(try String(contentsOf: url, encoding: .utf8), check: check)
    }
}

actor MockScenario {
    var steps: [MockStep]
    var requests: [URLRequest] = []
    init(_ steps: [MockStep]) { self.steps = steps }
    func handle(_ request: URLRequest) throws -> MockStep {
        requests.append(request)
        guard !steps.isEmpty else { throw OutlookError.invalidResponse("Unexpected mock request: \(request.httpMethod ?? "") \(request.url?.path ?? "")") }
        let step = steps.removeFirst(); try step.check(request)
        return step
    }
    var remaining: Int { steps.count }
}
private actor MockRegistry {
    static let shared = MockRegistry()
    var scenarios: [String: MockScenario] = [:]
    func register(_ id: String, scenario: MockScenario) { scenarios[id] = scenario }
    func scenario(_ id: String) -> MockScenario? { scenarios[id] }
}

/// URLProtocol callbacks are owned by URLSession; only the task state needs explicit locking.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var loadingTask: Task<Void, Never>?
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let work = Task {
            do {
                let id = request.value(forHTTPHeaderField: "X-Test-ID") ?? ""
                guard let scenario = await MockRegistry.shared.scenario(id) else { throw URLError(.badServerResponse) }
                let step = try await scenario.handle(request)
                try Task.checkCancellation()
                if let error = step.error { throw error }
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: url, statusCode: step.status,
                                                           httpVersion: "HTTP/1.1", headerFields: step.headers))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: step.body)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        lock.withLock { if stopped { work.cancel() } else { loadingTask = work } }
    }
    override func stopLoading() { lock.withLock { stopped = true; loadingTask?.cancel(); loadingTask = nil } }
}

struct Harness: Sendable {
    let provider: GraphMailProvider
    let scenario: MockScenario
    let tokens: TokenStub
    let session: URLSession
    static func make(_ steps: [MockStep], retry: GraphRetryPolicy = .init(maximumRetries: 0)) async throws -> Self {
        let id = UUID().uuidString; let scenario = MockScenario(steps); let tokens = TokenStub()
        await MockRegistry.shared.register(id, scenario: scenario)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Test-ID": id]; config.urlCache = nil
        let session = URLSession(configuration: config)
        return try Self(provider: GraphMailProvider(accountID: "outlook-test", tokens: tokens, session: session, retry: retry), scenario: scenario, tokens: tokens, session: session)
    }
    func done() async { #expect(await scenario.remaining == 0); session.invalidateAndCancel() }
}

actor Recorder<Value: Sendable> {
    var values: [Value] = []
    func add(_ value: Value) { values.append(value) }
}
func jsonBody(_ request: URLRequest) -> JSONValue {
    do {
    let body: Data
    if let data = request.httpBody { body = data }
    else if let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(buffer, count: count) }
        body = data
    } else { throw OutlookError.invalidResponse("Missing request body") }
    return try Wire.decoder().decode(JSONValue.self, from: body)
    } catch { Issue.record(error); return .null }
}
func query(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
}
