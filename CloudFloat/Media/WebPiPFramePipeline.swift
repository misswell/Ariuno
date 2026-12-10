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
    private(set) var latestPresentationTimeSeconds: Double = 0

    let displayLayer = AVSampleBufferDisplayLayer()
    private let converter: WebPiPFrameConverter
    private let now: () -> Date
    private let hostTime: () -> CMTime
    private let freshnessTimeout: TimeInterval
    private let readinessProvider: (() -> Bool)?
    private var startedAt: Date?
    private var recentFrameTimes: [Date] = []
    private var lastDroppedAt: Date?
    private var isRenderingFrames = false
    private var timebase: CMTimebase?
    private let rendererQueue = DispatchQueue(
        label: "com.misswell.Ariuno.webpip.renderer",
        qos: .userInitiated
    )
    /// Only the newest snapshot matters for a live page. Holding one pending image avoids
    /// building a backlog when the renderer is briefly busy and guarantees that the next
    /// frame the renderer asks for is the freshest one, not an old queued snapshot.
    private var pendingImage: UIImage?
    /// A sample that was handed to the renderer but not yet accepted is retained. The renderer
    /// can refuse an enqueue even after reporting ready; losing that sample would leave the
    /// next timer tick to replace a still-displayed old frame.
    private var pendingSampleBuffer: CMSampleBuffer?
    private var pendingSampleCaptureTime: Date?
    private var pendingSampleSignature: UInt64?
    private var isRequestingMediaData = false
    /// A flush briefly leaves the renderer reporting `isReadyForMoreMediaData == false` even
    /// though it will accept the next frame. Recovery therefore permits exactly one enqueue to
    /// bypass the backpressure guard; normal throttling resumes immediately afterwards.
    private var allowsOneFrameAfterRecovery = false

    init(
        size: WebPiPFrameSize,
        freshnessTimeout: TimeInterval = 2.0,
        now: @escaping () -> Date = Date.init,
        hostTime: @escaping () -> CMTime = {
            CMClockGetTime(CMClockGetHostTimeClock())
        },
        readinessProvider: (() -> Bool)? = nil
    ) throws {
        self.converter = try WebPiPFrameConverter(size: size)
        self.freshnessTimeout = freshnessTimeout
        self.now = now
        self.hostTime = hostTime
        self.readinessProvider = readinessProvider
        super.init()
        configureLayer()
    }

    var frameSize: WebPiPFrameSize { converter.frameSize }
    /// Test-visible evidence that a frame is waiting for renderer readiness rather than
    /// having been silently discarded.
    var pendingFrameCount: Int {
        pendingImage == nil && pendingSampleBuffer == nil ? 0 : 1
    }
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

    /// Starts accepting live snapshot frames.
    ///
    /// Sample-buffer PiP needs a running control timebase. Without one AVKit can keep the
    /// inline layer updating while the detached PiP renderer stops replacing its first
    /// image. The timebase is anchored to the host clock, which is also the clock used for
    /// every snapshot's PTS.
    func start() throws {
        guard !isRenderingFrames else { return }
        try installHostClockTimebase()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        startedAt = now()
        framesEnqueued = 0
        framesDroppedForBackpressure = 0
        recentFrameTimes.removeAll()
        pendingImage = nil
        pendingSampleBuffer = nil
        lastError = nil
        isRenderingFrames = true
        state = .starting
        startRequestingMediaData()
    }

    /// Re-arms the display layer when the system PiP window starts. AVKit can pause or replace
    /// the layer timebase while transitioning presentations; restarting the same host-clock
    /// timebase keeps later samples displayable without invalidating the content source.
    func synchronizeTimebase(reanchor: Bool = false) {
        guard isRenderingFrames else { return }
        guard let timebase else { return }
        displayLayer.controlTimebase = timebase
        if reanchor || CMTimebaseGetRate(timebase) == 0 {
            let hostNow = hostTime()
            if reanchor || CMTimebaseGetTime(timebase) < hostNow {
                CMTimebaseSetTime(timebase, time: hostNow)
            }
            CMTimebaseSetRate(timebase, rate: 1.0)
        }
    }

    func enqueue(_ image: UIImage) {
        guard isRenderingFrames else { return }
        guard startedAt != nil else { return }

        // Snapshot callbacks can arrive faster than the renderer drains. Replace the pending
        // frame instead of rejecting every new snapshot; otherwise a renderer that reports
        // "not ready" once would freeze PiP on the first frame forever.
        let replacedPendingFrame = pendingImage != nil || pendingSampleBuffer != nil
        if replacedPendingFrame {
            framesDroppedForBackpressure += 1
            lastDroppedAt = self.now()
        }
        pendingImage = image
        pendingSampleBuffer = nil
        pendingSampleCaptureTime = nil
        pendingSampleSignature = nil
        if isReadyForMoreMediaData || allowsOneFrameAfterRecovery {
            drainPendingFrameIfPossible()
        }
    }

    /// Called by `requestMediaDataWhenReady`. The renderer invokes it when it can accept
    /// another sample; taking the newest pending image here keeps the displayed frame fresh.
    private func drainPendingFrameIfPossible() {
        guard isRenderingFrames, pendingImage != nil || pendingSampleBuffer != nil else { return }
        guard isReadyForMoreMediaData || allowsOneFrameAfterRecovery else { return }
        do {
            let buffer: CMSampleBuffer
            if let pendingSampleBuffer {
                buffer = pendingSampleBuffer
            } else if let image = pendingImage {
                buffer = try converter.makeSampleBuffer(
                    from: image,
                    presentationTime: hostTime(),
                    duration: CMTime(value: 1, timescale: 30)
                )
                pendingImage = nil
                pendingSampleBuffer = buffer
                pendingSampleCaptureTime = self.now()
                pendingSampleSignature = Self.pixelSignature(of: image)
            } else {
                return
            }
            resetRendererIfNeeded()
            synchronizeTimebase()
            displayLayer.sampleBufferRenderer.enqueue(buffer)
            if let error = displayLayer.sampleBufferRenderer.error {
                throw WebPiPFramePipelineError.rendererFailed(error.localizedDescription)
            }
            let captureTime = pendingSampleCaptureTime ?? now()
            pendingSampleBuffer = nil
            pendingSampleCaptureTime = nil
            allowsOneFrameAfterRecovery = false
            framesEnqueued += 1
            lastFrameAt = captureTime
            lastFramePixelSignature = pendingSampleSignature
            pendingSampleSignature = nil
            latestPresentationTimeSeconds = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            recentFrameTimes.append(captureTime)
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

    /// The renderer keeps this request for the lifetime of the session and invokes the block
    /// whenever it can accept more media. The block never blocks waiting for a snapshot; it
    /// only hands over the newest pending frame, so page capture and video rendering stay
    /// independent.
    private func startRequestingMediaData() {
        guard !isRequestingMediaData else { return }
        isRequestingMediaData = true
        displayLayer.sampleBufferRenderer.requestMediaDataWhenReady(
            on: rendererQueue
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard self.isRenderingFrames else { return }
                self.drainPendingFrameIfPossible()
            }
        }
    }

    /// Stops accepting frames and removes the last image. A fresh pipeline is required after
    /// a WebContent termination because old frames are not evidence of a live page.
    func stop() {
        isRenderingFrames = false
        allowsOneFrameAfterRecovery = false
        pendingImage = nil
        pendingSampleBuffer = nil
        pendingSampleCaptureTime = nil
        pendingSampleSignature = nil
        isRequestingMediaData = false
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        displayLayer.controlTimebase = nil
        timebase = nil
        state = .idle
    }

    /// A decoder reset or a failed renderer refuses new samples until it is flushed. Flushing
    /// keeps the same display layer and PiP content source alive while restoring enqueueing.
    private func resetRendererIfNeeded() {
        let renderer = displayLayer.sampleBufferRenderer
        guard renderer.status == .failed || renderer.requiresFlushToResumeDecoding else { return }
        renderer.flush(removingDisplayedImage: false, completionHandler: nil)
    }

    /// Recovers a stalled renderer in place. Replacing the display layer would invalidate the
    /// `AVPictureInPictureController.ContentSource`, so this flushes the existing layer and
    /// restarts its timebase instead. It never touches the page, its navigation or WebView.
    func recover() {
        guard isRenderingFrames else { return }
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        recentFrameTimes.removeAll()
        lastFrameAt = nil
        lastFramePixelSignature = nil
        pendingImage = nil
        pendingSampleBuffer = nil
        pendingSampleCaptureTime = nil
        pendingSampleSignature = nil
        lastError = nil
        allowsOneFrameAfterRecovery = true
        state = .starting
        if let timebase {
            CMTimebaseSetTime(timebase, time: hostTime())
            CMTimebaseSetRate(timebase, rate: 1.0)
        }
        synchronizeTimebase(reanchor: true)
        startRequestingMediaData()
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

    private func installHostClockTimebase() throws {
        var createdTimebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &createdTimebase
        )
        guard status == noErr, let createdTimebase else {
            throw WebPiPFramePipelineError.rendererFailed("无法创建画中画时间基")
        }
        timebase = createdTimebase
        displayLayer.controlTimebase = createdTimebase
        // A newly-created timebase starts at zero. Samples are stamped with host-clock time,
        // so the timebase must be moved to the same epoch before it is allowed to run.
        CMTimebaseSetTime(createdTimebase, time: hostTime())
        CMTimebaseSetRate(createdTimebase, rate: 1.0)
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
