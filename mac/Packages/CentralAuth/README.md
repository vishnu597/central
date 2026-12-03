# CentralAuth

Provider-independent OAuth 2.0 Authorization Code + S256 PKCE for macOS 15+. Builds with the Swift 6.4 toolchain in strict Swift 6 language mode. Uses only Foundation, AuthenticationServices, CryptoKit, Security, and AppKit.

## Google setup

1. Create a Google Cloud project and enable the **Gmail API**. Configure Google Auth Platform branding, audience, support/privacy-policy URLs, and data-access scopes. Add your own accounts as test users while the app is in testing.
2. Create an OAuth client for a **Desktop app**, not a confidential web application. Read [Google's native-app guide](https://developers.google.com/identity/protocols/oauth2/native-app), particularly the redirect methods and PKCE requirements. This package implements its custom URI scheme option through `ASWebAuthenticationSession`; it does not run a loopback listener. Google also recommends loopback redirects for desktop apps; that would require a separate authorizer and redirect-policy implementation.
3. Supply the client ID and an authorized custom redirect URI through application configuration. A typical scheme is the reversed client ID (`com.googleusercontent.apps.<client-id-prefix>`) with a single-slash path such as `:/oauth2redirect`. Use the redirect accepted by your registered client; a web-client HTTPS redirect cannot be substituted. Register the scheme under the app's `CFBundleURLTypes` / `CFBundleURLSchemes`. No credentials are compiled into this package, and public native clients use PKCE without a client secret.
4. Suggested app-owned Info.plist keys are `CentralGoogleClientID` and `CentralGoogleRedirectURI`. Read these with `Bundle.main.object(forInfoDictionaryKey:)`, validate them at startup, and pass them to `OAuthConfiguration.google`. The package has no dependency on a particular app bundle or plist layout. A sandboxed app also needs `com.apple.security.network.client`; configure Keychain access groups if sharing credentials between signed app targets.
5. For CentralGmail's complete feature set request `https://www.googleapis.com/auth/gmail.modify`. This covers read, labels, trash, drafts, send, history, and watch. Central's app also requests `https://mail.google.com/` (`OAuthConfiguration.gmailIMAPScope`; both are in `defaultGoogleScopes`) because Gmail IMAP, which carries the IDLE push hints, only accepts that scope. Add both to the consent screen's data-access scopes. The granted scopes from each token response are saved on `OAuthCredential.scopes`. `OAuthClient.grantedScopes(for:)` and `OAuthCredential.grants(_:)` report them, so the app can see that an older grant lacks the IMAP scope and keep polling without forcing re-consent. Optional OpenID scopes are unnecessary when account identity comes from Gmail's profile endpoint. The Google configuration requests offline access and consent so a refresh token can be issued. External testing grants for Gmail scopes can expire after seven days; `invalid_grant` prompts a new connection.

`gmail.modify`, `gmail.readonly`, and `gmail.compose` are restricted scopes. `gmail.send` is a narrower send-only scope; it cannot support mailbox sync. Public distribution requires the appropriate Google OAuth verification, privacy-policy disclosures, and Limited Use compliance. Restricted-scope data transmitted to or stored on servers can trigger a security assessment; assess the actual architecture with Google's verification process before launch. A relay should carry only change hints, not mail or Google tokens. See [Gmail scopes](https://developers.google.com/workspace/gmail/api/auth/scopes) and [restricted scope verification](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification). These packages do not establish distribution approval.

## Connect and use tokens

```swift
import AppKit
import CentralAuth

let configuration = OAuthConfiguration.google(
    clientID: configuredClientID,
    redirectURI: configuredRedirectURI,
    scopes: ["https://www.googleapis.com/auth/gmail.modify"]
)
let credentials = KeychainCredentialStore(service: "com.example.Central.google")
let auth = OAuthClient(configuration: configuration, store: credentials)

@MainActor
func connect(window: NSWindow, accountID: String) async throws {
    let browser = WebAuthenticationSession(presentationWindow: window)
    let credential = try await auth.authenticate(accountID: accountID, authorizer: browser)
    // Inspect credential.scopes and verify Gmail.profile().emailAddress before binding an account.
    _ = credential
}

let token = try await auth.accessToken(for: accountID)
// The HTTP provider passes the token rejected by a 401; concurrent callers share refresh work.
let replacement = try await auth.refreshAccessToken(for: accountID, rejectedToken: token)
```

Use a stable app-generated account ID and a separate Keychain service per provider/environment. Never use an unverified callback parameter as the account key. The caller owns the account-to-provider-identity mapping. Do not log tokens, authorization URLs/codes, or wire mail content.

`OAuthClient` validates the exact callback scheme/host/port/path, unique state/code parameters, and S256 verifier. The browser runs on the main actor; network and credential work remain off the UI actor. Cancellation closes the browser; late callbacks cannot complete a later authorization session. The Keychain stores Codable credentials as `kSecClassGenericPassword` with service/account isolation, no iCloud synchronization, and `AfterFirstUnlockThisDeviceOnly` accessibility.

Access tokens refresh with a 60-second expiry margin. Refresh tokens are preserved when the server omits a replacement, and rotated tokens are saved. Refreshes are coalesced per account. Transient transport/token-endpoint failures remain errors for the caller to back off. Missing credentials, missing refresh tokens, revoked/expired grants, or repeated API rejection are surfaced as:

```swift
catch OAuthError.reauthenticationRequired(let accountID, let reason) {
    // Pause this account's operations and show a reconnect affordance.
}
```

`try await auth.disconnect(accountID:)` cancels an in-flight refresh, deletes that account's Keychain item, then attempts remote revocation. A revocation/network error does not restore local credentials. `revoke: false` supports immediate local removal while offline; the server grant remains until separately revoked. The app must also cancel its sync/operation tasks and remove that account's local mail/attachments.

## API and future providers

| Type | Responsibility |
| --- | --- |
| `OAuthConfiguration` | Client ID, endpoints, custom redirect, scopes, additional authorization parameters |
| `WebAuthenticationSession` / `OAuthAuthorizing` | Native browser authorization, or an injectable authorizer |
| `PKCE` | Secure verifier/state randomness and S256 challenge |
| `OAuthClient` / `AccessTokenProvider` | Code exchange, expiry, coalesced refresh, disconnect/revocation |
| `OAuthCredential` / `CredentialStore` | Serializable tokens/expiry/grants and injectable storage |
| `KeychainCredentialStore` | Account-isolated device-local Keychain storage |
| `OAuthError` / `ReauthenticationReason` | Typed authentication, configuration, endpoint, and Keychain failures |

For Microsoft, supply the Microsoft authorize/token endpoints, registered custom redirect, public client ID, `offline_access`, and the required Graph scopes through the same configuration. No Google behavior is embedded in token management; `google(...)` is only an endpoint/parameter convenience. Microsoft Graph operations are outside this package.

## Validation

```sh
cd mac/Packages/CentralAuth
swift build
swift test
```

Swift Testing and a URLProtocol mock server exercise the RFC 7636 vector, PKCE code exchange, callback state checking, expiry/single-flight refresh, refresh-token preservation, account isolation, revoked grants, and local removal despite revocation failure. Fixtures contain synthetic credentials. No live Google account or Keychain prompts are used in these tests; signed-app browser/Keychain integration and public OAuth verification still need application-level validation.
