import CentralCore
import Foundation
import os

public actor OAuthClient: AccessTokenProvider {
    private let configuration: OAuthConfiguration
    private let store: any CredentialStore
    private let session: URLSession
    private let now: @Sendable () -> Date
    private var refreshes: [AccountID: Task<OAuthCredential, any Error>] = [:]
    private var revisions: [AccountID: UInt64] = [:]

    public init(configuration: OAuthConfiguration, store: any CredentialStore,
                session: URLSession? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.store = store
        let transport = URLSessionConfiguration.ephemeral
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.urlCredentialStorage = nil
        self.session = session ?? URLSession(configuration: transport)
        self.now = now
    }

    /// Supply a stable, app-owned account identifier, not an unverified callback parameter.
    /// `loginHint` pre-selects an address on the provider's sign-in page (reconnecting an account).
    @discardableResult
    public func authenticate(accountID: AccountID, authorizer: any OAuthAuthorizing, loginHint: String? = nil) async throws -> OAuthCredential {
        try validateConfiguration()
        let revision = revisions[accountID, default: 0]
        let pkce = try PKCE.generate()
        let state = try PKCE.randomURLSafeString()
        var components = URLComponents(url: configuration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var params = configuration.additionalAuthorizationParameters
        if let loginHint, !loginHint.isEmpty { params["login_hint"] = loginHint }
        params.merge(["client_id": configuration.clientID, "redirect_uri": configuration.redirectURI.absoluteString,
                      "response_type": "code", "scope": configuration.scopes.joined(separator: " "), "state": state,
                      "code_challenge": pkce.challenge, "code_challenge_method": "S256"], uniquingKeysWith: { _, value in value })
        components.queryItems = (components.queryItems ?? []) + params.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        let callback = try await authorizer.authorize(url: components.url!, callbackScheme: configuration.redirectURI.scheme!)
        try Task.checkCancellation()
        guard let returned = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              returned.scheme?.lowercased() == configuration.redirectURI.scheme?.lowercased(),
              returned.host?.lowercased() == configuration.redirectURI.host?.lowercased(),
              returned.port == configuration.redirectURI.port,
              Self.normalizedPath(returned.path) == Self.normalizedPath(configuration.redirectURI.path),
              returned.fragment == nil else {
            Self.logRejectedCallback(callback)
            throw OAuthError.invalidCallback
        }
        let query = returned.queryItems ?? []
        guard query.filter({ $0.name == "state" }).count == 1,
              query.first(where: { $0.name == "state" })?.value == state else { throw OAuthError.stateMismatch }
        if let error = query.first(where: { $0.name == "error" })?.value { throw OAuthError.authorizationDenied(error) }
        guard query.filter({ $0.name == "code" }).count == 1,
              let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            Self.logRejectedCallback(callback)
            throw OAuthError.invalidCallback
        }
        let credential = try await requestToken(["grant_type": "authorization_code", "code": code,
                                                 "redirect_uri": configuration.redirectURI.absoluteString,
                                                 "code_verifier": pkce.verifier], previous: nil, accountID: accountID)
        guard revisions[accountID, default: 0] == revision else { throw CancellationError() }
        try Task.checkCancellation()
        try await store.save(credential, accountID: accountID.rawValue)
        return credential
    }

    public func accessToken(for accountID: AccountID) async throws -> String {
        try Task.checkCancellation()
        let credential = try await requiredCredential(accountID)
        if credential.expiresAt.timeIntervalSince(now()) > 60 { return credential.accessToken }
        return try await refresh(accountID: accountID, credential: credential).accessToken
    }

    public func refreshAccessToken(for accountID: AccountID, rejectedToken: String) async throws -> String {
        try Task.checkCancellation()
        let credential = try await requiredCredential(accountID)
        if credential.accessToken != rejectedToken, credential.expiresAt.timeIntervalSince(now()) > 60 { return credential.accessToken }
        return try await refresh(accountID: accountID, credential: credential).accessToken
    }

    /// The scopes the provider granted for this account, as last reported by the token
    /// endpoint. Empty when unknown; `nil` when there's no stored credential.
    public func grantedScopes(for accountID: AccountID) async -> [String]? {
        (try? await store.load(accountID: accountID.rawValue))?.scopes
    }

    /// Always removes this account locally, including when provider revocation fails.
    public func disconnect(accountID: AccountID, revoke: Bool = true) async throws {
        revisions[accountID, default: 0] &+= 1
        refreshes.removeValue(forKey: accountID)?.cancel()
        // Corrupt/unreadable credential data must not prevent removing the Keychain item.
        let credential = try? await store.load(accountID: accountID.rawValue)
        try await store.delete(accountID: accountID.rawValue)
        guard revoke, let credential, let endpoint = configuration.revocationEndpoint else { return }
        guard endpoint.scheme == "https" else { throw OAuthError.invalidConfiguration("Revocation requires HTTPS") }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = FormEncoding.data(["token": credential.refreshToken ?? credential.accessToken])
        let (_, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw OAuthError.invalidTokenResponse }
        guard (200..<300).contains(response.statusCode) else { throw OAuthError.tokenEndpoint(status: response.statusCode, code: nil) }
    }

    private func requiredCredential(_ accountID: AccountID) async throws -> OAuthCredential {
        guard let credential = try await store.load(accountID: accountID.rawValue) else {
            throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .missingCredential)
        }
        return credential
    }

    private func refresh(accountID: AccountID, credential: OAuthCredential) async throws -> OAuthCredential {
        if let task = refreshes[accountID] {
            let credential = try await task.value
            try Task.checkCancellation()
            return credential
        }
        guard let refreshToken = credential.refreshToken else {
            throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .missingRefreshToken)
        }
        let revision = revisions[accountID, default: 0]
        let task = Task {
            do {
                let updated = try await self.requestToken(["grant_type": "refresh_token", "refresh_token": refreshToken], previous: credential, accountID: accountID)
                guard self.revisions[accountID, default: 0] == revision else { throw CancellationError() }
                try Task.checkCancellation()
                try await self.store.save(updated, accountID: accountID.rawValue)
                return updated
            } catch let error as OAuthError {
                if case .reauthenticationRequired = error, self.revisions[accountID, default: 0] == revision {
                    try await self.store.delete(accountID: accountID.rawValue)
                }
                throw error
            }
        }
        refreshes[accountID] = task
        defer { if revisions[accountID, default: 0] == revision { refreshes[accountID] = nil } }
        let updated = try await task.value
        try Task.checkCancellation()
        return updated
    }

    private func requestToken(_ fields: [String: String], previous: OAuthCredential?, accountID: AccountID) async throws -> OAuthCredential {
        try validateConfiguration()
        var request = URLRequest(url: configuration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = FormEncoding.data(fields.merging(["client_id": configuration.clientID], uniquingKeysWith: { _, rhs in rhs }))
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw OAuthError.invalidTokenResponse }
        guard (200..<300).contains(response.statusCode) else {
            let code = (try? JSONDecoder().decode(TokenFailure.self, from: data))?.error
            if code == "invalid_grant" || code == "invalid_token" {
                throw OAuthError.reauthenticationRequired(accountID: accountID, reason: .revokedOrExpired)
            }
            throw OAuthError.tokenEndpoint(status: response.statusCode, code: code)
        }
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard !token.access_token.isEmpty, token.token_type.lowercased() == "bearer", token.expires_in > 0 else { throw OAuthError.invalidTokenResponse }
        return OAuthCredential(accessToken: token.access_token, refreshToken: token.refresh_token ?? previous?.refreshToken,
                               expiresAt: now().addingTimeInterval(token.expires_in),
                               scopes: token.scope?.split(separator: " ").map(String.init) ?? previous?.scopes ?? configuration.scopes)
    }

    private func validateConfiguration() throws {
        guard !configuration.clientID.isEmpty, configuration.authorizationEndpoint.scheme == "https",
              configuration.tokenEndpoint.scheme == "https", !configuration.scopes.isEmpty,
              let scheme = configuration.redirectURI.scheme, !["http", "https"].contains(scheme.lowercased()),
              configuration.redirectURI.query == nil, configuration.redirectURI.fragment == nil else {
            throw OAuthError.invalidConfiguration("Use HTTPS OAuth endpoints, a configured client ID/scopes, and a registered custom-scheme redirect")
        }
    }
}

private struct TokenResponse: Decodable {
    let access_token: String
    let token_type: String
    let expires_in: TimeInterval
    let refresh_token: String?
    let scope: String?
}
private struct TokenFailure: Decodable { let error: String }

extension OAuthClient {
    private static let log = Logger(subsystem: "studio.central.mac", category: "auth")

    /// `msauth.app://auth` and `msauth.app://auth/` name the same redirect; providers differ on which they send back.
    static func normalizedPath(_ path: String) -> String { path == "/" ? "" : path }

    /// Logs the shape of a rejected callback (never the code or state values) so a failed sign-in can be diagnosed.
    static func logRejectedCallback(_ url: URL) {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let names = (parts?.queryItems ?? []).map(\.name).joined(separator: ",")
        let fragmentNames = parts?.fragment.map { fragment in
            fragment.split(separator: "&").map { String($0.split(separator: "=").first ?? "") }.joined(separator: ",")
        } ?? "-"
        log.error("""
            rejected OAuth callback scheme=\(parts?.scheme ?? "-", privacy: .public) host=\(parts?.host ?? "-", privacy: .public) \
            path=\(parts?.path ?? "-", privacy: .public) query=\(names, privacy: .public) fragment=\(fragmentNames, privacy: .public)
            """)
    }
}
