import WebKit

/// Receives the credential autofill script's lookup/submit messages. The page can never read
/// the Keychain; it only asks the session to consider prompting the user.
final class CredentialScriptHandler: NSObject, WKScriptMessageHandler {
    static let messageHandlerName = "cfCredentials"

    weak var session: BrowserSession?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.messageHandlerName,
              let body = message.body as? [String: Any] else { return }
        Task { @MainActor [weak session] in
            session?.handleCredentialMessage(body)
        }
    }
}
