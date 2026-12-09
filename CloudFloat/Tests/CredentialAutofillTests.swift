import UIKit
import WebKit
import XCTest
@testable import Ariuno

@MainActor
final class CredentialAutofillTests: XCTestCase {
    private var server: LocalHTTPServer?
    private var window: UIWindow?
    private var root: UIViewController?
    private var store: CredentialStore!

    override func setUp() {
        super.setUp()
        store = CredentialStore(service: "com.misswell.Ariuno.tests.autofill.\(UUID().uuidString)")
        try? store.clearAll()
    }

    override func tearDown() {
        try? store.clearAll()
        store = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        root = nil
        server?.stop()
        server = nil
        super.tearDown()
    }

    func testSavedCredentialFillsOnlyAfterConfirmation() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port)
        let recorder = PromptRecorder()
        recorder.attach(to: session)
        try store.save(host: "127.0.0.1", username: "18624395279", password: "autofill-pass-one")

        try await load(loginURL(port), in: session)
        try await recorder.waitForPromptCount(1)
        let prompt = try XCTUnwrap(recorder.prompts.first)
        XCTAssertEqual(prompt.kind, .fill)
        XCTAssertEqual(prompt.host, "127.0.0.1")
        XCTAssertEqual(prompt.username, "18624395279")
        XCTAssertFalse(prompt.title.contains("autofill-pass-one"))
        XCTAssertFalse(prompt.message.contains("autofill-pass-one"))

        let usernameFilled = try await waitForField(
            "username", equals: "18624395279", in: session.webView
        )
        XCTAssertTrue(usernameFilled)
        let passwordFilled = try await waitForField(
            "password", equals: "autofill-pass-one", in: session.webView
        )
        XCTAssertTrue(passwordFilled)
    }

    func testSubmitPromptsSaveAndRevisitFillsAgain() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port)
        let recorder = PromptRecorder()
        recorder.attach(to: session)

        try await load(loginURL(port), in: session)
        _ = try await evaluate(
            """
            (function(){
              document.getElementById('username').value = '18624395279';
              document.getElementById('password').value = 'autofill-pass-two';
              document.getElementById('login-form').requestSubmit();
              return true;
            })()
            """,
            in: session.webView
        )
        try await recorder.waitForPromptCount(1)
        let savePrompt = try XCTUnwrap(recorder.prompts.first)
        XCTAssertEqual(savePrompt.kind, .save)
        XCTAssertEqual(savePrompt.host, "127.0.0.1")
        XCTAssertEqual(savePrompt.username, "18624395279")
        XCTAssertFalse(savePrompt.message.contains("autofill-pass-two"))

        let saved = try await waitForCredential(host: "127.0.0.1")
        XCTAssertEqual(saved?.username, "18624395279")
        XCTAssertEqual(saved?.password, "autofill-pass-two")

        try await reload(session)
        try await recorder.waitForPromptCount(2)
        let fillPrompt = try XCTUnwrap(recorder.prompts.last)
        XCTAssertEqual(fillPrompt.kind, .fill)
        let usernameFilled = try await waitForField(
            "username", equals: "18624395279", in: session.webView
        )
        XCTAssertTrue(usernameFilled)
        let passwordFilled = try await waitForField(
            "password", equals: "autofill-pass-two", in: session.webView
        )
        XCTAssertTrue(passwordFilled)
    }

    func testDecliningFillLeavesFieldsEmpty() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port)
        let recorder = PromptRecorder()
        recorder.decision = { _ in false }
        recorder.attach(to: session)
        try store.save(host: "127.0.0.1", username: "user", password: "dummy-pass-1")

        try await load(loginURL(port), in: session)
        try await recorder.waitForPromptCount(1)
        XCTAssertEqual(recorder.decisions.first, false)
        let username = try await evaluate(
            "document.getElementById('username').value",
            in: session.webView
        ) as? String
        XCTAssertEqual(username, "")
        let password = try await evaluate(
            "document.getElementById('password').value",
            in: session.webView
        ) as? String
        XCTAssertEqual(password, "")
    }

    func testRememberPasswordsOffSuppressesPromptsAndFill() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, rememberPasswords: false)
        let recorder = PromptRecorder()
        recorder.attach(to: session)
        try store.save(host: "127.0.0.1", username: "user", password: "dummy-pass-2")

        try await load(loginURL(port), in: session)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertTrue(recorder.prompts.isEmpty)
        let username = try await evaluate(
            "document.getElementById('username').value",
            in: session.webView
        ) as? String
        XCTAssertEqual(username, "")
    }

    func testPrivateTabNeverPromptsOrSaves() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, isPrivate: true)
        let recorder = PromptRecorder()
        recorder.attach(to: session)
        try store.save(host: "127.0.0.1", username: "user", password: "dummy-pass-3")
        let before = store.summaries()

        try await load(loginURL(port), in: session)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertTrue(recorder.prompts.isEmpty, "private tabs must not read saved credentials")

        _ = try await evaluate(
            """
            (function(){
              document.getElementById('username').value = 'private-user';
              document.getElementById('password').value = 'private-pass';
              document.getElementById('login-form').requestSubmit();
              return true;
            })()
            """,
            in: session.webView
        )
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(recorder.prompts.isEmpty, "private tabs must not offer to save credentials")
        XCTAssertEqual(store.summaries(), before)
    }

    func testCredentialIsScopedToItsHost() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port)
        let recorder = PromptRecorder()
        recorder.attach(to: session)
        try store.save(host: "localhost", username: "user", password: "dummy-pass-4")

        try await load(loginURL(port), in: session)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertTrue(recorder.prompts.isEmpty, "127.0.0.1 must not receive localhost's credential")
        let username = try await evaluate(
            "document.getElementById('username').value",
            in: session.webView
        ) as? String
        XCTAssertEqual(username, "")
    }

    func testSessionWithoutStoreKeepsCredentialScriptOut() throws {
        let session = BrowserSession()
        defer { session.tearDown() }
        let scripts = session.configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, 2, "runtime monitor + media probe")
        XCTAssertFalse(scripts.contains { $0.source.contains("cfCredentialAutofill") })
    }

    // MARK: - Helpers

    private func makeSession(
        port: UInt16,
        rememberPasswords: Bool = true,
        isPrivate: Bool = false
    ) throws -> BrowserSession {
        let directory = LocalHTTPServer.testPagesDirectory()
        let policy = NavigationPolicy(
            allowsLocalTestPages: true,
            localTestPorts: [Int(port)],
            allowedFileDirectory: directory
        )
        let session = BrowserSession(
            navigationPolicy: policy,
            websiteDataStore: isPrivate ? .nonPersistent() : .default(),
            isPrivate: isPrivate,
            credentialStore: store,
            remembersPasswords: { rememberPasswords }
        )
        let root = try XCTUnwrap(root)
        root.view.addSubview(session.webView)
        session.webView.frame = CGRect(x: 0, y: 0, width: 393, height: 830)
        root.view.layoutIfNeeded()
        return session
    }

    private func installWindow() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        self.root = root
    }

    private func startServer() async throws -> (LocalHTTPServer, UInt16) {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw CredentialTestError.missingTestPages
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        return (server, port)
    }

    private func loginURL(_ port: UInt16) -> URL {
        URL(string: "http://127.0.0.1:\(port)/login-form.html")!
    }

    private func load(_ url: URL, in session: BrowserSession) async throws {
        try await waitForLoad(session) {
            session.webView.load(URLRequest(url: url))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private func reload(_ session: BrowserSession) async throws {
        try await waitForLoad(session) { session.reload() }
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private func waitForLoad(
        _ session: BrowserSession,
        trigger: @escaping () -> Void
    ) async throws {
        let expectation = XCTestExpectation(description: "load")
        expectation.assertForOverFulfill = false
        var fulfilled = false
        let previous = session.onEvent
        session.onEvent = { event in
            if case .loadFinished = event, !fulfilled {
                fulfilled = true
                expectation.fulfill()
            }
            previous?(event)
        }
        trigger()
        await fulfillment(of: [expectation], timeout: 25)
        session.onEvent = previous
    }

    private func waitForField(
        _ id: String,
        equals value: String,
        in webView: WKWebView,
        timeout: TimeInterval = 8
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = try await evaluate(
                "document.getElementById('\(id)').value",
                in: webView
            ) as? String
            if current == value { return true }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    private func waitForCredential(
        host: String,
        timeout: TimeInterval = 8
    ) async throws -> SavedCredential? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let credential = store.credential(for: host) { return credential }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    private func evaluate(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value)
                }
            }
        }
    }
}

@MainActor
private final class PromptRecorder {
    var prompts: [CredentialPrompt] = []
    var decisions: [Bool] = []
    var decision: (CredentialPrompt) -> Bool = { _ in true }

    func attach(to session: BrowserSession) {
        session.onCredentialPrompt = { [weak self] prompt, completion in
            guard let self else {
                completion(false)
                return
            }
            self.prompts.append(prompt)
            let approved = self.decision(prompt)
            self.decisions.append(approved)
            completion(approved)
        }
    }

    func waitForPromptCount(_ count: Int, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while prompts.count < count && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThanOrEqual(prompts.count, count, "timed out waiting for credential prompt")
    }
}

private enum CredentialTestError: LocalizedError {
    case missingTestPages

    var errorDescription: String? {
        "TestPages resource is missing"
    }
}
