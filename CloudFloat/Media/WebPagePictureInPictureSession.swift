import AVKit
import Combine
import CoreMedia
import Foundation
import UIKit
import WebKit

/// The three explicit PiP choices exposed to the user. Automatic preserves the existing
/// HTML5-video behavior and falls back to whole-page PiP only when no page video can use
/// native PiP.
enum PiPMode: String, CaseIterable, Identifiable, Codable {
    case automatic
    case nativeVideo
    case entirePage

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "自动"
        case .nativeVideo: return "原生视频"
        case .entirePage: return "整个网页"
        }
    }

    var detail: String {
        switch self {
        case .automatic: return "优先网页视频 PiP；不支持时使用网页快照 PiP"
        case .nativeVideo: return "仅使用网页自身的 HTML5 视频 PiP"
        case .entirePage: return "将整个网页视口作为实时画面"
        }
    }
}

enum WebPagePiPSessionState: Equatable {
    case idle
    case starting
    case active
    case stopping
    case failed(String)

    var displayText: String {
        switch self {
        case .idle: return "未启动"
        case .starting: return "正在启动"
        case .active: return "网页画中画显示中"
        case .stopping: return "正在停止"
        case .failed(let message): return "失败：\(message)"
        }
    }
}

struct WebPagePiPMetrics: Equatable {
    var startedAt: Date?
    var backgroundStartedAt: Date?
    var accumulatedBackgroundDuration: TimeInterval = 0
    var lastFrameAt: Date?
    var lastHeartbeatAt: Date?
    var lastWebSocketMessageAt: Date?
    var heartbeatCount = 0
    var maximumHeartbeatGap: TimeInterval = 0
    var framesEnqueued = 0
    var framesDroppedForBackpressure = 0
    var averageFramesPerSecond: Double = 0
    var uniqueFrameSignatures = 0
    var webSocketConnections = 0
    var webSocketOpenCount = 0
    var webSocketMessageCount = 0
    var webSocketSentCount = 0
    var webSocketCloseCount = 0
    var webSocketErrorCount = 0
    var processTerminationCount = 0
    var recoveryCount = 0
    var lastRecoveryAt: Date?
    var memoryFootprintBytes: UInt64 = 0
    var peakMemoryFootprintBytes: UInt64 = 0
    var lastError: String?

