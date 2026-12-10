import AVKit
import WebKit
import XCTest
@testable import Ariuno

@MainActor
final class WebPagePictureInPictureSessionTests: XCTestCase {
    func testUnsupportedPlatformFailsClosedWithoutAllocatingPipeline() async {
        let fixture = makeFixture(platformSupportsPiP: false)
        defer { fixture.tearDown() }

        do {
            try await fixture.session.start(mode: .entirePage)
            XCTFail("unsupported platform must not start")
        } catch let error as WebPagePiPError {
            XCTAssertEqual(error, .platformUnsupported)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(
            fixture.session.state,
            .failed(WebPagePiPError.platformUnsupported.localizedDescription)
        )
        XCTAssertFalse(fixture.session.hasAllocatedResources)
        XCTAssertEqual(fixture.session.metrics.framesEnqueued, 0)
    }

    func testDetachedWebViewIsRejectedBeforeCreatingController() async {
        let fixture = makeFixture(platformSupportsPiP: true)
        defer { fixture.tearDown() }

        do {
            try await fixture.session.start()
            XCTFail("detached web view must not start")
        } catch let error as WebPagePiPError {
            XCTAssertEqual(error, .webViewDetached)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(fixture.session.hasAllocatedResources)
    }

    func testStopIsIdempotentAndReleasesAllResources() async {
        let fixture = makeFixture(platformSupportsPiP: false)
        defer { fixture.tearDown() }
        _ = try? await fixture.session.start()
        fixture.session.stop()
        fixture.session.stop()
        XCTAssertEqual(fixture.session.state, .idle)
        XCTAssertFalse(fixture.session.hasAllocatedResources)
        XCTAssertFalse(fixture.session.isPagePiPActive)
    }

    func testProcessTerminationFailsSessionAndClearsMetricsEvidence() async {
        let fixture = makeFixture(platformSupportsPiP: false)
        defer { fixture.tearDown() }
        _ = try? await fixture.session.start()
        fixture.session.handleProcessTermination()
        XCTAssertEqual(fixture.session.metrics.processTerminationCount, 1)
        XCTAssertFalse(fixture.session.hasAllocatedResources)
        // The start already failed on this simulated device, so termination is recorded as
        // evidence but must not manufacture a new "was running" failure state.
        XCTAssertEqual(
            fixture.session.state,
            .failed(WebPagePiPError.platformUnsupported.localizedDescription)
        )
    }

    func testBackgroundDurationAccumulatesOnlyBetweenBackgroundTransitions() {
        var metrics = WebPagePiPMetrics()
        let start = Date(timeIntervalSince1970: 1_000)
        metrics.beginBackground(at: start)
        metrics.beginBackground(at: start.addingTimeInterval(1))
        metrics.endBackground(at: start.addingTimeInterval(12))
        metrics.endBackground(at: start.addingTimeInterval(20))
        XCTAssertEqual(metrics.accumulatedBackgroundDuration, 12, accuracy: 0.001)
        XCTAssertNil(metrics.backgroundStartedAt)
        XCTAssertEqual(metrics.backgroundDuration, 12, accuracy: 0.001)
    }

    func testBackgroundTransitionsAreIgnoredBeforeASessionStarts() {
        let fixture = makeFixture(platformSupportsPiP: false)
        defer { fixture.tearDown() }
        fixture.session.handleAppPhase(background: true)
        XCTAssertNil(fixture.session.metrics.backgroundStartedAt)
        XCTAssertEqual(fixture.session.metrics.accumulatedBackgroundDuration, 0)
    }

    func testStopDuringStartupPreventsObsoleteStartFromResurrectingSession() async throws {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            throw XCTSkip("No active UIWindowScene for PiP startup race test")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()

        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 360, height: 640),
            configuration: configuration
        )
        root.view.addSubview(webView)
        runtimeMonitor.attach(webView: webView)
        // This test targets start/stop generation handling, not WebKit navigation. Injecting
        // page availability keeps it deterministic when the full suite has just torn down a
        // WebContent process; the real local-page navigation is covered by the integration
        // tests in CloudSessionLabIntegrationTests.
        webView.loadHTMLString(
            "<html><body>startup race</body></html>",
            baseURL: URL(string: "https://example.invalid/")
        )

        let snapshotGate = DispatchSemaphore(value: 0)
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            initialSnapshotTimeout: 2,
            pageAvailabilityProvider: { true },
            snapshotProvider: { _, completion in
                DispatchQueue.global().async {
                    snapshotGate.wait()
                    let image = UIGraphicsImageRenderer(size: CGSize(width: 36, height: 64)).image {
                        $0.fill(CGRect(x: 0, y: 0, width: 36, height: 64))
                    }
                    DispatchQueue.main.async { completion(image, nil) }
                }
            },
            platformSupportsPiP: { true }
        )
        defer {
            snapshotGate.signal()
            session.stop()
            runtimeMonitor.shutdown()
            window.isHidden = true
        }

