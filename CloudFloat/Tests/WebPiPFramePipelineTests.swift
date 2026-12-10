import CoreMedia
import UIKit
import WebKit
import XCTest
@testable import Ariuno

@MainActor
final class WebPiPFramePipelineTests: XCTestCase {
    func testFrameSizeFitsWithinMaximumDimensionAndPreservesAspect() {
        let size = WebPiPFrameSize.fitting(
            aspectSize: CGSize(width: 1179, height: 2556),
            maximumDimension: 720
        )
        XCTAssertEqual(size.height, 720)
        XCTAssertEqual(Double(size.width), 332, accuracy: 1)
        XCTAssertEqual(size.aspectRatio, 1179.0 / 2556.0, accuracy: 0.01)
    }

    func testConverterProducesBGRAImageBufferSample() throws {
        let size = WebPiPFrameSize(width: 64, height: 96)
        let converter = try WebPiPFrameConverter(size: size)
        let image = makeImage(size: CGSize(width: 64, height: 96), color: .systemTeal)
        let sample = try converter.makeSampleBuffer(
            from: image,
            presentationTime: .zero,
            duration: CMTime(value: 1, timescale: 30)
        )
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else {
            return XCTFail("sample buffer has no image buffer")
        }
        XCTAssertEqual(CVPixelBufferGetWidth(pixelBuffer), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(pixelBuffer), 96)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(pixelBuffer), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
    }