    /// Actual time spent in the background during this PiP session. This deliberately does
    /// not use `startedAt`, which measures total session lifetime and would overstate the
    /// background evidence.
    var backgroundDuration: TimeInterval {
        accumulatedBackgroundDuration
            + max(0, backgroundStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    mutating func beginBackground(at date: Date) {
        guard backgroundStartedAt == nil else { return }
        backgroundStartedAt = date
    }

    mutating func endBackground(at date: Date) {
        guard let startedAt = backgroundStartedAt else { return }
        accumulatedBackgroundDuration += max(0, date.timeIntervalSince(startedAt))
        backgroundStartedAt = nil
    }

    var totalDuration: TimeInterval {
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }
}

/// Owns the sample-buffer PiP session for one browser tab. It snapshots the original
/// `WKWebView`; it never creates a second web view, reloads the page, or changes its data store.
@MainActor
final class WebPagePictureInPictureSession: NSObject, ObservableObject {
    @Published private(set) var state: WebPagePiPSessionState = .idle
    @Published private(set) var metrics = WebPagePiPMetrics()
    @Published private(set) var isPagePiPActive = false
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var lastFrameSignature: UInt64?
    @Published private(set) var schedulingPolicy: WKPreferences.InactiveSchedulingPolicy = .suspend
    @Published private(set) var frameSize = WebPiPFrameSize(width: 360, height: 640)

    let tabID: UUID
    let webView: WKWebView
    let runtimeMonitor: WebPageRuntimeMonitor

    var onStateChanged: ((WebPagePiPSessionState) -> Void)?
    var onMetricsChanged: ((WebPagePiPMetrics) -> Void)?
    var onRestoreRequested: (() -> Void)?

    private var pictureInPictureController: AVPictureInPictureController?
    private var pipeline: WebPiPFramePipeline?
    private var displayLayerHost: UIView?
    private var snapshotTimer: DispatchSourceTimer?
    private var snapshotTimerInterval: TimeInterval = 0
    private var backgroundActivity: UIBackgroundTaskIdentifier = .invalid
    private var watchdogTimer: Timer?
    private var snapshotInFlight = false
    private var snapshotStartedAt: Date?
    private var requestedMode: PiPMode = .automatic
    private var consecutiveSnapshotFailures = 0
    private var lastRecoveryAttemptAt: Date?
    private var uniqueSignatures: Set<UInt64> = []
    private var uniqueSignatureOrder: [UInt64] = []
    private static let maximumTrackedSignatures = 256
    private var isConfigured = false
    private var isAppInBackground = false
    private var memorySampleCounter = 0
    private var runtimeObserverID: UUID?
    private var startGeneration = 0
    private let now: () -> Date
    private let snapshotIntervalRange: ClosedRange<TimeInterval>
    private let freshnessTimeout: TimeInterval
    private let maximumFrameDimension: Int
    private let platformSupportProvider: () -> Bool
    private let pageAvailabilityProvider: (() -> Bool)?
    private let initialSnapshotTimeout: TimeInterval
    private let snapshotProvider:
        ((WKSnapshotConfiguration, @escaping (UIImage?, Error?) -> Void) -> Void)?
    private static let minimumFrameDimension: CGFloat = 32

    init(
        tabID: UUID,
        webView: WKWebView,
        runtimeMonitor: WebPageRuntimeMonitor,
        now: @escaping () -> Date = Date.init,
        snapshotIntervalRange: ClosedRange<TimeInterval> = 0.12...0.5,
        freshnessTimeout: TimeInterval = 2.5,
        maximumFrameDimension: Int = 720,
        initialSnapshotTimeout: TimeInterval = 4,
        pageAvailabilityProvider: (() -> Bool)? = nil,
        snapshotProvider:
            ((WKSnapshotConfiguration, @escaping (UIImage?, Error?) -> Void) -> Void)? = nil,
        platformSupportsPiP: @escaping () -> Bool = {
            AVPictureInPictureController.isPictureInPictureSupported()
        }
    ) {
        self.tabID = tabID
        self.webView = webView
        self.runtimeMonitor = runtimeMonitor
        self.now = now
        self.snapshotIntervalRange = snapshotIntervalRange
        self.freshnessTimeout = freshnessTimeout
        self.maximumFrameDimension = maximumFrameDimension
        self.initialSnapshotTimeout = initialSnapshotTimeout
        self.pageAvailabilityProvider = pageAvailabilityProvider
        self.snapshotProvider = snapshotProvider
        self.platformSupportProvider = platformSupportsPiP
        self.schedulingPolicy = webView.configuration.preferences.inactiveSchedulingPolicy
        super.init()
        self.frameSize = WebPiPFrameSize.forViewport(
            webView.bounds.size,
            maximumDimension: maximumFrameDimension,
            minimumDimension: Self.minimumFrameDimension
        )
        runtimeObserverID = runtimeMonitor.addObserver { [weak self] event in
            self?.handleRuntimeEvent(event)
        }
    }

    var isActive: Bool {
        isPagePiPActive
    }

    /// Exposed for lifecycle tests. A stopped session must not retain a display layer,
    /// sample-buffer pipeline or AVKit controller.
    var hasAllocatedResources: Bool {
        isConfigured
            || pipeline != nil
            || pictureInPictureController != nil
            || displayLayerHost != nil
    }

    /// Starts a snapshot-backed PiP session. The web view must still be attached to a window
    /// when this is called; the controller is created from a real sample-buffer display layer.
    func start(mode: PiPMode = .entirePage) async throws {
        guard !isPagePiPActive, state != .starting else { return }
        guard platformSupportProvider() else {
            let message = "当前设备不支持系统画中画"
            state = .failed(message)
            lastErrorMessage = message
            onStateChanged?(state)
            throw WebPagePiPError.platformUnsupported
        }
        guard webView.window != nil else {
            let message = "网页当前不在窗口层级中，无法启动画中画"
            state = .failed(message)
            lastErrorMessage = message
            onStateChanged?(state)
            throw WebPagePiPError.webViewDetached
        }
        let pageIsAvailable = pageAvailabilityProvider?()
            ?? (webView.url != nil && webView.url?.absoluteString != "about:blank")
        guard pageIsAvailable else {
            let message = "请先打开网页"
            state = .failed(message)
            lastErrorMessage = message
            onStateChanged?(state)
            throw WebPagePiPError.noPage
        }

        requestedMode = mode
        startGeneration &+= 1
        let generation = startGeneration
        if runtimeObserverID == nil {
            runtimeObserverID = runtimeMonitor.addObserver { [weak self] event in
                self?.handleRuntimeEvent(event)
            }
        }
        state = .starting
        lastErrorMessage = nil
        metrics = WebPagePiPMetrics(startedAt: now())
        metrics.memoryFootprintBytes = Self.currentMemoryFootprint()
        metrics.peakMemoryFootprintBytes = metrics.memoryFootprintBytes
        uniqueSignatures.removeAll()
        uniqueSignatureOrder.removeAll()
        memorySampleCounter = 0
        lastRecoveryAttemptAt = nil
        consecutiveSnapshotFailures = 0
        onStateChanged?(state)

        do {
            try configureIfNeeded()
            try pipeline?.start()
            attachDisplayLayerToWindow()
            // AVKit does not consider a sample-buffer source ready until it has received a
            // real frame. Capture one before asking the system to start PiP.
            let firstImage = try await beginSnapshot(timeout: initialSnapshotTimeout)
            try ensureStartIsCurrent(generation)
            pipeline?.enqueue(firstImage)
            updateFrameMetrics()
            try await waitForPictureInPicturePossibility(generation: generation)
            try ensureStartIsCurrent(generation)
            try await requestSystemPictureInPicture(generation: generation)
            try ensureStartIsCurrent(generation)
            isPagePiPActive = true
            state = .active
            startTimers()
            updateMetrics()
            onStateChanged?(state)
        } catch {
            // `stop()`/process termination already cleaned up and published the terminal
            // state. Do not overwrite it with a failure from the obsolete start task.
            guard generation == startGeneration else { throw error }
            cleanupAfterPiPStop()
            state = .failed(Self.describe(error))
            lastErrorMessage = Self.describe(error)
            onStateChanged?(state)
            throw error
        }
    }

    func stop() {
        guard state != .idle || isConfigured else { return }
        startGeneration &+= 1
        state = .stopping
        if let pictureInPictureController, pictureInPictureController.isPictureInPictureActive {
            pictureInPictureController.stopPictureInPicture()
        }
        cleanupAfterPiPStop()
        state = .idle
        onStateChanged?(state)
    }

    func handleAppPhase(background: Bool) {
        guard background != isAppInBackground else { return }
        isAppInBackground = background
        // Background time is only meaningful while a PiP session is starting, running or
        // stopping. Recording it for idle tabs would overstate the continuity evidence.
        guard isPagePiPActive || state == .starting || state == .stopping else { return }
        if background {
            metrics.beginBackground(at: now())
            if isPagePiPActive {
                beginBackgroundActivity()
            }
        } else {
            metrics.endBackground(at: now())
            endBackgroundActivity()
        }
        if !background, isPagePiPActive {
            // Returning to the foreground must refresh the first visible frame without
            // touching the page's navigation or session state.
            captureFrame()
        }
    }

    func handleProcessTermination() {
        // Record every observed termination. Only transition to `.failed` if a PiP session
        // was actually running or had been requested; an idle tab's termination is surfaced
        // by the browser session instead of appearing as a PiP error.
        let wasRunning = isPagePiPActive || isConfigured || state == .starting
        startGeneration &+= 1
        metrics.processTerminationCount += 1
        metrics.lastError = "WebContent 进程已终止"
        lastErrorMessage = metrics.lastError
        guard wasRunning else {
            updateMetrics()
            return
        }
        pictureInPictureController?.stopPictureInPicture()
        cleanupAfterPiPStop()
        state = .failed("WebContent 进程已终止；页面需要恢复后才能继续画中画")
        onStateChanged?(state)
        updateMetrics()
    }

    func handleNavigationStarted() {
        runtimeMonitor.reset(reason: "navigation-started")
        guard isPagePiPActive else { return }
        // A navigation is user/page driven. Keep the PiP session bound to this WebView and let
        // the snapshot watchdog show a stale state until the new document paints.
        metrics.lastError = nil
    }

    private func configureIfNeeded() throws {
        guard !isConfigured else { return }
        let size = WebPiPFrameSize.forViewport(
            webView.bounds.size,
            maximumDimension: maximumFrameDimension,
            minimumDimension: Self.minimumFrameDimension
        )
        frameSize = size
        let pipeline = try WebPiPFramePipeline(
            size: size,
            freshnessTimeout: freshnessTimeout,
            now: now
        )
        self.pipeline = pipeline
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: pipeline.displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pictureInPictureController = controller
        isConfigured = true
    }

    /// AVKit requires the sample-buffer display layer to be attached to a window. A tiny
    /// non-interactive host keeps that requirement isolated from the original WKWebView.
    private func attachDisplayLayerToWindow() {
        guard let pipeline else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else {
            return
        }
        if displayLayerHost == nil {
            let host = UIView(frame: CGRect(x: 0, y: 0, width: 16, height: 16))
            host.backgroundColor = .clear
            host.isUserInteractionEnabled = false
            host.alpha = 0.01
            host.isAccessibilityElement = false
            window.addSubview(host)
            displayLayerHost = host
        }
        guard let host = displayLayerHost else { return }
        if host.superview !== window {
            window.addSubview(host)
        }
        pipeline.displayLayer.frame = host.bounds
        if pipeline.displayLayer.superlayer !== host.layer {
            host.layer.addSublayer(pipeline.displayLayer)
        }
    }

    private func detachDisplayLayer() {
        pipeline?.displayLayer.removeFromSuperlayer()
        displayLayerHost?.removeFromSuperview()
        displayLayerHost = nil
    }

    /// Single teardown path for every stop reason. It must be idempotent because AVKit can
    /// deliver `didStop` after `stop()` and because WebContent termination can race with a
    /// user-initiated stop.
    private func cleanupAfterPiPStop() {
        // A PiP session can be stopped while the app is backgrounded. Close the interval here
        // so metrics cannot keep accruing background time after the session has ended.
        if metrics.backgroundStartedAt != nil {
            metrics.endBackground(at: now())
        }
        endBackgroundActivity()
        stopTimers()
        runtimeMonitor.removeObserver(runtimeObserverID)
        runtimeObserverID = nil
        pipeline?.stop()
        detachDisplayLayer()
        pictureInPictureController = nil
        pipeline = nil
        isConfigured = false
        isPagePiPActive = false
        isPictureInPictureActive = false
    }

    private func ensureStartIsCurrent(_ generation: Int) throws {
        guard generation == startGeneration else {
            throw WebPagePiPError.startCancelled
        }
    }

    private func waitForPictureInPicturePossibility(generation: Int) async throws {
        guard let pictureInPictureController else {
            throw WebPagePiPError.controllerUnavailable
        }
        let deadline = now().addingTimeInterval(4)
        while now() < deadline {
            try ensureStartIsCurrent(generation)
            if pictureInPictureController.isPictureInPicturePossible {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw WebPagePiPError.notPossible
    }

    private func requestSystemPictureInPicture(generation: Int) async throws {
        guard let pictureInPictureController else {
            throw WebPagePiPError.controllerUnavailable
        }
        guard pictureInPictureController.isPictureInPicturePossible else {
            throw WebPagePiPError.notPossible
        }
        if pictureInPictureController.isPictureInPictureActive {
            isPictureInPictureActive = true
            return
        }
        pictureInPictureController.startPictureInPicture()
        // `startPictureInPicture` is asynchronous and reports through the delegate. Wait for
        // either a real active state or a short failure window instead of claiming success.
        let deadline = now().addingTimeInterval(4)
        while now() < deadline {
            try ensureStartIsCurrent(generation)
            if pictureInPictureController.isPictureInPictureActive {
                isPictureInPictureActive = true
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if pictureInPictureController.isPictureInPictureActive {
            isPictureInPictureActive = true
            return
        }
        throw WebPagePiPError.startTimedOut
    }

    private func startTimers() {
        stopTimers()
        installSnapshotTimer(interval: snapshotIntervalRange.lowerBound)

        let watchdog = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkFreshness()
            }
        }
        watchdog.tolerance = 0.2
        RunLoop.main.add(watchdog, forMode: .common)
        watchdogTimer = watchdog
    }

    private func installSnapshotTimer(interval: TimeInterval) {
        snapshotTimer?.cancel()
        // A main-run-loop Timer stops firing once UIKit suspends the app. A dispatch timer on
        // a dedicated queue is used so snapshot capture does not depend on the main run loop
        // being scheduled. This does not grant background execution by itself; while PiP is
        // active the session additionally requests the normal finite UIBackgroundTask window.
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.misswell.Ariuno.webpip.snapshot", qos: .userInitiated)
        )
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(40)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.captureFrame()
            }
        }
        timer.resume()
        snapshotTimer = timer
        snapshotTimerInterval = interval
    }

    private func stopTimers() {
        snapshotTimer?.cancel()
        snapshotTimer = nil
        snapshotTimerInterval = 0
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        snapshotInFlight = false
        snapshotStartedAt = nil
    }

    /// Requests the standard, system-granted background execution window while PiP is
    /// visible. It is renewed on foreground return and on expiry; it never manufactures a
    /// second web view or plays audio. If iOS does not grant or renew it, snapshots stop and
    /// the freshness watchdog reports the truth instead of pretending the page is alive.
    private func beginBackgroundActivity() {
        guard backgroundActivity == .invalid else { return }
        backgroundActivity = UIApplication.shared.beginBackgroundTask(
            withName: "WebPiPSnapshotCapture"
        ) { [weak self] in
            Task { @MainActor in
                self?.endBackgroundActivity()
            }
        }
    }

    private func endBackgroundActivity() {
        guard backgroundActivity != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundActivity)
        backgroundActivity = .invalid
    }

