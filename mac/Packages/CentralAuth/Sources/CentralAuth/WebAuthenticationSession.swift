import Foundation
import AuthenticationServices
import AppKit

/// Keep this instance alive for the authorization. Its presentation window belongs to the caller.
@MainActor
public final class WebAuthenticationSession: NSObject, OAuthAuthorizing, ASWebAuthenticationPresentationContextProviding {
    private let window: NSWindow
    private let prefersEphemeralSession: Bool
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, any Error>?
    private var authorizationID: UUID?

    public init(presentationWindow: NSWindow, prefersEphemeralSession: Bool = false) {
        self.window = presentationWindow
        self.prefersEphemeralSession = prefersEphemeralSession
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    public func authorize(url: URL, callbackScheme: String) async throws -> URL {
        guard session == nil else { throw OAuthError.browserUnavailable }
        try Task.checkCancellation()
        let authorizationID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.authorizationID = authorizationID
                self.continuation = continuation
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] url, error in
                    Task { @MainActor in
                        if let url { self?.finish(.success(url), id: authorizationID) }
                        else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                            self?.finish(.failure(OAuthError.cancelled), id: authorizationID)
                        } else { self?.finish(.failure(error ?? OAuthError.invalidCallback), id: authorizationID) }
                    }
                }
                self.session = session
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = prefersEphemeralSession
                if !session.start() { finish(.failure(OAuthError.browserUnavailable), id: authorizationID) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.authorizationID == authorizationID else { return }
                self?.session?.cancel()
                self?.finish(.failure(CancellationError()), id: authorizationID)
            }
        }
    }

    private func finish(_ result: Result<URL, any Error>, id: UUID) {
        guard authorizationID == id else { return }
        let continuation = self.continuation
        self.continuation = nil
        authorizationID = nil
        session = nil
        continuation?.resume(with: result)
    }
}
