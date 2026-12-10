import UIKit
import WebKit
import XCTest
@testable import Ariuno

/// End-to-end WebKit integration for the developer cloud-session lab page. It proves the
/// probe, WebSocket bridge and queue→game transition work in a real `WKWebView` on the
/// simulator. It does not and cannot prove iOS background execution; that stays UNVERIFIED.
@MainActor
final class CloudSessionLabIntegrationTests: XCTestCase {
    private var harness: CloudLabHarness?

    override func tearDown() {
        harness?.shutdown()
        harness = nil
        super.tearDown()
    }

    func testQueuePageTransitionsToGameWithLiveWebSocketAndCanvasFrames() async throws {
        let harness = try await makeHarness()
        self.harness = harness

        let socketExpectation = expectation(description: "websocket open + tick/ack")
        socketExpectation.assertForOverFulfill = false
        harness.runtimeMonitor.onEvent = { event in
            if case .webSocketChanged(let aggregate) = event,
               aggregate.webSocketOpenCount >= 1,
               aggregate.webSocketMessageCount >= 2,
               aggregate.webSocketSentCount >= 1 {
                socketExpectation.fulfill()
            }
        }

        let heartbeatExpectation = expectation(description: "at least three heartbeats")
        heartbeatExpectation.assertForOverFulfill = false
        harness.runtimeMonitor.addObserver { event in
            if case .snapshot(let snapshot) = event, snapshot.heartbeatCount >= 3 {
                heartbeatExpectation.fulfill()
            }
        }

        harness.webView.load(
            URLRequest(url: harness.baseURL.appendingPathComponent("cloud-session-lab.html")
                .appending(queryItems: [
                    URLQueryItem(name: "queue", value: "3"),
                    URLQueryItem(name: "ws", value: "/runtime")
                ]))
        )
        await fulfillment(of: [socketExpectation, heartbeatExpectation], timeout: 30)

        // The page starts in queue, then moves to game on its own timer. The probe must show
        // real JS execution both before and after the transition.
        try await waitUntil(timeout: 25) {
            let snapshot = harness.runtimeMonitor.lastSnapshot
            return snapshot?.title?.contains("In Game") == true
        }
        // Let the page keep running after the transition so ticks, frames and socket traffic
        // are observed on the game page itself rather than at the instant of the switch. Wait
        // on the page's own counter, not the probe's independent one-second timer, so the two
        // counters cannot race at the assertion boundary.
        try await waitUntilAsync(timeout: 15) {
            await self.pageTicks(in: harness.webView) >= 6
        }

        let state = try await evaluate(
            """
            (() => {
              const s = window.cloudSessionLab.snapshot();
              return JSON.stringify(s);
            })()
            """,
            in: harness.webView
        ) as? String
        let data = try XCTUnwrap(state?.data(using: .utf8))
        let snapshot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(snapshot["phase"] as? String, "game")
        XCTAssertGreaterThanOrEqual(snapshot["ticks"] as? Int ?? 0, 6)
        XCTAssertGreaterThanOrEqual(snapshot["frames"] as? Int ?? 0, 30)
        XCTAssertGreaterThanOrEqual(snapshot["socketMessages"] as? Int ?? 0, 2)
        XCTAssertGreaterThanOrEqual(snapshot["socketSends"] as? Int ?? 0, 1)
        XCTAssertEqual(snapshot["connected"] as? Bool, true)

        let aggregate = harness.runtimeMonitor.aggregate
        XCTAssertGreaterThanOrEqual(aggregate.webSocketOpenCount, 1)
        XCTAssertGreaterThanOrEqual(aggregate.webSocketMessageCount, 2)
        XCTAssertGreaterThanOrEqual(aggregate.webSocketSentCount, 1)
        XCTAssertTrue(
            aggregate.webSocketOrigins.contains(harness.origin),
            "origins=\(aggregate.webSocketOrigins) expected=\(harness.origin)"
        )
        XCTAssertGreaterThanOrEqual(harness.runtimeMonitor.heartbeatCount, 5)
        XCTAssertFalse(harness.runtimeMonitor.isStale)

        // The web view identity must not change during the transition: the same page session
        // must survive queue → game without a reload.
        XCTAssertEqual(ObjectIdentifier(harness.webView), harness.webViewIdentity)
    }