    /// Reserves the in-flight flag synchronously before starting the async snapshot. Without
    /// this, several timer ticks can pass before the first `Task` begins and issue concurrent
    /// `takeSnapshot` calls against the same web view.
    private func beginSnapshot(timeout: TimeInterval? = nil) async throws -> UIImage {
        guard !snapshotInFlight else {
            throw WebPagePiPError.snapshotBusy
        }
        snapshotInFlight = true
        snapshotStartedAt = now()
        do {
            let image = try await performSnapshot(timeout: timeout)
            snapshotInFlight = false
            snapshotStartedAt = nil
            return image
        } catch {
            snapshotInFlight = false
            snapshotStartedAt = nil
            throw error
        }
    }

    /// Internal so tests can exercise the timeout/continuation gate without a real WebKit
    /// callback that never arrives.
    func performSnapshot(timeout: TimeInterval? = nil) async throws -> UIImage {
        let configuration = WKSnapshotConfiguration()
        // `takeSnapshot` expects the rect in the web view's own coordinate space. The web
        // view bounds are the visible viewport; scrollView.bounds.origin is the content
        // offset and would capture the wrong region on a scrolled page.
        configuration.rect = CGRect(origin: .zero, size: webView.bounds.size)
        configuration.snapshotWidth = NSNumber(value: frameSize.width)
        // In the foreground this waits for the latest WebKit paint, avoiding a cached render
        // for a continuously repainting canvas or game. Once the app is backgrounded there is
        // no guaranteed next screen update to wait for, so capture the current committed
        // surface instead of letting the snapshot stall behind an update that never arrives.
        configuration.afterScreenUpdates = !isAppInBackground
        return try await withCheckedThrowingContinuation { continuation in
            let gate = SnapshotResultGate()
            let completion: @Sendable (UIImage?, Error?) -> Void = { image, error in
                guard gate.tryResume() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: WebPagePiPError.emptySnapshot)
                }
            }
            if let timeout {
                // A suspended WebContent process can never invoke the snapshot callback.
                // Without this guard, `start()` would await forever and never clean up.
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    guard gate.tryResume() else { return }
                    continuation.resume(throwing: WebPagePiPError.snapshotTimedOut)
                }
            }
            if let snapshotProvider {
                snapshotProvider(configuration) { image, error in
                    completion(image, error)
                }
            } else {
                webView.takeSnapshot(with: configuration, completionHandler: completion)
            }
        }
    }

    private func captureFrame() {
        guard isPagePiPActive, !snapshotInFlight else { return }
        guard let pipeline else { return }
        // Reserve synchronously so a second timer tick cannot slip in before the task starts.
        // Do not skip capture when the renderer is briefly not ready: the pipeline keeps only
        // the newest pending frame, so skipping here would freeze PiP on an older image.
        snapshotInFlight = true
        snapshotStartedAt = now()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let image = try await self.performSnapshot()
                self.snapshotInFlight = false
                self.snapshotStartedAt = nil
                guard self.isPagePiPActive else { return }
                self.consecutiveSnapshotFailures = 0
                pipeline.enqueue(image)
                self.updateFrameMetrics()
                self.adaptFrameRate()
            } catch {
                self.snapshotInFlight = false
                self.snapshotStartedAt = nil
                guard self.isPagePiPActive else { return }
                self.consecutiveSnapshotFailures += 1
                self.metrics.lastError = "截图失败：\(error.localizedDescription)"
                if self.consecutiveSnapshotFailures >= 3 {
                    self.metrics.lastError = "连续截图失败；网页可能已被系统挂起或进程终止"
                }
                self.updateMetrics()
            }
        }
    }

    private func updateFrameMetrics() {
        guard let pipeline else { return }
        metrics.framesEnqueued = pipeline.framesEnqueued
        metrics.framesDroppedForBackpressure = pipeline.framesDroppedForBackpressure
        metrics.averageFramesPerSecond = pipeline.averageFramesPerSecond
        metrics.lastFrameAt = pipeline.lastFrameAt
        lastFrameSignature = pipeline.lastFramePixelSignature
        if let signature = pipeline.lastFramePixelSignature,
           uniqueSignatures.insert(signature).inserted {
            uniqueSignatureOrder.append(signature)
            // Keep a rolling window so a long-running session cannot grow without bound.
            if uniqueSignatureOrder.count > Self.maximumTrackedSignatures {
                let evicted = uniqueSignatureOrder.removeFirst()
                uniqueSignatures.remove(evicted)
            }
            metrics.uniqueFrameSignatures = uniqueSignatureOrder.count
        }
        metrics.lastError = pipeline.lastError
        updateMetrics()
    }

    private func adaptFrameRate() {
        let targetFPS = metrics.averageFramesPerSecond
        let desired: TimeInterval
        if targetFPS > 6 {
            desired = max(snapshotIntervalRange.lowerBound, 1.0 / 10.0)
        } else if targetFPS > 2 {
            desired = 0.2
        } else {
            desired = snapshotIntervalRange.upperBound
        }
        guard snapshotTimer != nil,
              abs(snapshotTimerInterval - desired) > 0.03 else { return }
        installSnapshotTimer(interval: desired)
    }

    private func checkFreshness() {
        guard isPagePiPActive else { return }
        pipeline?.checkFreshness()
        runtimeMonitor.checkFreshness()
        recoverStuckSnapshotIfNeeded()
        let current = now()
        let staleFor: TimeInterval? = metrics.lastFrameAt.map { current.timeIntervalSince($0) }
        if let staleFor, staleFor > freshnessTimeout {
            metrics.lastError = "画面已超过 \(Int(freshnessTimeout)) 秒未更新"
            attemptRecovery(reason: "画面 \(Int(staleFor)) 秒未更新")
        } else if metrics.lastFrameAt == nil,
                  let startedAt = metrics.startedAt,
                  current.timeIntervalSince(startedAt) > freshnessTimeout {
            metrics.lastError = "尚未收到可显示的画面"
            attemptRecovery(reason: "启动后 \(Int(freshnessTimeout)) 秒仍无画面")
        }
        updateMetrics()
    }

    /// `takeSnapshot` can silently never call back while WebContent is suspended. Without a
    /// timeout the in-flight flag would block every later capture, so the session would look
    /// alive while showing one frozen frame. Releasing the reservation lets the next tick try
    /// again; it never reloads or navigates the page.
    private func recoverStuckSnapshotIfNeeded() {
        guard snapshotInFlight, let snapshotStartedAt else { return }
        let elapsed = now().timeIntervalSince(snapshotStartedAt)
        guard elapsed > max(3, freshnessTimeout) else { return }
        snapshotInFlight = false
        self.snapshotStartedAt = nil
        consecutiveSnapshotFailures += 1
        metrics.lastError = "网页截图 \(Int(elapsed)) 秒未返回"
    }

    /// Reuses the existing display layer and controller. Recovery is rate-limited so a page
    /// that is genuinely suspended cannot turn the watchdog into a busy loop.
    private func attemptRecovery(reason: String) {
        let current = now()
        if let lastRecoveryAttemptAt,
           current.timeIntervalSince(lastRecoveryAttemptAt) < 5 {
            return
        }
        guard let pipeline else { return }
        lastRecoveryAttemptAt = current
        pipeline.recover()
        metrics.recoveryCount += 1
        metrics.lastRecoveryAt = current
        metrics.lastError = reason
    }

    private func handleRuntimeEvent(_ event: WebPageRuntimeEvent) {
        switch event {
        case .snapshot(let snapshot):
            // Only real top-frame ticks update heartbeat freshness. The same probe also sends
            // WebSocket/visibility/title messages, which must not mask a suspended timer.
            metrics.lastHeartbeatAt = runtimeMonitor.lastHeartbeatAt
            metrics.heartbeatCount = max(metrics.heartbeatCount, snapshot.heartbeatCount)
            metrics.maximumHeartbeatGap = max(
                metrics.maximumHeartbeatGap,
                runtimeMonitor.maximumHeartbeatGap
            )
            updateMetrics()
        case .webSocketChanged(let aggregate):
            metrics.webSocketConnections = aggregate.webSocketConnections
            metrics.webSocketOpenCount = aggregate.webSocketOpenCount
            metrics.webSocketMessageCount = aggregate.webSocketMessageCount
            metrics.webSocketSentCount = aggregate.webSocketSentCount
            metrics.webSocketCloseCount = aggregate.webSocketCloseCount
            metrics.webSocketErrorCount = aggregate.webSocketErrorCount
            if aggregate.webSocketMessageCount > 0 {
                metrics.lastWebSocketMessageAt = now()
            }
            updateMetrics()
        case .heartbeatStale(let age):
            metrics.lastError = "页面心跳已 \(Int(age)) 秒未更新"
            updateMetrics()
        case .networkChanged(let online):
            if !online {
                metrics.lastError = "页面报告网络离线"
            }
            updateMetrics()
        case .processTerminated:
            handleProcessTermination()
        }
    }

    private func updateMetrics() {
        memorySampleCounter += 1
        if memorySampleCounter == 1 || memorySampleCounter % 10 == 0 {
            let footprint = Self.currentMemoryFootprint()
            metrics.memoryFootprintBytes = footprint
            metrics.peakMemoryFootprintBytes = max(
                metrics.peakMemoryFootprintBytes,
                footprint
            )
        }
        onMetricsChanged?(metrics)
    }

    private static func currentMemoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? WebPagePiPError {
            return error.localizedDescription
        }
        return error.localizedDescription
    }
}

