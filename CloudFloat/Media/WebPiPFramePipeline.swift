import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Pixel-buffer dimensions are deliberately capped. `takeSnapshot` already produces an
/// image at the web view's point size; rendering that at screen scale would create a
/// 1170×2532 buffer for every frame and make the sample-buffer path needlessly expensive.
struct WebPiPFrameSize: Equatable {
    let width: Int
    let height: Int

    init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
    }

    static func fitting(aspectSize: CGSize, maximumDimension: Int) -> WebPiPFrameSize {
        let width = max(1, aspectSize.width)
        let height = max(1, aspectSize.height)
        let scale = min(1, CGFloat(maximumDimension) / max(width, height))
        return WebPiPFrameSize(
            width: Int((width * scale).rounded()),
            height: Int((height * scale).rounded())
        )
    }

    /// A web view that has not been laid out yet reports a zero or degenerate bounds. Sampling
    /// that would allocate a 1×1 frame AVKit cannot usefully display, so use a typical phone
    /// portrait viewport instead of the unusable size.
    static func forViewport(
        _ viewport: CGSize,
        maximumDimension: Int,
        minimumDimension: CGFloat = 32
    ) -> WebPiPFrameSize {
        let usable = viewport.width >= minimumDimension && viewport.height >= minimumDimension
            ? viewport
            : CGSize(width: 390, height: 844)
        return fitting(aspectSize: usable, maximumDimension: maximumDimension)
    }

    var aspectRatio: CGFloat { CGFloat(width) / CGFloat(height) }
}

enum WebPiPFramePipelineError: Error, Equatable {
    case invalidImage
    case pixelBufferPoolUnavailable
    case pixelBufferAllocationFailed(Int32)
    case imageConversionFailed
    case formatDescriptionFailed(Int32)
    case sampleBufferCreationFailed(Int32)
    case rendererFailed(String)
}

/// Converts snapshot images into `CVPixelBuffer`s. The pool is allocated once for a stable
/// output size and is recycled by Core Video after each sample buffer is released.
final class WebPiPFrameConverter {
    private let pool: CVPixelBufferPool
    private let width: Int
    private let height: Int
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(size: WebPiPFrameSize) throws {
        self.width = size.width
        self.height = size.height
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var createdPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
            attributes as CFDictionary,
            &createdPool
        )
        guard status == kCVReturnSuccess, let createdPool else {
            throw WebPiPFramePipelineError.pixelBufferPoolUnavailable
        }
        self.pool = createdPool
    }

    var frameSize: WebPiPFrameSize { WebPiPFrameSize(width: width, height: height) }

    func makeSampleBuffer(
        from image: UIImage,
        presentationTime: CMTime,
        duration: CMTime
    ) throws -> CMSampleBuffer {
        guard let cgImage = image.cgImage else {
            throw WebPiPFramePipelineError.invalidImage
        }
        var optionalBuffer: CVPixelBuffer?
        let allocationStatus = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pool,
            &optionalBuffer
        )
        guard allocationStatus == kCVReturnSuccess, let pixelBuffer = optionalBuffer else {
            throw WebPiPFramePipelineError.pixelBufferAllocationFailed(allocationStatus)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw WebPiPFramePipelineError.imageConversionFailed
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            throw WebPiPFramePipelineError.imageConversionFailed
        }

        // Aspect-fit against black, matching how PiP presents video. Never crop the page:
        // status and queueing text must remain legible even when the window is narrow.
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        let scale = min(CGFloat(width) / imageSize.width, CGFloat(height) / imageSize.height)
        let drawSize = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        let drawRect = CGRect(
            x: (CGFloat(width) - drawSize.width) / 2,
            y: (CGFloat(height) - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        context.interpolationQuality = .medium
        context.draw(cgImage, in: drawRect)

        var formatDescription: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else {
            throw WebPiPFramePipelineError.formatDescriptionFailed(formatStatus)
        }
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw WebPiPFramePipelineError.sampleBufferCreationFailed(sampleStatus)
        }
        return sampleBuffer
    }
}

