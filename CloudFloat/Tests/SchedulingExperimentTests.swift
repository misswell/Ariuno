import XCTest
@testable import Ariuno

@MainActor
final class SchedulingExperimentTests: XCTestCase {
    private func makeRun(
        ticks: Int = 0,
        frames: Int = 0,
        background: TimeInterval = 60,
        usesPagePiP: Bool = true
    ) -> SchedulingExperimentModel.Run {
        SchedulingExperimentModel.Run(
            policy: .none,
            usesPagePiP: usesPagePiP,
            startedAt: Date(timeIntervalSince1970: 1_000),
            backgroundSeconds: background,
            ticksAtEnd: ticks,
            framesAtEnd: frames
        )
    }

    func testZeroTicksInBackgroundIsReportedAsNoExecution() {
        let run = makeRun(ticks: 0)
        XCTAssertEqual(run.tickDelta, 0)
        XCTAssertTrue(run.conclusion.contains("无 JS 心跳"), run.conclusion)
    }

    func testContinuousTicksAreReportedAsRunning() {
        let run = makeRun(ticks: 60)
        XCTAssertEqual(run.observedTickRate, 1, accuracy: 0.001)
        XCTAssertEqual(run.conclusion, "后台 JS 持续执行")
    }

    func testThrottledTicksAreReportedAsThrottled() {
        let run = makeRun(ticks: 6)
        XCTAssertEqual(run.observedTickRate, 0.1, accuracy: 0.001)
        XCTAssertTrue(run.conclusion.contains("被节流"), run.conclusion)
    }

    func testShortBackgroundSampleIsNotTreatedAsEvidence() {
        let run = makeRun(ticks: 0, background: 2)
        XCTAssertEqual(run.conclusion, "样本过短")
    }

    func testFrameDeltaNeverGoesNegative() {
        var run = makeRun(frames: 3)
        run.framesAtStart = 10
        run.framesAtEnd = 3
        XCTAssertEqual(run.frameDelta, 0)
    }

    func testPagePiPSummaryDistinguishesNotStartedFromFailed() {
        var run = makeRun(usesPagePiP: false)
        XCTAssertEqual(run.pipSummary, "未启用网页 PiP")

        run = makeRun(usesPagePiP: true)
        run.pipStarted = false
        run.pipError = "当前设备不支持系统画中画"
        XCTAssertTrue(run.pipSummary.contains("未启动"), run.pipSummary)
        XCTAssertTrue(run.pipSummary.contains("当前设备不支持系统画中画"), run.pipSummary)

        run.pipStarted = true
        run.pipError = nil
        XCTAssertEqual(run.pipSummary, "网页 PiP 已启动")
    }

    func testExportContainsMeasuredRunsOnly() throws {
        let model = SchedulingExperimentModel()
        defer { model.shutdown() }

        let emptyURL = try model.exportRunsJSON()
        let emptyJSON = try String(contentsOf: emptyURL, encoding: .utf8)
        XCTAssertTrue(emptyJSON.contains("\"runs\" : ["), emptyJSON)

        // A run is only recorded after a real background transition, so the export is empty
        // until then. This pins that no placeholder/synthetic run is serialized.
        XCTAssertFalse(emptyJSON.contains("\"ticksAtEnd\" : 60"), emptyJSON)
    }
}
