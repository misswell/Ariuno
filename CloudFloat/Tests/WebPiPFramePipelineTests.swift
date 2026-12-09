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

        pipeline.enqueue(makeImage(size: CGSize(width: 40, height: 40), color: .systemGreen))
        XCTAssertEqual(pipeline.framesEnqueued, 2)
        XCTAssertEqual(pipeline.framesDroppedForBackpressure, 1)
    }

    private func makeImage(size: CGSize, color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