/// Owns the display layer, sample-buffer renderer, frame conversion, freshness accounting and
/// backpressure. It never claims that a PiP window alone means the page is still executing.
@MainActor
final class WebPiPFramePipeline: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case streaming
        case stale(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var framesEnqueued: Int = 0
    @Published private(set) var framesDroppedForBackpressure: Int = 0
    @Published private(set) var lastFrameAt: Date?
    @Published private(set) var lastFramePixelSignature: UInt64?
    @Published private(set) var lastError: String?
    @Published private(set) var averageFramesPerSecond: Double = 0

    let displayLayer = AVSampleBufferDisplayLayer()
    private let converter: WebPiPFrameConverter
    private let now: () -> Date
    private let freshnessTimeout: TimeInterval
    private let readinessProvider: (() -> Bool)?
    private var timebase: CMTimebase?
    private var startedAt: Date?
    private var recentFrameTimes: [Date] = []
    private var lastDroppedAt: Date?
    private var isRenderingFrames = false
    /// A flush briefly leaves the renderer reporting `isReadyForMoreMediaData == false` even
    /// though it will accept the next frame. Recovery therefore permits exactly one enqueue to
    /// bypass the backpressure guard; normal throttling resumes immediately afterwards.
    private var allowsOneFrameAfterRecovery = false

    init(
        size: WebPiPFrameSize,
        freshnessTimeout: TimeInterval = 2.0,
        now: @escaping () -> Date = Date.init,
        readinessProvider: (() -> Bool)? = nil
    ) throws {
        self.converter = try WebPiPFrameConverter(size: size)
        self.freshnessTimeout = freshnessTimeout
        self.now = now
        self.readinessProvider = readinessProvider
        super.init()
        configureLayer()
    }

    var frameSize: WebPiPFrameSize { converter.frameSize }
    var isReadyForMoreMediaData: Bool {
        readinessProvider?() ?? displayLayer.sampleBufferRenderer.isReadyForMoreMediaData
    }
    /// A recovery flush can leave the renderer temporarily reporting "not ready" even though
    /// it will accept the next frame. Callers use this instead of the raw readiness flag so
    /// the one recovery frame is not discarded before it reaches the renderer.
    var shouldAttemptEnqueue: Bool {
        isReadyForMoreMediaData || allowsOneFrameAfterRecovery
    }
    var isStreaming: Bool { isRenderingFrames }

    /// Starts the renderer timebase. The timebase is advanced by wall-clock time rather than
    /// by a fabricated media clock, so each snapshot is stamped with its actual capture time.
    func start() throws {
        guard !isRenderingFrames else { return }
        var createdTimebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &createdTimebase
        )
        guard status == noErr, let createdTimebase else {
            throw WebPiPFramePipelineError.rendererFailed("无法创建时间基")
        }
        timebase = createdTimebase
        displayLayer.controlTimebase = createdTimebase
        CMTimebaseSetRate(createdTimebase, rate: 1.0)
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        startedAt = now()
        framesEnqueued = 0
        framesDroppedForBackpressure = 0
        recentFrameTimes.removeAll()
        lastError = nil
        isRenderingFrames = true
        state = .starting
    }

    func enqueue(_ image: UIImage) {
        guard isRenderingFrames else { return }
        guard let startedAt else { return }
        let now = self.now()
        let time = CMTime(seconds: now.timeIntervalSince(startedAt), preferredTimescale: 600)
        let frameDuration = CMTime(value: 1, timescale: 30)

        // Snapshot callbacks can arrive faster than the renderer drains. Drop the newest
        // duplicate before allocating a pixel buffer; the page itself is not throttled.
        if isReadyForMoreMediaData {
            allowsOneFrameAfterRecovery = false
        } else if allowsOneFrameAfterRecovery {
            allowsOneFrameAfterRecovery = false
        } else {
            framesDroppedForBackpressure += 1
            lastDroppedAt = now
            return
        }

        do {
            let buffer = try converter.makeSampleBuffer(
                from: image,
                presentationTime: time,
                duration: frameDuration
            )
            displayLayer.sampleBufferRenderer.enqueue(buffer)
            if let error = displayLayer.sampleBufferRenderer.error {
                throw WebPiPFramePipelineError.rendererFailed(error.localizedDescription)
            }
            framesEnqueued += 1
            lastFrameAt = now
            lastFramePixelSignature = Self.pixelSignature(of: image)
            recentFrameTimes.append(now)
            if recentFrameTimes.count > 30 {
                recentFrameTimes.removeFirst(recentFrameTimes.count - 30)
            }
            updateRate()
            if case .streaming = state {
                // Keep the current state; freshness is evaluated by the watchdog.
            } else {
                state = .streaming
            }
            lastError = nil
        } catch {
            let message = String(describing: error)
            lastError = message
            state = .failed(message)
        }
    }

    /// Stops accepting frames and removes the last image. A fresh pipeline is required after
    /// a WebContent termination because old frames are not evidence of a live page.
    func stop() {
        isRenderingFrames = false
        allowsOneFrameAfterRecovery = false
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        timebase = nil
        state = .idle
    }

    /// Recovers a stalled renderer in place. Replacing the display layer would invalidate the
    /// `AVPictureInPictureController.ContentSource`, so this flushes the existing layer and
    /// restarts its timebase instead. It never touches the page, its navigation or WebView.
    func recover() {
        guard isRenderingFrames else { return }
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        if let timebase {
            CMTimebaseSetRate(timebase, rate: 0)
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
        }
        recentFrameTimes.removeAll()
        lastFrameAt = nil
        lastFramePixelSignature = nil
        lastError = nil
        allowsOneFrameAfterRecovery = true
        state = .starting
    }

    func checkFreshness() {
        guard isRenderingFrames, let lastFrameAt else {
            if isRenderingFrames {
                state = .stale("尚未收到网页帧")
            }
            return
        }
        let age = now().timeIntervalSince(lastFrameAt)
        if age > freshnessTimeout {
            state = .stale("最近一帧已 \(Int(age)) 秒未更新")
        } else if case .stale = state {
            state = .streaming
        }
    }

    private func configureLayer() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
    }

    private func updateRate() {
        guard let first = recentFrameTimes.first, let last = recentFrameTimes.last,
              recentFrameTimes.count > 1 else {
            averageFramesPerSecond = 0
            return
        }
        let elapsed = last.timeIntervalSince(first)
        averageFramesPerSecond = elapsed > 0
            ? Double(recentFrameTimes.count - 1) / elapsed
            : 0
    }

    /// Cheap change detector for diagnostics only. It is not a substitute for fresh page
    /// execution, but it helps distinguish a live frame from a repeated still image.
    private static func pixelSignature(of image: UIImage) -> UInt64? {
        guard let cgImage = image.cgImage else { return nil }
        let width = min(cgImage.width, 16)
        let height = min(cgImage.height, 16)
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in pixels {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
