import WebKit
import XCTest
@testable import Ariuno

@MainActor
final class WebPageRuntimeMonitorTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 5_000)

    func testUserScriptInstallsHeartbeatInAllFramesWithoutAudioOrVisibilitySpoofing() {
        let script = WebPageRuntimeMonitor.makeUserScript()
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertFalse(script.isForMainFrameOnly)
        XCTAssertTrue(script.source.contains("cloudFloatRuntime"))
        XCTAssertTrue(script.source.contains("setInterval(tick, interval)"))
        XCTAssertTrue(script.source.contains("document.visibilityState"))
        XCTAssertFalse(script.source.contains("__airpipMedia"))
        XCTAssertFalse(script.source.contains("visibilityState = "))
    }

    func testHeartbeatSnapshotUpdatesCountersAndFreshness() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        var events: [WebPageRuntimeEvent] = []
        monitor.onEvent = { events.append($0) }

        monitor.receive(message(heartbeatCount: 3, open: 1, messages: 2, sent: 2))
        XCTAssertEqual(monitor.heartbeatCount, 3)
        XCTAssertEqual(monitor.aggregate.webSocketOpenCount, 1)
        XCTAssertEqual(monitor.aggregate.webSocketMessageCount, 2)
        XCTAssertEqual(monitor.frames.count, 1)
        XCTAssertFalse(monitor.isStale)
        XCTAssertTrue(events.contains { if case .snapshot = $0 { return true }; return false })
        XCTAssertTrue(events.contains {
            if case .webSocketChanged = $0 { return true }
            return false
        })

        clock = clock.addingTimeInterval(6)
        monitor.checkFreshness()
        XCTAssertTrue(monitor.isStale)
        XCTAssertTrue(events.contains {
            if case .heartbeatStale = $0 { return true }
            return false
        })

        monitor.receive(message(heartbeatCount: 9, open: 1, messages: 8, sent: 7))
        XCTAssertFalse(monitor.isStale)
        XCTAssertEqual(monitor.heartbeatCount, 9)
    }

    func testNonHeartbeatTrafficDoesNotRefreshHeartbeatFreshness() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        monitor.receive(message(heartbeatCount: 3))
        clock = clock.addingTimeInterval(6)
        monitor.checkFreshness()
        XCTAssertTrue(monitor.isStale)

        // WebSocket/title traffic can arrive even while the page's timer is suspended. It
        // must not clear stale state or move the heartbeat clock.
        var body = message(heartbeatCount: 3)
        body["type"] = "websocket"
        monitor.receive(body)
        XCTAssertTrue(monitor.isStale)
        XCTAssertEqual(monitor.heartbeatAge ?? -1, 6, accuracy: 0.001)

        clock = clock.addingTimeInterval(0.5)
        monitor.receive(message(heartbeatCount: 4))
        XCTAssertFalse(monitor.isStale)
        XCTAssertEqual(monitor.heartbeatAge ?? -1, 0, accuracy: 0.001)
    }

    func testInitialMessagesDoNotCreateAFakeHeartbeatGap() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        var start = message(heartbeatCount: 0)
        start["type"] = "start"
        monitor.receive(start)
        XCTAssertEqual(monitor.maximumHeartbeatGap, 0, accuracy: 0.001)
        XCTAssertNil(monitor.heartbeatAge, "start is not a page tick")

        clock = clock.addingTimeInterval(0.5)
        monitor.receive(message(heartbeatCount: 1))
        XCTAssertEqual(monitor.maximumHeartbeatGap, 0, accuracy: 0.001)

        clock = clock.addingTimeInterval(1.0)
        monitor.receive(message(heartbeatCount: 2))
        XCTAssertEqual(monitor.maximumHeartbeatGap, 1.0, accuracy: 0.001)
    }

    func testSubframeAggregatesAreSummedAndTopFrameIsChosenByTimestamp() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        monitor.receive(message(frameID: "child", top: false, timestamp: 1_000, open: 1))
        monitor.receive(message(frameID: "top", top: true, timestamp: 2_000, open: 1))
        monitor.receive(message(frameID: "child", top: false, timestamp: 3_000, open: 2))
        XCTAssertEqual(monitor.aggregate.frameCount, 2)
        XCTAssertEqual(monitor.aggregate.webSocketOpenCount, 3)
        XCTAssertEqual(monitor.lastSnapshot?.frameID, "top")
    }

    func testResetClearsFramesButKeepsHandlerRegistered() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        monitor.receive(message(heartbeatCount: 4, open: 1, messages: 1, sent: 1))
        XCTAssertEqual(monitor.frames.count, 1)
        monitor.reset(reason: "navigation")
        XCTAssertTrue(monitor.frames.isEmpty)
        XCTAssertNil(monitor.lastSnapshot)
        XCTAssertFalse(monitor.isStale)
        monitor.receive(message(heartbeatCount: 5, open: 0, messages: 0, sent: 0))
        XCTAssertEqual(monitor.heartbeatCount, 5)
    }

    func testHeartbeatGapMeasuresWallClockBetweenRealTicks() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        monitor.receive(message(heartbeatCount: 0))
        monitor.receive(message(heartbeatCount: 1))
        XCTAssertEqual(monitor.lastHeartbeatGap, 0, accuracy: 0.001)

        clock = clock.addingTimeInterval(1.1)
        monitor.receive(message(heartbeatCount: 2))
        XCTAssertEqual(monitor.lastHeartbeatGap, 1.1, accuracy: 0.001)
        XCTAssertEqual(monitor.maximumHeartbeatGap, 1.1, accuracy: 0.001)

        // A repeated counter is not a page tick and must not be recorded as a gap.
        clock = clock.addingTimeInterval(9)
        monitor.receive(message(heartbeatCount: 2))
        XCTAssertEqual(monitor.maximumHeartbeatGap, 1.1, accuracy: 0.001)

        monitor.reset(reason: "navigation")
        XCTAssertEqual(monitor.maximumHeartbeatGap, 0, accuracy: 0.001)
        XCTAssertEqual(monitor.lastHeartbeatGap, 0, accuracy: 0.001)
    }

    func testInvalidAndOversizedMessagesAreRejectedWithoutCrash() {
        let monitor = makeMonitor()
        defer { monitor.shutdown() }
        monitor.receive("not a dictionary")
        XCTAssertNotNil(monitor.lastError)
        monitor.receive(["type": "heartbeat"])
        XCTAssertTrue(monitor.frames.isEmpty)
    }

    private func makeMonitor() -> WebPageRuntimeMonitor {
        let configuration = WKWebViewConfiguration()
        return WebPageRuntimeMonitor(
            configuration: configuration,
            staleAfter: 5,
            now: { self.clock }
        )
    }

    private func message(
        frameID: String = "frame-top",
        top: Bool = true,
        timestamp: Double = 5_000_000,
        heartbeatCount: Int = 1,
        open: Int = 0,
        messages: Int = 0,
        sent: Int = 0
    ) -> [String: Any] {
        [
            "type": "heartbeat",
            "frameId": frameID,
            "origin": "http://127.0.0.1:8080",
            "isTopFrame": top,
            "timestamp": timestamp,
            "visibility": "hidden",
            "heartbeatCount": heartbeatCount,
            "intervalMilliseconds": 1_000,
            "online": true,
            "title": "Cloud Session Lab",
            "webSocketConnections": open,
            "webSocketOpenCount": open,
            "webSocketMessageCount": messages,
            "webSocketSentCount": sent,
            "webSocketCloseCount": 0,
            "webSocketErrorCount": 0,
            "webSocketOrigin": "http://127.0.0.1:8080"
        ]
    }
}