    func testPipelineInstallsRunningHostClockTimebase() throws {
        let hostSeconds: Double = 12_345.5
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 32, height: 32),
            hostTime: {
                CMTime(seconds: hostSeconds, preferredTimescale: 1_000_000)
            },
            readinessProvider: { true }
        )
        try pipeline.start()
        let timebase = try XCTUnwrap(
            pipeline.displayLayer.controlTimebase,
            "sample-buffer PiP requires a host-clock timebase"
        )
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1, accuracy: 0.001)
        XCTAssertEqual(
            CMTimebaseGetTime(timebase).seconds,
            hostSeconds,
            accuracy: 1
        )
        pipeline.enqueue(makeImage(size: CGSize(width: 32, height: 32), color: .systemBlue))
        XCTAssertEqual(pipeline.latestPresentationTimeSeconds, hostSeconds, accuracy: 0.01)
    }

    func testSynchronizeTimebaseRestoresRunningHostClockTimebase() throws {
        let hostSeconds: Double = 22_000
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 32, height: 32),
            hostTime: {
                CMTime(seconds: hostSeconds, preferredTimescale: 1_000_000)
            }
        )
        try pipeline.start()
        let timebase = try XCTUnwrap(pipeline.displayLayer.controlTimebase)
        CMTimebaseSetRate(timebase, rate: 0)
        pipeline.displayLayer.controlTimebase = nil

        pipeline.synchronizeTimebase()

        XCTAssertNotNil(
            pipeline.displayLayer.controlTimebase,
            "PiP startup must restore the host-clock timebase instead of leaving AVKit paused"
        )
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1, accuracy: 0.001)
    }

    func testSuccessiveDistinctFramesAreAcceptedByTheRenderer() throws {
        var hostSeconds: Double = 20_000
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 32, height: 32),
            hostTime: {
                CMTime(seconds: hostSeconds, preferredTimescale: 1_000_000)
            },
            readinessProvider: { true }
        )
        try pipeline.start()
        let colors: [UIColor] = [.systemRed, .systemGreen, .systemBlue, .systemOrange]
        for color in colors {
            hostSeconds += 0.25
            pipeline.enqueue(makeImage(size: CGSize(width: 32, height: 32), color: color))
        }
        XCTAssertEqual(
            pipeline.framesEnqueued,
            colors.count,
            "every fresh snapshot must reach the renderer, not just the first frame"
        )
        XCTAssertNil(pipeline.lastError)
        XCTAssertEqual(pipeline.state, .streaming)
    }

    @available(iOS 17.4, *)
    func testDisplayLayerShowsNewSnapshotPixels() async throws {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            throw XCTSkip("No active UIWindowScene for display-layer rendering test")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 128, height: 128)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 64, height: 64)
        )
        pipeline.displayLayer.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
        host.view.layer.addSublayer(pipeline.displayLayer)
        try pipeline.start()

        pipeline.enqueue(makeImage(size: CGSize(width: 64, height: 64), color: .systemRed))
        try await Task.sleep(nanoseconds: 500_000_000)
        let red = try XCTUnwrap(
            pipeline.displayLayer.sampleBufferRenderer.displayedPixelBuffer(),
            "the renderer should display the first snapshot"
        )

        pipeline.enqueue(makeImage(size: CGSize(width: 64, height: 64), color: .systemBlue))
        try await Task.sleep(nanoseconds: 500_000_000)
        let blue = try XCTUnwrap(
            pipeline.displayLayer.sampleBufferRenderer.displayedPixelBuffer(),
            "the renderer should keep displaying a frame"
        )

        XCTAssertNotEqual(
            try centerPixel(of: red),
            try centerPixel(of: blue),
            "a new snapshot must replace the displayed PiP image"
        )
    }

    private func centerPixel(of pixelBuffer: CVPixelBuffer) throws -> UInt32 {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let x = CVPixelBufferGetWidth(pixelBuffer) / 2
        let y = CVPixelBufferGetHeight(pixelBuffer) / 2
        let pointer = base.advanced(by: y * bytesPerRow + x * 4)
            .assumingMemoryBound(to: UInt32.self)
        return pointer.pointee
    }

    func testPipelineCountsFramesAndDetectsFreshness() throws {
        var clock = Date(timeIntervalSince1970: 1_000)
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 48, height: 64),
            freshnessTimeout: 1,
            now: { clock }
        )
        try pipeline.start()
        let image = makeImage(size: CGSize(width: 48, height: 64), color: .systemBlue)
        pipeline.enqueue(image)
        XCTAssertEqual(pipeline.framesEnqueued, 1)
        XCTAssertNotNil(pipeline.lastFrameAt)
        XCTAssertNotNil(pipeline.lastFramePixelSignature)

        clock = clock.addingTimeInterval(0.5)
        pipeline.enqueue(image)
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertGreaterThan(pipeline.averageFramesPerSecond, 0)

        clock = clock.addingTimeInterval(2)
        pipeline.checkFreshness()
        guard case .stale = pipeline.state else {
            return XCTFail("expected stale pipeline, got \(pipeline.state)")
        }
    }

    func testPipelineStopRemovesDisplayedImageAndStopsAcceptingFrames() throws {
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 40, height: 40)
        )
        try pipeline.start()
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemRed))
        XCTAssertEqual(pipeline.framesEnqueued, 1)
        pipeline.stop()
        XCTAssertEqual(pipeline.state, .idle)
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemGreen))
        XCTAssertEqual(pipeline.framesEnqueued, 1, "stopped pipeline must ignore new frames")
    }

    func testDifferentImagesProduceDifferentSignatures() throws {
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 32, height: 32)
        )
        try pipeline.start()
        pipeline.enqueue(makeImage(size: CGSize(width: 32, height: 32), color: .white))
        let white = pipeline.lastFramePixelSignature
        pipeline.enqueue(makeImage(size: CGSize(width: 32, height: 32), color: .black))
        let black = pipeline.lastFramePixelSignature
        XCTAssertNotNil(white)
        XCTAssertNotNil(black)
        XCTAssertNotEqual(white, black)
    }

    func testRecoverClearsStaleEvidenceAndKeepsAcceptingFrames() throws {
        var clock = Date(timeIntervalSince1970: 2_000)
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 40, height: 40),
            freshnessTimeout: 1,
            now: { clock }
        )
        try pipeline.start()
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemRed))
        clock = clock.addingTimeInterval(3)
        pipeline.checkFreshness()
        guard case .stale = pipeline.state else {
            return XCTFail("expected stale before recovery, got \(pipeline.state)")
        }

        pipeline.recover()
        XCTAssertEqual(pipeline.state, .starting)
        XCTAssertNil(pipeline.lastFrameAt, "recovery must not keep a stale frame timestamp")
        XCTAssertTrue(pipeline.isStreaming)
        XCTAssertTrue(
            pipeline.shouldAttemptEnqueue,
            "recovery must permit one enqueue even if the flushed renderer reports not ready"
        )

        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemBlue))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertEqual(pipeline.state, .streaming)
    }

    func testRecoverIsIgnoredAfterStop() throws {
        let pipeline = try WebPiPFramePipeline(size: WebPiPFrameSize(width: 40, height: 40))
        try pipeline.start()
        pipeline.stop()
        pipeline.recover()
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertFalse(pipeline.isStreaming)
    }

    func testRecoveryPermitsExactlyOneFrameWhileRendererIsNotReady() throws {
        var rendererReady = true
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 40, height: 40),
            readinessProvider: { rendererReady }
        )
        try pipeline.start()
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemRed))
        XCTAssertEqual(pipeline.framesEnqueued, 1)

        // A flush can report "not ready" even though the next enqueue is the one that
        // resumes rendering. Recovery must admit that frame, then restore backpressure.
        rendererReady = false
        pipeline.recover()
        XCTAssertTrue(pipeline.shouldAttemptEnqueue)
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemBlue))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertEqual(pipeline.framesDroppedForBackpressure, 0)
        XCTAssertFalse(pipeline.shouldAttemptEnqueue)

        // The first frame after recovery is held because the renderer is not ready. It is
        // not a backpressure drop: no earlier frame is pending. The next frame replaces it,
        // so PiP resumes from current page content rather than from a stale first frame.
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemGreen))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertEqual(pipeline.framesDroppedForBackpressure, 0)
        XCTAssertEqual(pipeline.pendingFrameCount, 1)

        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemOrange))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertEqual(pipeline.framesDroppedForBackpressure, 1)
        XCTAssertEqual(pipeline.pendingFrameCount, 1)

        rendererReady = true
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemPurple))
        XCTAssertEqual(pipeline.framesEnqueued, 3)
        XCTAssertEqual(pipeline.pendingFrameCount, 0)
    }

    func testSamplesUseHostClockTimestamps() throws {
        var hostSeconds: Double = 12_345.5
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 40, height: 40),
            hostTime: {
                CMTime(seconds: hostSeconds, preferredTimescale: 1_000_000)
            }
        )
        try pipeline.start()
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemBlue))
        XCTAssertEqual(pipeline.framesEnqueued, 1)

        hostSeconds += 0.25
        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemRed))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertGreaterThan(
            pipeline.latestPresentationTimeSeconds,
            hostSeconds - 0.001,
            "new frames must be stamped in host-clock time, not session-relative time"
        )
    }

    func testNewestFrameIsRenderedWhenRendererNeverReportsReady() throws {
        let pipeline = try WebPiPFramePipeline(
            size: WebPiPFrameSize(width: 40, height: 40),
            readinessProvider: { false }
        )
        try pipeline.start()
        for _ in 0..<20 {
            pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemRed))
        }
        XCTAssertEqual(pipeline.framesEnqueued, 0)
        XCTAssertEqual(pipeline.pendingFrameCount, 1)

        // Snapshot capture must not stop when the renderer is not ready. The newest page image
        // is retained and is the next sample offered when readiness returns.
        XCTAssertEqual(pipeline.framesDroppedForBackpressure, 19)
    }

    private func makeImage(size: CGSize, color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
