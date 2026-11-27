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
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme,
                                                         completionHandler: Self.completionHandler(for: self, id: authorizationID))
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

    /// AuthenticationServices calls the completion handler on a background queue. A closure
    /// written inline in this `@MainActor` class is inferred to be main-actor isolated under
    /// Swift 6, and the compiler inserts a runtime executor check at its entry, so the app
    /// traps (`dispatch_assert_queue_fail` / EXC_BREAKPOINT) the moment the browser hands
    /// the callback URL back. Building the handler in a `nonisolated` context makes it a
    /// plain `@Sendable` closure that hops to the main actor itself.
    private nonisolated static func completionHandler(
        for owner: WebAuthenticationSession, id: UUID
    ) -> @Sendable (URL?, (any Error)?) -> Void {
        { [weak owner] url, error in
            let result: Result<URL, any Error>
            if let url { result = .success(url) }
            else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                result = .failure(OAuthError.cancelled)
            } else { result = .failure(error ?? OAuthError.invalidCallback) }
            Task { @MainActor in owner?.finish(result, id: id) }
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
