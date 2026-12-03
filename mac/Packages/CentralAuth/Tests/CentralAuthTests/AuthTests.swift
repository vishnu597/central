import Foundation
import Testing
@testable import CentralAuth

private final class AuthURLProtocol: URLProtocol, @unchecked Sendable {
    static let routes = Routes()
    final class Routes: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [String: @Sendable (URLRequest) throws -> (Int, Data)] = [:]
        func register(_ host: String, handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
            lock.withLock { handlers[host] = handler }
        }
        func handler(_ host: String) -> (@Sendable (URLRequest) throws -> (Int, Data))? { lock.withLock { handlers[host] } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = try #require(Self.routes.handler(request.url!.host!))
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private actor MemoryCredentials: CredentialStore {
    var values: [String: OAuthCredential] = [:]
    func load(accountID: String) -> OAuthCredential? { values[accountID] }
    func save(_ credential: OAuthCredential, accountID: String) { values[accountID] = credential }
    func delete(accountID: String) { values[accountID] = nil }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@MainActor private struct Authorizer: OAuthAuthorizing {
    let callback: @Sendable (URL) throws -> URL
    func authorize(url: URL, callbackScheme: String) throws -> URL { try callback(url) }
}

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
}

private func setup(handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) -> (OAuthClient, MemoryCredentials) {
    let host = UUID().uuidString.lowercased() + ".test"
    AuthURLProtocol.routes.register(host, handler: handler)
    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.protocolClasses = [AuthURLProtocol.self]
    let config = OAuthConfiguration(clientID: "configured-client-id", authorizationEndpoint: URL(string: "https://\(host)/authorize")!,
                                    tokenEndpoint: URL(string: "https://\(host)/token")!, revocationEndpoint: URL(string: "https://\(host)/revoke")!,
                                    redirectURI: URL(string: "com.example.central:/oauth")!, scopes: ["https://www.googleapis.com/auth/gmail.modify"])
    let store = MemoryCredentials()
    return (OAuthClient(configuration: config, store: store, session: URLSession(configuration: sessionConfig)), store)
}

private func form(_ request: URLRequest) -> [String: String] {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
    let text = String(data: body, encoding: .utf8) ?? ""
    let query = URLComponents(string: "https://test/?" + text)?.queryItems ?? []
    return Dictionary(query.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { lhs, _ in lhs })
}

@Test func pkceMatchesRFC7636() throws {
    let value = try PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    #expect(value.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let random = try PKCE.generate()
    #expect(random.verifier.count == 43)
    #expect(throws: OAuthError.self) { try PKCE(verifier: "short") }
}

@Test @MainActor func authorizationExchangesCodeAndPKCE() async throws {
    let (client, store) = setup { request in
        let fields = form(request)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(fields["grant_type"] == "authorization_code")
        #expect(fields["code"] == "a+b/c")
        #expect(fields["client_id"] == "configured-client-id")
        #expect(fields["code_verifier"]?.count == 43)
        return (200, try fixture("authorization"))
    }
    let authorizer = Authorizer { url in
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(items.first(where: { $0.name == "code_challenge_method" })?.value == "S256")
        let state = try #require(items.first(where: { $0.name == "state" })?.value)
        var callback = URLComponents(string: "com.example.central:/oauth")!
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "a+b/c")]
        return callback.url!
    }
    let credential = try await client.authenticate(accountID: "a", authorizer: authorizer)
    #expect(credential.refreshToken == "initial-refresh")
    #expect(await store.load(accountID: "a") == credential)
}

@Test @MainActor func callbackStateIsCheckedBeforeTokenExchange() async throws {
    let calls = Counter()
    let (client, _) = setup { _ in calls.increment(); return (200, try fixture("authorization")) }
    let authorizer = Authorizer { _ in URL(string: "com.example.central:/oauth?state=wrong&code=code")! }
    await #expect(throws: OAuthError.stateMismatch) { try await client.authenticate(accountID: "a", authorizer: authorizer) }
    #expect(calls.value == 0)
}

