@_exported import CentralCore
import Foundation
import CryptoKit
import Security

public struct OAuthConfiguration: Sendable {
    public var clientID: String
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var revocationEndpoint: URL?
    public var redirectURI: URL
    public var scopes: [String]
    public var additionalAuthorizationParameters: [String: String]

    public init(clientID: String, authorizationEndpoint: URL, tokenEndpoint: URL,
                revocationEndpoint: URL? = nil, redirectURI: URL, scopes: [String],
                additionalAuthorizationParameters: [String: String] = [:]) {
        self.clientID = clientID
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.revocationEndpoint = revocationEndpoint
        self.redirectURI = redirectURI
        self.scopes = scopes
        self.additionalAuthorizationParameters = additionalAuthorizationParameters
    }

    /// Microsoft identity platform (Entra ID) v2.0 endpoints for a public native client.
    /// `tenant` is `common`, `organizations`, `consumers` or a tenant ID. Include
    /// `offline_access` in `scopes` to receive a refresh token. Microsoft has no RFC 7009
    /// revocation endpoint for public clients, so disconnect only removes local credentials.
    public static func microsoft(clientID: String, redirectURI: URL, tenant: String = "common",
                                 scopes: [String] = Self.defaultMicrosoftScopes) -> Self {
        let base = "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0"
        return .init(clientID: clientID,
                     authorizationEndpoint: URL(string: base + "/authorize")!,
                     tokenEndpoint: URL(string: base + "/token")!,
                     revocationEndpoint: nil,
                     redirectURI: redirectURI, scopes: scopes,
                     additionalAuthorizationParameters: ["prompt": "select_account"])
    }

    /// Delegated Graph scopes CentralOutlook needs, plus `offline_access` for refresh tokens.
    public static let defaultMicrosoftScopes = [
        "offline_access", "https://graph.microsoft.com/User.Read",
        "https://graph.microsoft.com/Mail.ReadWrite", "https://graph.microsoft.com/Mail.Send",
    ]

    /// Full Gmail access. Required for IMAP (CentralGmail's IDLE push hints sign in with
    /// SASL XOAUTH2, and Gmail's IMAP accepts only this scope). Grants from before Central
    /// requested it lack it; the app then polls instead (see `OAuthCredential.grants(_:)`).
    public static let gmailIMAPScope = "https://mail.google.com/"

    /// The Gmail scopes Central requests: `gmail.modify` for the REST API (sync, mutations,
    /// send), plus `https://mail.google.com/` for IMAP IDLE push hints.
    public static let defaultGoogleScopes = ["https://www.googleapis.com/auth/gmail.modify", gmailIMAPScope]

    public static func google(clientID: String, redirectURI: URL, scopes: [String]) -> Self {
        .init(clientID: clientID,
              authorizationEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
              tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!,
              revocationEndpoint: URL(string: "https://oauth2.googleapis.com/revoke")!,
              redirectURI: redirectURI, scopes: scopes,
              additionalAuthorizationParameters: ["access_type": "offline", "prompt": "consent"])
    }
}

public enum ReauthenticationReason: String, Sendable, Codable {
    case missingCredential, missingRefreshToken, revokedOrExpired, rejectedByProvider
}

public enum OAuthError: Error, Sendable, Equatable {
    case invalidConfiguration(String)
    case invalidCallback
    case stateMismatch
    case authorizationDenied(String)
    case browserUnavailable
    case cancelled
    case keychain(OSStatus)
    case randomGeneration(OSStatus)
    case tokenEndpoint(status: Int, code: String?)
    case invalidTokenResponse
    case reauthenticationRequired(accountID: AccountID, reason: ReauthenticationReason)
}

public struct OAuthCredential: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scopes: [String]

    public init(accessToken: String, refreshToken: String?, expiresAt: Date, scopes: [String] = []) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scopes = scopes
    }

    /// Whether the provider reported granting `scope` (from the token response's `scope`
    /// field, saved at exchange and refresh). `nil` when the grant's scopes are unknown.
    public func grants(_ scope: String) -> Bool? {
        scopes.isEmpty ? nil : scopes.contains(scope)
    }
}

public protocol CredentialStore: Sendable {
    func load(accountID: String) async throws -> OAuthCredential?
    func save(_ credential: OAuthCredential, accountID: String) async throws
    func delete(accountID: String) async throws
}

@MainActor
public protocol OAuthAuthorizing: Sendable {
    func authorize(url: URL, callbackScheme: String) async throws -> URL
}

public struct PKCE: Sendable {
    public let verifier: String
    public var challenge: String { Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    public init(verifier: String) throws {
        guard (43...128).contains(verifier.utf8.count),
              verifier.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || [45, 46, 95, 126].contains($0) }) else {
            throw OAuthError.invalidConfiguration("PKCE verifier must contain 43–128 unreserved ASCII characters")
        }
        self.verifier = verifier
    }

    public static func generate() throws -> Self { try Self(verifier: randomURLSafeString()) }

    static func randomURLSafeString() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard result == errSecSuccess else { throw OAuthError.randomGeneration(result) }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

enum FormEncoding {
    static func data(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return Data(fields.sorted(by: { $0.key < $1.key }).map {
            "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&").utf8)
    }
}
