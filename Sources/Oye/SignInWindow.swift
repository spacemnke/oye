import AppKit
import AuthenticationServices

/// Apple's sign-in window, opened by Oye itself.
///
/// The Supabase library can open it too, but its version answers inside code tied to the main
/// thread, and macOS answers from another one: built with this Swift, that brought Oye down at
/// the moment sign-in finished. Here the answer is taken on whatever thread it arrives on, once,
/// and only then handed to the main thread.
final class SignInWindow: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? ASPresentationAnchor()
    }

    /// Opens the window on `url` and waits for it to come back to a link starting `scheme://`.
    /// Call from the main thread; `done` is called on the main thread, exactly once.
    func open(_ url: URL, scheme: String, done: @escaping (Result<URL, Error>) -> Void) {
        let session = Self.make(url, scheme: scheme) { [weak self] result in
            DispatchQueue.main.async {
                self?.session = nil
                done(result)
            }
        }
        session.presentationContextProvider = self
        // A private window: macOS only asks "Oye wants to use ... to sign in" when the window
        // shares Safari's cookies, and that prompt names the server's raw address.
        session.prefersEphemeralWebBrowserSession = true
        self.session = session
        if !session.start() {
            self.session = nil
            done(.failure(SignInProblem.wontOpen))
        }
    }

    func cancel() { session?.cancel() }

    /// Built away from the main thread's rules, so the answer may arrive anywhere.
    private nonisolated static func make(_ url: URL, scheme: String,
                                         answer: @escaping @Sendable (Result<URL, Error>) -> Void) -> ASWebAuthenticationSession {
        let once = SignInOnce()
        return ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { @Sendable back, error in
            guard once.first() else { return }
            if let back { answer(.success(back)) } else { answer(.failure(error ?? SignInProblem.nothingBack)) }
        }
    }
}

enum SignInProblem: Error, CustomStringConvertible {
    case wontOpen, nothingBack
    var description: String {
        switch self {
        case .wontOpen: return "The sign-in window wouldn't open."
        case .nothingBack: return "The sign-in window closed without an answer."
        }
    }
}

private final class SignInOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