        let starting = expectation(description: "session reached starting")
        session.onStateChanged = { state in
            if state == .starting { starting.fulfill() }
        }
        let startTask = Task { try await session.start() }
        await fulfillment(of: [starting], timeout: 1)

        session.stop()
        XCTAssertEqual(session.state, .idle)
        snapshotGate.signal()

        do {
            try await startTask.value
            XCTFail("cancelled start must not report success")
        } catch let error as WebPagePiPError {
            XCTAssertEqual(error, .startCancelled)
        }
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.isPagePiPActive)
        XCTAssertFalse(session.hasAllocatedResources)
    }

    func testCleanupEndsOpenBackgroundInterval() async throws {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            throw XCTSkip("No active UIWindowScene for PiP lifecycle test")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()

        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 360, height: 640),
            configuration: configuration
        )
        root.view.addSubview(webView)
        runtimeMonitor.attach(webView: webView)
        webView.loadHTMLString(
            "<html><body>background lifecycle</body></html>",
            baseURL: URL(string: "https://example.invalid/")
        )
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            initialSnapshotTimeout: 0.2,
            snapshotProvider: { _, _ in
                // Keep the session in `.starting` until the test simulates a stop.
            },
            platformSupportsPiP: { true }
        )
        defer {
            session.stop()
            runtimeMonitor.shutdown()
            window.isHidden = true
        }

        let starting = expectation(description: "session publishes starting state")
        session.onStateChanged = { state in
            guard state == .starting else { return }
            session.handleAppPhase(background: true)
            starting.fulfill()
        }
        let startTask = Task { try await session.start() }
        await fulfillment(of: [starting], timeout: 1)
        XCTAssertNotNil(session.metrics.backgroundStartedAt)
        try await Task.sleep(nanoseconds: 30_000_000)

        session.handleProcessTermination()
        _ = await startTask.result

        XCTAssertNil(session.metrics.backgroundStartedAt)
        XCTAssertGreaterThan(session.metrics.accumulatedBackgroundDuration, 0)
        XCTAssertEqual(
            session.metrics.backgroundDuration,
            session.metrics.accumulatedBackgroundDuration,
            accuracy: 0.001
        )
        XCTAssertFalse(session.hasAllocatedResources)
    }

    func testNavigationStartedResetsRuntimeButKeepsWebViewIdentity() async {
        let fixture = makeFixture(platformSupportsPiP: false)
        defer { fixture.tearDown() }
        fixture.session.handleNavigationStarted()
        XCTAssertTrue(fixture.runtimeMonitor.frames.isEmpty)
        XCTAssertEqual(ObjectIdentifier(fixture.webView), fixture.webViewIdentity)
    }

    func testZeroSizedViewportDoesNotProduceDegenerateFrameSize() async {
        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        runtimeMonitor.attach(webView: webView)
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            platformSupportsPiP: { false }
        )
        defer { runtimeMonitor.shutdown() }
        // A zero bounds must not yield a 1×1 buffer; it falls back to a portrait phone viewport.
        XCTAssertEqual(session.frameSize.height, 720)
        XCTAssertGreaterThan(session.frameSize.width, 200)
        XCTAssertEqual(session.frameSize.aspectRatio, 390.0 / 844.0, accuracy: 0.01)
    }

    func testSnapshotTimeoutFailsInsteadOfHangingForever() async {
        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 360, height: 640),
            configuration: configuration
        )
        webView.loadHTMLString("<html><body>timeout</body></html>", baseURL: nil)
        runtimeMonitor.attach(webView: webView)
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            initialSnapshotTimeout: 0.2,
            snapshotProvider: { _, _ in
                // Simulates a suspended WebContent process that never calls back.
            },
            platformSupportsPiP: { false }
        )
        defer { runtimeMonitor.shutdown() }

        let started = Date()
        do {
            _ = try await session.performSnapshot(timeout: 0.2)
            XCTFail("a snapshot that never calls back must time out")
        } catch let error as WebPagePiPError {
            XCTAssertEqual(error, .snapshotTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testSnapshotTimeoutIgnoresALateWebKitCallback() async {
        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 360, height: 640),
            configuration: configuration
        )
        runtimeMonitor.attach(webView: webView)
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            snapshotProvider: { _, completion in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    completion(UIImage(), nil)
                }
            },
            platformSupportsPiP: { false }
        )
        defer { runtimeMonitor.shutdown() }

        do {
            _ = try await session.performSnapshot(timeout: 0.1)
            XCTFail("expected timeout")
        } catch let error as WebPagePiPError {
            XCTAssertEqual(error, .snapshotTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        // Give the late callback a chance to double-resume; a crash would fail this test run.
        try? await Task.sleep(nanoseconds: 400_000_000)
    }

    func testSnapshotConfigurationRequestsFreshScreenUpdates() async throws {
        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 360, height: 640),
            configuration: configuration
        )
        runtimeMonitor.attach(webView: webView)
        var capturedConfigurations: [WKSnapshotConfiguration] = []
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            snapshotProvider: { configuration, completion in
                capturedConfigurations.append(configuration)
                completion(
                    UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
                        UIColor.systemBlue.setFill()
                        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
                    },
                    nil
                )
            },
            platformSupportsPiP: { false }
        )
        defer { runtimeMonitor.shutdown() }

        _ = try await session.performSnapshot()

        let snapshotConfiguration = try XCTUnwrap(capturedConfigurations.first)
        XCTAssertTrue(
            snapshotConfiguration.afterScreenUpdates,
            "a cached WebKit render would freeze PiP while the live page continues"
        )
        XCTAssertEqual(snapshotConfiguration.rect, CGRect(x: 0, y: 0, width: 360, height: 640))

        session.handleAppPhase(background: true)
        _ = try await session.performSnapshot()
        let backgroundConfiguration = try XCTUnwrap(capturedConfigurations.last)
        XCTAssertFalse(
            backgroundConfiguration.afterScreenUpdates,
            "background snapshots must not wait for a foreground screen update that never arrives"
        )
    }

    private struct Fixture {
        let webView: WKWebView
        let runtimeMonitor: WebPageRuntimeMonitor
        let session: WebPagePictureInPictureSession
        let webViewIdentity: ObjectIdentifier
        let tearDown: () -> Void
    }

    private func makeFixture(platformSupportsPiP: Bool, loadPage: Bool = false) -> Fixture {
        let configuration = WKWebViewConfiguration()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 640), configuration: configuration)
        if loadPage {
            webView.loadHTMLString("<html><body>session</body></html>", baseURL: nil)
        }
        runtimeMonitor.attach(webView: webView)
        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            platformSupportsPiP: { platformSupportsPiP }
        )
        return Fixture(
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            session: session,
            webViewIdentity: ObjectIdentifier(webView),
            tearDown: {
                session.stop()
                runtimeMonitor.shutdown()
            }
        )
    }
}