enum WebPagePiPError: LocalizedError, Equatable {
    case platformUnsupported
    case noPage
    case webViewDetached
    case controllerUnavailable
    case notPossible
    case startTimedOut
    case snapshotBusy
    case emptySnapshot
    case snapshotTimedOut
    case startCancelled

    var errorDescription: String? {
        switch self {
        case .platformUnsupported: return "当前设备不支持系统画中画"
        case .noPage: return "请先打开网页"
        case .webViewDetached: return "网页当前不在窗口层级中"
        case .controllerUnavailable: return "无法创建系统画中画控制器"
        case .notPossible: return "系统当前不允许画中画（请保持网页在前台并稍后重试）"
        case .startTimedOut: return "画中画启动超时"
        case .snapshotBusy: return "网页截图仍在进行"
        case .emptySnapshot: return "网页截图为空"
        case .snapshotTimedOut: return "网页截图超时；页面可能已被系统挂起"
        case .startCancelled: return "画中画启动已取消"
        }
    }
}

/// Resumes a checked continuation exactly once when either WebKit's callback or the timeout
/// fires first. The losing path becomes a no-op.
private final class SnapshotResultGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasResumed = false

    func tryResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return false }
        hasResumed = true
        return true
    }
}

extension WebPagePictureInPictureSession: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            guard let self,
                  let controller = self.pictureInPictureController,
                  controller === pictureInPictureController
            else { return }
            self.isPictureInPictureActive = true
            self.isPagePiPActive = true
            // AVKit may pause the display layer's timebase when the system window appears.
            // Restore the host-clock timebase so subsequent samples keep advancing.
            self.pipeline?.synchronizeTimebase(reanchor: true)
            guard self.state == .starting else { return }
            self.state = .active
            self.onStateChanged?(.active)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // A stale callback from a previous controller must not tear down a newer session.
            guard let controller = self.pictureInPictureController,
                  controller === pictureInPictureController
            else { return }
            // A failure already produced a terminal state; do not downgrade it to idle.
            if case .failed = self.state { return }
            self.cleanupAfterPiPStop()
            self.state = .idle
            self.onStateChanged?(.idle)
            self.updateMetrics()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let controller = self.pictureInPictureController,
                  controller === pictureInPictureController
            else { return }
            self.cleanupAfterPiPStop()
            self.lastErrorMessage = error.localizedDescription
            self.state = .failed(error.localizedDescription)
            self.onStateChanged?(self.state)
            self.updateMetrics()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
        completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self,
                  let controller = self.pictureInPictureController,
                  controller === pictureInPictureController
            else {
                completionHandler(false)
                return
            }
            self.onRestoreRequested?()
            completionHandler(true)
        }
    }
}

extension WebPagePictureInPictureSession: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        // A page snapshot has no audio track of its own. Never use AVKit's background-audio
        // affordance as a keep-alive mechanism.
        true
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // A webpage is a live surface. Pausing it would stop new snapshots while the original
        // WebView could continue executing; report playing and keep sampling.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pictureInPictureController?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // Snapshot dimensions are capped; the display layer scales to the system window.
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        // Live page content has no seekable timeline.
        completionHandler()
    }
}