    func testRuntimeProbeReportsRealVisibilityAndNeverSpoofsIt() async throws {
        let harness = try await makeHarness()
        self.harness = harness

        let expectation = XCTestExpectation(description: "heartbeat")
        expectation.assertForOverFulfill = false
        harness.runtimeMonitor.onEvent = { event in
            if case .snapshot = event { expectation.fulfill() }
        }
        harness.webView.load(
            URLRequest(url: harness.baseURL.appendingPathComponent("cloud-session-lab.html"))
        )
        await fulfillment(of: [expectation], timeout: 25)

        let visibility = try await evaluate(
            "document.visibilityState",
            in: harness.webView
        ) as? String
        let reported = harness.runtimeMonitor.visibility
        XCTAssertEqual(reported, visibility)
        XCTAssertNotEqual(reported, "spoofed")
    }

    func testTakeSnapshotFollowsLiveCanvasProgress() async throws {
        let harness = try await makeHarness()
        self.harness = harness

        let loaded = expectation(description: "animated canvas page loaded")
        loaded.assertForOverFulfill = false
        harness.runtimeMonitor.onEvent = { event in
            if case .snapshot(let snapshot) = event,
               snapshot.isTopFrame,
               snapshot.heartbeatCount >= 1 {
                loaded.fulfill()
            }
        }
        harness.webView.load(
            URLRequest(url: harness.baseURL.appendingPathComponent("cloud-session-lab.html")
                .appending(queryItems: [
                    URLQueryItem(name: "queue", value: "60")
                ]))
        )
        await fulfillment(of: [loaded], timeout: 25)
        try await waitUntilAsync(timeout: 10) {
            let value = try? await self.evaluate(
                "window.cloudSessionLab ? window.cloudSessionLab.snapshot().frames : 0",
                in: harness.webView
            )
            return (value as? NSNumber)?.intValue ?? 0 >= 5
        }

        let session = WebPagePictureInPictureSession(
            tabID: UUID(),
            webView: harness.webView,
            runtimeMonitor: harness.runtimeMonitor,
            platformSupportsPiP: { false }
        )
        let first = try await session.performSnapshot(timeout: 5)
        try await Task.sleep(nanoseconds: 700_000_000)
        let second = try await session.performSnapshot(timeout: 5)

        let firstPNG = try XCTUnwrap(first.pngData())
        let secondPNG = try XCTUnwrap(second.pngData())
        XCTAssertNotEqual(
            firstPNG,
            secondPNG,
            "takeSnapshot returned an unchanged frame while the animated page kept painting"
        )
        XCTAssertEqual(ObjectIdentifier(harness.webView), harness.webViewIdentity)
    }

    // MARK: - Harness

    private struct CloudLabHarness {
        let server: LocalHTTPServer
        let baseURL: URL
        let origin: String
        let webView: WKWebView
        let runtimeMonitor: WebPageRuntimeMonitor
        let window: UIWindow
        let webViewIdentity: ObjectIdentifier
        let shutdown: () -> Void
    }

    private func makeHarness() async throws -> CloudLabHarness {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw LocalHTTPServer.ServerError.testPagesMissing
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        guard let baseURL = URL(string: "http://127.0.0.1:\(port)/") else {
            server.stop()
            throw LocalHTTPServer.ServerError.failedToStart("invalid port")
        }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            server.stop()
            throw LocalHTTPServer.ServerError.failedToStart("no window scene")
        }

        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.websiteDataStore = .nonPersistent()
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        configuration.userContentController.addUserScript(
            WebPageRuntimeMonitor.makeUserScript()
        )

        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 700),
            configuration: configuration
        )
        runtimeMonitor.attach(webView: webView)

        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let root = UIViewController()
        root.view.backgroundColor = .black
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.addSubview(webView)

        let identity = ObjectIdentifier(webView)
        return CloudLabHarness(
            server: server,
            baseURL: baseURL,
            origin: "http://127.0.0.1:\(port)",
            webView: webView,
            runtimeMonitor: runtimeMonitor,
            window: window,
            webViewIdentity: identity,
            shutdown: {
                runtimeMonitor.shutdown()
                webView.stopLoading()
                webView.removeFromSuperview()
                window.isHidden = true
                server.stop()
            }
        )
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

    private func waitUntil(
        timeout: TimeInterval,
        interval: TimeInterval = 0.2,
        _ condition: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    private func waitUntilAsync(
        timeout: TimeInterval,
        interval: TimeInterval = 0.2,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    private func pageTicks(in webView: WKWebView) async -> Int {
        guard let value = try? await evaluate(
            "window.cloudSessionLab ? window.cloudSessionLab.snapshot().ticks : 0",
            in: webView
        ) else {
            return 0
        }
        return (value as? NSNumber)?.intValue ?? 0
    }
}
