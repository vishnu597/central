import CentralAuth
import Foundation

/// OAuth client registration, read from the app's Info.plist or user defaults — never
/// compiled in. Both providers use public native clients with PKCE, so there is no
/// client secret to protect; the client IDs still belong to whoever registered the app,
/// so they're configuration, not source.
///
/// | Key                            | Example                                                  |
/// |--------------------------------|----------------------------------------------------------|
/// | `CentralGoogleClientID`        | `1234-abc.apps.googleusercontent.com`                    |
/// | `CentralGoogleRedirectURI`     | optional; defaults to `com.googleusercontent.apps.1234-abc:/oauth2redirect` |
/// | `CentralMicrosoftClientID`     | `00000000-0000-0000-0000-000000000000`                   |
/// | `CentralMicrosoftRedirectURI`  | optional; defaults to `msauth.<bundle id>://auth`        |
/// | `CentralMicrosoftTenant`       | optional; `common` (default), `organizations`, `consumers` or a tenant ID |
///
/// User defaults win over Info.plist, so a developer build can be pointed at a test
/// registration with `defaults write <bundle id> CentralGoogleClientID …` or a launch
/// argument (`-CentralGoogleClientID …`).
public struct AuthConfiguration: Sendable {
    public var google: OAuthConfiguration?
    public var microsoft: OAuthConfiguration?

    public init(google: OAuthConfiguration?, microsoft: OAuthConfiguration?) {
        self.google = google
        self.microsoft = microsoft
    }

    public static func load(bundle: Bundle = .main, defaults: UserDefaults = .standard) -> AuthConfiguration {
        func value(_ key: String) -> String? {
            let raw = defaults.string(forKey: key) ?? bundle.object(forInfoDictionaryKey: key) as? String
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
                  !trimmed.hasPrefix("$(") else { return nil } // unexpanded build-setting placeholder
            return trimmed
        }
        var google: OAuthConfiguration?
        if let clientID = value("CentralGoogleClientID") {
            let reversed = clientID.split(separator: ".").reversed().joined(separator: ".")
            if let redirect = URL(string: value("CentralGoogleRedirectURI") ?? "\(reversed):/oauth2redirect"), redirect.scheme != nil {
                google = .google(clientID: clientID, redirectURI: redirect, scopes: OAuthConfiguration.defaultGoogleScopes)
            }
        }
        var microsoft: OAuthConfiguration?
        if let clientID = value("CentralMicrosoftClientID") {
            let bundleID = bundle.bundleIdentifier ?? "studio.central.mac"
            if let redirect = URL(string: value("CentralMicrosoftRedirectURI") ?? "msauth.\(bundleID)://auth"), redirect.scheme != nil {
                microsoft = .microsoft(clientID: clientID, redirectURI: redirect, tenant: value("CentralMicrosoftTenant") ?? "common")
            }
        }
        return AuthConfiguration(google: google, microsoft: microsoft)
    }

    public func configuration(for provider: ProviderKind) -> OAuthConfiguration? {
        switch provider {
        case .gmail: google
        case .outlook: microsoft
        }
    }

    public static func help(for provider: ProviderKind) -> String {
        switch provider {
        case .gmail:
            "Gmail sign-in isn't set up in this build. Create an OAuth client of type “iOS” (bundle ID studio.central.mac) "
                + "in Google Cloud Console with the Gmail API enabled, then set CentralGoogleClientID in Info.plist "
                + "or run: defaults write studio.central.mac CentralGoogleClientID <client id>. See mac/README.md."
        case .outlook:
            "Outlook sign-in isn't set up in this build. Register a public client app in Microsoft Entra ID with the "
                + "redirect URI msauth.studio.central.mac://auth and the Mail.ReadWrite, Mail.Send and offline_access "
                + "permissions, then set CentralMicrosoftClientID in Info.plist or run: defaults write studio.central.mac "
                + "CentralMicrosoftClientID <application id>. See mac/README.md."
        }
    }
}