@Test func expiryRefreshIsSingleFlightAndPreservesRefreshToken() async throws {
    let calls = Counter()
    let (client, store) = setup { request in
        calls.increment()
        #expect(form(request)["refresh_token"] == "refresh-a")
        return (200, try fixture("refresh"))
    }
    await store.save(.init(accessToken: "old", refreshToken: "refresh-a", expiresAt: .distantPast), accountID: "a")
    try await withThrowingTaskGroup(of: String.self) { group in
        for _ in 0..<20 { group.addTask { try await client.accessToken(for: "a") } }
        for try await token in group { #expect(token == "refreshed-access") }
    }
    #expect(calls.value == 1)
    #expect(await store.load(accountID: "a")?.refreshToken == "refresh-a")
    let token = try await client.refreshAccessToken(for: "a", rejectedToken: "old")
    #expect(token == "refreshed-access")
    #expect(calls.value == 1)
}

@Test func revokedCredentialRequiresReauthenticationAndIsAccountIsolated() async throws {
    let (client, store) = setup { _ in (400, try fixture("invalid-grant")) }
    let credential = OAuthCredential(accessToken: "expired", refreshToken: "refresh", expiresAt: .distantPast)
    await store.save(credential, accountID: "a")
    await store.save(credential, accountID: "b")
    await #expect(throws: OAuthError.reauthenticationRequired(accountID: "a", reason: .revokedOrExpired)) { try await client.accessToken(for: "a") }
    #expect(await store.load(accountID: "a") == nil)
    #expect(await store.load(accountID: "b") == credential)
}

@Test func disconnectDeletesEvenWhenRevocationFails() async throws {
    let (client, store) = setup { _ in (503, Data()) }
    await store.save(.init(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture), accountID: "a")
    await #expect(throws: OAuthError.tokenEndpoint(status: 503, code: nil)) { try await client.disconnect(accountID: "a") }
    #expect(await store.load(accountID: "a") == nil)
    await #expect(throws: OAuthError.reauthenticationRequired(accountID: "a", reason: .missingCredential)) { try await client.accessToken(for: "a") }
}

@Test func missingRefreshTokenIsTypedAndDoesNotCallEndpoint() async throws {
    let calls = Counter()
    let (client, store) = setup { _ in calls.increment(); return (500, Data()) }
    await store.save(.init(accessToken: "a", refreshToken: nil, expiresAt: .distantPast), accountID: "a")
    await #expect(throws: OAuthError.reauthenticationRequired(accountID: "a", reason: .missingRefreshToken)) { try await client.accessToken(for: "a") }
    #expect(calls.value == 0)
}

@Test @MainActor func reconnectPassesLoginHint() async throws {
    let (client, _) = setup { _ in (200, try fixture("authorization")) }
    let seen = Counter()
    let authorizer = Authorizer { url in
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(items.first(where: { $0.name == "login_hint" })?.value == "me@example.com")
        seen.increment()
        let state = try #require(items.first(where: { $0.name == "state" })?.value)
        var callback = URLComponents(string: "com.example.central:/oauth")!
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "c")]
        return callback.url!
    }
    try await client.authenticate(accountID: "a", authorizer: authorizer, loginHint: "me@example.com")
    #expect(seen.value == 1)
}

@Test func googleDefaultsRequestIMAPScopeAlongsideGmailModify() {
    let scopes = OAuthConfiguration.defaultGoogleScopes
    #expect(scopes.contains("https://www.googleapis.com/auth/gmail.modify"))
    #expect(scopes.contains(OAuthConfiguration.gmailIMAPScope))
    #expect(OAuthConfiguration.gmailIMAPScope == "https://mail.google.com/")
}

@Test func grantedScopesComeFromTokenResponseAndDetectOlderGrants() async throws {
    // The refresh response reports only gmail.modify: a grant from before IMAP was requested.
    let (client, store) = setup { _ in (200, try fixture("refresh")) }
    await store.save(.init(accessToken: "old", refreshToken: "refresh-a", expiresAt: .distantPast), accountID: "a")
    #expect(await client.grantedScopes(for: "a") == [])
    #expect(await store.load(accountID: "a")?.grants(OAuthConfiguration.gmailIMAPScope) == nil)
    _ = try await client.accessToken(for: "a")
    #expect(await client.grantedScopes(for: "a") == ["https://www.googleapis.com/auth/gmail.modify"])
    #expect(await store.load(accountID: "a")?.grants(OAuthConfiguration.gmailIMAPScope) == false)
    #expect(await client.grantedScopes(for: "missing") == nil)

    let full = OAuthCredential(accessToken: "t", refreshToken: nil, expiresAt: .distantFuture,
                               scopes: OAuthConfiguration.defaultGoogleScopes)
    #expect(full.grants(OAuthConfiguration.gmailIMAPScope) == true)
}
