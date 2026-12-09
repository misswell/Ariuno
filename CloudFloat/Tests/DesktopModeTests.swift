import UIKit
import WebKit
import XCTest
@testable import Ariuno

/// Regression coverage for Safari-style desktop mode. The central requirement is that a
/// configured CSS layout width is laid out at that width *and* fitted to the actual visible
/// width on first load (no "desktop page shrunk into the top-left corner").
@MainActor
final class DesktopModeTests: XCTestCase {
    private var server: LocalHTTPServer?
    private var window: UIWindow?
    private var root: UIViewController?

    override func tearDown() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        root = nil
        server?.stop()
        server = nil
        super.tearDown()
    }

    // MARK: - First load fit-to-width

    func testDesktopModeFitsConfiguredWidthsToTheVisibleWidth() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()

        for layoutWidth in [1024.0, 1280.0, 1440.0, 1920.0] {
            let session = try makeSession(port: port, desktop: true, width: Int(layoutWidth))
            defer { session.tearDown() }
            try await load(desktopModeURL(port), in: session)

            try await assertDesktopFit(
                session: session,
                layoutWidth: layoutWidth,
                visibleWidth: 393,
                context: "first load at \(Int(layoutWidth)) px"
            )
        }
    }

    func testDesktopModeFitsAfterReload() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "first load"
        )

        try await waitForLoad(session) { session.reload() }
        try await Task.sleep(nanoseconds: 500_000_000)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "reload"
        )
    }

    // MARK: - Mobile mode and toggling back

    func testMobileModeUsesDeviceWidthAndNativeUserAgent() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: false, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        let metrics = try await pageMetrics(session.webView)
        XCTAssertEqual(number(metrics, "clientWidth"), 393, accuracy: 0.5)
        XCTAssertEqual(number(metrics, "scrollWidth"), 393, accuracy: 0.5)
        XCTAssertEqual(number(metrics, "visualScale"), 1, accuracy: 0.02)
        XCTAssertEqual(session.webView.scrollView.zoomScale, 1, accuracy: 0.02)

        let ua = try await userAgent(session.webView)
        XCTAssertFalse(ua.contains("Macintosh"), "mobile mode must keep the native UA: \(ua)")
    }

    func testDisablingDesktopModeRestoresMobileLayout() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "desktop enabled"
        )

        try await waitForLoad(session) {
            session.applyDesktopMode(enabled: false, viewportWidth: 1920, reload: true)
        }
        try await Task.sleep(nanoseconds: 500_000_000)

        let metrics = try await pageMetrics(session.webView)
        XCTAssertEqual(number(metrics, "clientWidth"), 393, accuracy: 0.5)
        XCTAssertEqual(number(metrics, "visualScale"), 1, accuracy: 0.02)
        let ua = try await userAgent(session.webView)
        XCTAssertFalse(ua.contains("Macintosh"), "desktop UA was not cleared: \(ua)")
    }

    // MARK: - User-script registry

    func testDesktopViewportScriptIsRegisteredExactlyOnce() throws {
        let session = BrowserSession(
            desktopModeEnabled: true,
            desktopViewportWidth: 1920
        )
        defer { session.tearDown() }

        func scripts() -> (runtime: Int, media: Int, desktop: Int) {
            let all = session.configuration.userContentController.userScripts
            return (
                runtime: all.filter { $0.source.contains("__airpipRuntimeProbe") }.count,
                media: all.filter { $0.source.contains("cloudFloatMedia") }.count,
                desktop: all.filter { $0.source.contains("layoutWidth = ") }.count
            )
        }

        XCTAssertEqual(scripts().runtime, 1)
        XCTAssertEqual(scripts().media, 1)
        XCTAssertEqual(scripts().desktop, 1)
        XCTAssertEqual(session.configuration.userContentController.userScripts.count, 3)

        // Repeated mode/width applications must not accumulate scripts.
        session.applyDesktopMode(enabled: true, viewportWidth: 1440, reload: false)
        session.applyDesktopMode(enabled: true, viewportWidth: 1920, reload: false)
        session.applyDesktopMode(enabled: true, viewportWidth: 1024, reload: false)
        XCTAssertEqual(scripts().runtime, 1)
        XCTAssertEqual(scripts().media, 1)
        XCTAssertEqual(scripts().desktop, 1)
        let desktopScript = try XCTUnwrap(
            session.configuration.userContentController.userScripts.first {
                $0.source.contains("layoutWidth = ")
            }
        )
        XCTAssertTrue(desktopScript.source.contains("layoutWidth = 1024"))
        XCTAssertTrue(desktopScript.source.contains("minimum-scale="))
        XCTAssertTrue(desktopScript.isForMainFrameOnly)

        session.applyDesktopMode(enabled: false, viewportWidth: 1024, reload: false)
        XCTAssertEqual(session.configuration.userContentController.userScripts.count, 2)
        XCTAssertEqual(scripts().runtime, 1)
        XCTAssertEqual(scripts().media, 1)
        XCTAssertEqual(scripts().desktop, 0)

        session.applyDesktopMode(enabled: true, viewportWidth: 1920, reload: false)
        XCTAssertEqual(scripts().media, 1)
        XCTAssertEqual(scripts().desktop, 1)
    }

    /// Regression: `MediaDetector` used to call `removeAllUserScripts()`, so changing the in-page
    /// PiP button preference silently deleted the desktop viewport script. The next reload fell
    /// back to the mobile layout.
    func testInPageControlChangeDoesNotDropDesktopViewport() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "before PiP preference change"
        )

        session.mediaDetector.setInPageControlEnabled(false)
        let scripts = session.configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, 3, "desktop script was dropped by the media detector")
        XCTAssertTrue(scripts.contains { $0.source.contains("__airpipRuntimeProbe") })
        XCTAssertTrue(scripts.contains { $0.source.contains("layoutWidth = 1920") })
        XCTAssertTrue(scripts.contains { $0.source.contains("cloudFloatMedia") })

        try await waitForLoad(session) { session.reload() }
        try await Task.sleep(nanoseconds: 500_000_000)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "after PiP preference change + reload"
        )
    }

    // MARK: - Rotation, zoom and coordinates

    func testDesktopViewportRefitsAfterRotation() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "portrait"
        )

        rotate(session.webView, to: CGSize(width: 830, height: 393))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let landscape = try await pageMetrics(session.webView)
        XCTAssertEqual(number(landscape, "clientWidth"), 1920, accuracy: 0.5)
        XCTAssertEqual(
            session.webView.scrollView.zoomScale,
            830.0 / 1920.0,
            accuracy: 0.02,
            "landscape fit-to-width zoom"
        )
        XCTAssertEqual(
            session.webView.scrollView.contentSize.width,
            830,
            accuracy: 2,
            "landscape content should fit the visible width"
        )
        XCTAssertEqual(number(landscape, "visualScale"), 830.0 / 1920.0, accuracy: 0.02)

        rotate(session.webView, to: CGSize(width: 393, height: 830))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "portrait again"
        )
    }

    func testPinchZoomWorksAndNeverShrinksBelowFit() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        let fitScale = 393.0 / 1920.0
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "initial fit"
        )

        // A real pinch is an animated/interactive zoom. WebKit reverts a non-animated programmatic
        // zoom to the viewport scale, so use the animated path (0.62 ≈ 3x the 0.2047 fit scale).
        session.webView.scrollView.setZoomScale(0.62, animated: true)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let zoomed = try await pageMetrics(session.webView)
        XCTAssertGreaterThan(number(zoomed, "visualScale"), fitScale * 2.5)
        XCTAssertGreaterThan(session.webView.scrollView.zoomScale, fitScale * 2.5)
        XCTAssertGreaterThan(
            session.webView.scrollView.contentSize.width,
            393,
            "zoomed content should extend beyond the fit width"
        )

        // The meta stays at the fit scale while the user zooms; it must not force a reset.
        let meta = try await viewportMeta(session.webView)
        XCTAssertTrue(meta.contains("minimum-scale="))

        // Zooming out below fit clamps to fit instead of showing blank margins.
        session.webView.scrollView.setZoomScale(0.01, animated: true)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(session.webView.scrollView.zoomScale, fitScale, accuracy: 0.02)
        XCTAssertEqual(session.webView.scrollView.contentSize.width, 393, accuracy: 2)

        // Tap hit-testing uses layout coordinates; verify the submit button is really there.
        let hitTest = try await evaluate(
            """
            (function(){
              var button = document.getElementById('login');
              var rect = button.getBoundingClientRect();
              var hit = document.elementFromPoint(
                rect.left + rect.width / 2,
                rect.top + rect.height / 2
              );
              return hit === button || (hit && hit.closest && hit.closest('#login') === button);
            })()
            """,
            in: session.webView
        ) as? Bool ?? false
        XCTAssertTrue(hitTest, "submit button should be hit-testable at its layout coordinates")
    }

    func testDesktopModeDoesNotImposeAFixedViewportHeight() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        let metrics = try await pageMetrics(session.webView)
        XCTAssertEqual(number(metrics, "clientWidth"), 1920, accuracy: 0.5)
        XCTAssertGreaterThan(
            number(metrics, "innerHeight"),
            1080,
            "ordinary desktop browsing must keep the portrait scroll height instead of a fixed 1080 canvas"
        )
        XCTAssertGreaterThan(number(metrics, "clientHeight"), 1080)
    }

    // MARK: - Login form and captcha

    func testDesktopLoginFormAndCaptchaRemainUsable() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        try await assertDesktopFit(
            session: session,
            layoutWidth: 1920,
            visibleWidth: 393,
            context: "login page"
        )

        let captchaPainted = try await evaluate(
            "window.__cfCaptchaPainted === true",
            in: session.webView
        ) as? Bool ?? false
        XCTAssertTrue(captchaPainted, "captcha canvas was not painted")

        let testPassword = "cf-test-password"
        let resultJSON = try await evaluate(
            """
            (function(){
              document.getElementById('username').value = '18624395279';
              document.getElementById('password').value = '\(testPassword)';
              document.getElementById('captcha-answer').value = window.__cfCaptchaToken;
              document.getElementById('login').click();
              return JSON.stringify(window.__cfLastLogin);
            })()
            """,
            in: session.webView
        ) as? String ?? "{}"
        let result = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(resultJSON.utf8)) as? [String: Any]
        )
        XCTAssertEqual(result["username"] as? String, "18624395279")
        XCTAssertEqual(result["password"] as? String, testPassword)
        XCTAssertEqual(result["accepted"] as? Bool, true)
        let formRight = try await evaluate(
            "document.getElementById('login-form').getBoundingClientRect().right",
            in: session.webView
        ) as? Double ?? 0
        XCTAssertLessThanOrEqual(formRight, 1920, "form must stay inside the configured layout width")
    }

    // MARK: - Tabs and new windows

    func testTabsAndNewWindowsInheritDesktopMode() async throws {
        let (_, port) = try await startServer()
        try installWindow()
        let policy = NavigationPolicy(
            allowsLocalTestPages: true,
            localTestPorts: [Int(port)],
            allowedFileDirectory: LocalHTTPServer.testPagesDirectory()
        )
        let manager = BrowserTabManager(
            navigationPolicy: policy,
            desktopModeEnabled: true,
            desktopViewportWidth: 1920,
            restorePersistedTabs: false
        )
        defer { manager.sessions.forEach { $0.tearDown() } }

        let first = manager.activeSession
        XCTAssertTrue(first.desktopModeEnabled)
        XCTAssertEqual(first.desktopViewportWidth, 1920)

        let second = manager.createTab()
        XCTAssertTrue(second.desktopModeEnabled)
        XCTAssertEqual(second.desktopViewportWidth, 1920)
        XCTAssertTrue(
            second.configuration.userContentController.userScripts.contains {
                $0.source.contains("layoutWidth = 1920")
            },
            "new tab did not inherit the desktop viewport script"
        )

        // window.open uses the same injected-configuration path.
        let popup = manager.createTabWithInjectedConfiguration(
            configuration: WKWebViewConfiguration(),
            isPrivate: false,
            activate: true
        )
        XCTAssertTrue(popup.desktopModeEnabled)
        XCTAssertEqual(popup.desktopViewportWidth, 1920)

        manager.applyDesktopMode(enabled: false, viewportWidth: 1920, reloadActive: false)
        for session in manager.sessions {
            XCTAssertFalse(session.desktopModeEnabled)
            XCTAssertFalse(
                session.configuration.userContentController.userScripts.contains {
                    $0.source.contains("layoutWidth = ")
                },
                "desktop script should be removed when the mode is off"
            )
        }

        let mobileInherited = manager.createTab()
        XCTAssertFalse(mobileInherited.desktopModeEnabled)
    }

    // MARK: - Media probe regression

    func testMediaProbeStillRunsInDesktopMode() async throws {
        let (server, port) = try await startServer()
        self.server = server
        try installWindow()
        let session = try makeSession(port: port, desktop: true, width: 1920)
        defer { session.tearDown() }

        try await load(desktopModeURL(port), in: session)
        let probeAvailable = try await evaluate(
            "typeof window.__cloudFloatProbe === 'object'",
            in: session.webView
        ) as? Bool ?? false
        XCTAssertTrue(probeAvailable, "MediaProbe did not initialize in desktop mode")
        XCTAssertEqual(
            session.configuration.userContentController.userScripts.filter {
                $0.source.contains("cloudFloatMedia")
            }.count,
            1
        )
    }

    // MARK: - Helpers

    private func assertDesktopFit(
        session: BrowserSession,
        layoutWidth: Double,
        visibleWidth: Double,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let expectedScale = visibleWidth / layoutWidth
        var metrics = try await pageMetrics(session.webView)
        // WebKit applies the viewport zoom asynchronously on the very first load in a process,
        // so wait (bounded) until layout width, zoom and fitted content agree.
        for _ in 0..<30 {
            let zoomSettled = abs(session.webView.scrollView.zoomScale - expectedScale) <= 0.02
            let contentSettled = abs(session.webView.scrollView.contentSize.width - visibleWidth) <= 3
            let layoutSettled = abs(number(metrics, "clientWidth") - layoutWidth) <= 0.5
            if zoomSettled && contentSettled && layoutSettled { break }
            try await Task.sleep(nanoseconds: 100_000_000)
            metrics = try await pageMetrics(session.webView)
        }
        let ua = try await userAgent(session.webView)

        XCTAssertTrue(ua.contains("Macintosh"), "\(context): desktop UA missing: \(ua)", file: file, line: line)
        XCTAssertEqual(number(metrics, "clientWidth"), layoutWidth, accuracy: 0.5, "\(context): layout width", file: file, line: line)
        XCTAssertEqual(number(metrics, "scrollWidth"), layoutWidth, accuracy: 0.5, "\(context): scroll width", file: file, line: line)
        XCTAssertEqual(number(metrics, "visualWidth"), layoutWidth, accuracy: 0.5, "\(context): visual viewport width", file: file, line: line)
        XCTAssertEqual(number(metrics, "visualScale"), expectedScale, accuracy: 0.02, "\(context): visual scale", file: file, line: line)
        XCTAssertEqual(session.webView.scrollView.zoomScale, expectedScale, accuracy: 0.02, "\(context): zoom scale", file: file, line: line)
        XCTAssertEqual(session.webView.scrollView.contentSize.width, visibleWidth, accuracy: 2, "\(context): fitted content width", file: file, line: line)

        let meta = try await viewportMeta(session.webView)
        XCTAssertTrue(meta.contains("width=\(Int(layoutWidth))"), "\(context): meta width: \(meta)", file: file, line: line)
        XCTAssertTrue(meta.contains("minimum-scale="), "\(context): minimum-scale missing: \(meta)", file: file, line: line)
        XCTAssertFalse(
            meta.contains("initial-scale=1,"),
            "\(context): width + initial-scale=1 is the broken combination: \(meta)",
            file: file,
            line: line
        )
    }

    private func pageMetrics(_ webView: WKWebView) async throws -> [String: Any] {
        let raw = try await evaluate(
            """
            (function(){
              var viewport = window.visualViewport || {};
              var meta = document.querySelector('meta[name="viewport"]');
              return JSON.stringify({
                clientWidth: document.documentElement.clientWidth,
                clientHeight: document.documentElement.clientHeight,
                scrollWidth: document.documentElement.scrollWidth,
                innerWidth: window.innerWidth,
                innerHeight: window.innerHeight,
                dpr: window.devicePixelRatio,
                visualWidth: viewport.width || 0,
                visualHeight: viewport.height || 0,
                visualScale: viewport.scale || 0,
                meta: meta ? meta.getAttribute('content') : ''
              });
            })()
            """,
            in: webView
        ) as? String ?? "{}"
        return try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] ?? [:]
    }

    private func viewportMeta(_ webView: WKWebView) async throws -> String {
        try await evaluate(
            "(document.querySelector('meta[name=viewport]') || {}).content || ''",
            in: webView
        ) as? String ?? ""
    }

    private func userAgent(_ webView: WKWebView) async throws -> String {
        try await evaluate("navigator.userAgent", in: webView) as? String ?? ""
    }

    private func number(_ metrics: [String: Any], _ key: String) -> Double {
        (metrics[key] as? NSNumber)?.doubleValue ?? -1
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

    private func makeSession(port: UInt16, desktop: Bool, width: Int) throws -> BrowserSession {
        let directory = LocalHTTPServer.testPagesDirectory()
        let policy = NavigationPolicy(
            allowsLocalTestPages: true,
            localTestPorts: [Int(port)],
            allowedFileDirectory: directory
        )
        let session = BrowserSession(
            navigationPolicy: policy,
            inPageControlEnabled: true,
            websiteDataStore: .nonPersistent(),
            desktopModeEnabled: desktop,
            desktopViewportWidth: width
        )
        let root = try XCTUnwrap(root)
        root.view.addSubview(session.webView)
        session.webView.frame = CGRect(x: 0, y: 0, width: 393, height: 830)
        root.view.layoutIfNeeded()
        return session
    }

    private func rotate(_ webView: WKWebView, to size: CGSize) {
        webView.frame = CGRect(origin: .zero, size: size)
        root?.view.layoutIfNeeded()
        window?.layoutIfNeeded()
    }

    private func startServer() async throws -> (LocalHTTPServer, UInt16) {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw DesktopModeTestError.missingTestPages
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        return (server, port)
    }

    private func desktopModeURL(_ port: UInt16) -> URL {
        URL(string: "http://127.0.0.1:\(port)/desktop-mode.html")!
    }

    private func load(_ url: URL, in session: BrowserSession) async throws {
        try await waitForLoad(session) {
            session.webView.load(URLRequest(url: url))
        }
        try await Task.sleep(nanoseconds: 500_000_000)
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

private enum DesktopModeTestError: LocalizedError {
    case missingTestPages

    var errorDescription: String? {
        "TestPages resource is missing"
    }
}
