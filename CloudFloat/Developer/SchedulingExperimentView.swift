import AVKit
import SwiftUI
import WebKit

/// Debug-only A/B runner for `WKPreferences.inactiveSchedulingPolicy`.
///
/// The question this answers is narrow and measurable: does the WebView's JavaScript keep
/// ticking while the app is in the background, and does the choice of policy change that?
/// It runs the real cloud-session lab page in a real `WKWebView`, records the heartbeat gap
/// observed by the native monitor, and optionally runs whole-page PiP so the two variables
/// can be separated. Nothing here fabricates a heartbeat, and a run with no ticks is
/// reported as such.
@MainActor
final class SchedulingExperimentModel: ObservableObject {
    struct Run: Identifiable, Equatable, Encodable {
        let id = UUID()
        let policy: FeatureFlags.InactiveSchedulingExperiment
        let usesPagePiP: Bool
        let startedAt: Date
        var endedAt: Date?
        var backgroundSeconds: TimeInterval = 0
        var ticksAtStart = 0
        var ticksAtEnd = 0
        var maxGap: TimeInterval = 0
        var framesAtStart = 0
        var framesAtEnd = 0
        var webSocketMessages = 0
        var memoryMB: UInt64 = 0
        var pipStarted = false
        var pipError: String?
        var pipStateAtEnd: WebPagePiPSessionState = .idle

        var tickDelta: Int { max(0, ticksAtEnd - ticksAtStart) }
        var frameDelta: Int { max(0, framesAtEnd - framesAtStart) }
        var observedTickRate: Double {
            guard backgroundSeconds > 0 else { return 0 }
            return Double(tickDelta) / backgroundSeconds
        }
        var conclusion: String {
            if backgroundSeconds < 5 { return "样本过短" }
            if tickDelta == 0 {
                return "后台 \(Int(backgroundSeconds)) 秒内无 JS 心跳"
            }
            if observedTickRate >= 0.7 { return "后台 JS 持续执行" }
            return "后台 JS 被节流（约 \(String(format: "%.2f", observedTickRate)) 次/秒）"
        }
        var pipSummary: String {
            guard usesPagePiP else { return "未启用网页 PiP" }
            if pipStarted { return "网页 PiP 已启动" }
            return "网页 PiP 未启动" + (pipError.map { "：\($0)" } ?? "")
        }

        private enum CodingKeys: String, CodingKey {
            case policy
            case usesPagePiP
            case startedAt
            case endedAt
            case backgroundSeconds
            case ticksAtStart
            case ticksAtEnd
            case tickDelta
            case maxGap
            case framesAtStart
            case framesAtEnd
            case frameDelta
            case webSocketMessages
            case memoryMB
            case pipStarted
            case pipError
            case pipStateAtEnd
            case conclusion
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(policy.rawValue, forKey: .policy)
            try container.encode(usesPagePiP, forKey: .usesPagePiP)
            try container.encode(startedAt, forKey: .startedAt)
            try container.encodeIfPresent(endedAt, forKey: .endedAt)
            try container.encode(backgroundSeconds, forKey: .backgroundSeconds)
            try container.encode(ticksAtStart, forKey: .ticksAtStart)
            try container.encode(ticksAtEnd, forKey: .ticksAtEnd)
            try container.encode(tickDelta, forKey: .tickDelta)
            try container.encode(maxGap, forKey: .maxGap)
            try container.encode(framesAtStart, forKey: .framesAtStart)
            try container.encode(framesAtEnd, forKey: .framesAtEnd)
            try container.encode(frameDelta, forKey: .frameDelta)
            try container.encode(webSocketMessages, forKey: .webSocketMessages)
            try container.encode(memoryMB, forKey: .memoryMB)
            try container.encode(pipStarted, forKey: .pipStarted)
            try container.encodeIfPresent(pipError, forKey: .pipError)
            try container.encode(pipStateAtEnd.displayText, forKey: .pipStateAtEnd)
            try container.encode(conclusion, forKey: .conclusion)
        }
    }

    @Published private(set) var runs: [Run] = []
    @Published private(set) var isRunning = false
    @Published private(set) var status = "待开始"
    /// Set only after the PiP session has started and the experiment is ready to background.
    /// UI automation waits on this instead of matching free-form Chinese status text.
    @Published private(set) var backgroundHint = false
    @Published private(set) var liveTicks = 0
    @Published private(set) var liveHeartbeatGap: TimeInterval = 0
    @Published private(set) var liveFrames = 0
    @Published private(set) var pagePiPStateText = WebPagePiPSessionState.idle.displayText
    @Published private(set) var pagePiPErrorText: String?
    @Published private(set) var serverStatus = "未启动"
    @Published var errorMessage: String?

    @Published private(set) var webView: WKWebView
    @Published private(set) var runtimeMonitor: WebPageRuntimeMonitor
    private var pagePiPSession: WebPagePictureInPictureSession?
    private var server: LocalHTTPServer?
    private var pageURL: URL?
    private var activeRun: Run?
    private var startedAt: Date?
    private var currentScenePhase: ScenePhase = .active
    private var phase: Phase = .idle

    private enum Phase {
        case idle
        case foregroundWarmup
        case background
    }

    init() {
        let (webView, monitor) = Self.makeExperimentWebView(policy: .suspend)
        self.webView = webView
        self.runtimeMonitor = monitor
        bindMonitor()
    }

    /// `WKPreferences.inactiveSchedulingPolicy` takes effect when the web process is created.
    /// Whether a late mutation reaches an already-running process is not documented, so each
    /// A/B run gets a fresh configuration *and* web view instead of mutating the old one.
    private static func makeExperimentWebView(
        policy: FeatureFlags.InactiveSchedulingExperiment
    ) -> (WKWebView, WebPageRuntimeMonitor) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.inactiveSchedulingPolicy = policy.preferenceValue
        configuration.userContentController.addUserScript(
            WebPageRuntimeMonitor.makeUserScript()
        )
        let monitor = WebPageRuntimeMonitor(configuration: configuration)
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 700),
            configuration: configuration
        )
        monitor.attach(webView: webView)
        return (webView, monitor)
    }

    private func bindMonitor() {
        runtimeMonitor.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .snapshot(let snapshot):
                self.liveTicks = max(self.liveTicks, snapshot.heartbeatCount)
                self.liveHeartbeatGap = self.runtimeMonitor.maximumHeartbeatGap
                self.tickRunIfNeeded()
            case .heartbeatStale(let age):
                self.status = "心跳已 \(Int(age)) 秒未更新"
            case .networkChanged(let online):
                self.status = online ? "页面在线" : "页面离线"
            case .webSocketChanged, .processTerminated:
                break
            }
        }
    }

    /// The policy a web view actually received, read back from its own configuration copy.
    var activePolicyName: String {
        FeatureFlags.InactiveSchedulingExperiment.name(
            for: webView.configuration.preferences.inactiveSchedulingPolicy
        )
    }

    var isPagePiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func prepare() async {
        guard server == nil else { return }
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            errorMessage = LocalHTTPServer.ServerError.testPagesMissing.localizedDescription
            return
        }
        do {
            let server = LocalHTTPServer(rootDirectory: directory)
            let port = try await server.start()
            self.server = server
            serverStatus = "127.0.0.1:\(port)"
            guard let base = URL(string: "http://127.0.0.1:\(port)/") else {
                throw LocalHTTPServer.ServerError.failedToStart("无效端口")
            }
            pageURL = URLComponents(
                url: base.appendingPathComponent(TestLabPage.cloudSessionLab.filename),
                resolvingAgainstBaseURL: false
            ).map { components in
                var components = components
                components.queryItems = [
                    URLQueryItem(name: "queue", value: "3"),
                    URLQueryItem(name: "ws", value: "/runtime")
                ]
                return components.url
            } ?? base
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func shutdown() {
        teardownSession()
        runtimeMonitor.shutdown()
        webView.stopLoading()
        server?.stop()
        server = nil
    }

    private func teardownSession() {
        pagePiPSession?.stop()
        pagePiPSession = nil
    }

    func start(
        policy: FeatureFlags.InactiveSchedulingExperiment,
        usesPagePiP: Bool,
        warmupSeconds: Double
    ) async {
        guard !isRunning else { return }
        await prepare()
        guard let pageURL else { return }

        teardownSession()
        runtimeMonitor.shutdown()
        webView.stopLoading()
        let (freshWebView, freshMonitor) = Self.makeExperimentWebView(policy: policy)
        webView = freshWebView
        runtimeMonitor = freshMonitor
        bindMonitor()

        isRunning = true
        status = "前台预热 \(Int(warmupSeconds)) 秒"
        backgroundHint = false
        liveTicks = 0
        liveFrames = 0
        runtimeMonitor.reset(reason: "experiment-start")
        webView.load(URLRequest(url: pageURL, cachePolicy: .reloadIgnoringLocalCacheData))

        var run = Run(
            policy: policy,
            usesPagePiP: usesPagePiP,
            startedAt: Date()
        )
        activeRun = run
        phase = .foregroundWarmup
        try? await Task.sleep(nanoseconds: UInt64(warmupSeconds * 1_000_000_000))

        if usesPagePiP {
            let session = WebPagePictureInPictureSession(
                tabID: UUID(),
                webView: webView,
                runtimeMonitor: runtimeMonitor
            )
            session.onMetricsChanged = { [weak self] metrics in
                self?.liveFrames = metrics.framesEnqueued
            }
            session.onStateChanged = { [weak self] state in
                self?.pagePiPStateText = state.displayText
            }
            pagePiPSession = session
            do {
                try await session.start(mode: .entirePage)
                run.pipStarted = true
            } catch {
                run.pipError = error.localizedDescription
                pagePiPErrorText = error.localizedDescription
            }
        }

        run.ticksAtStart = liveTicks
        run.framesAtStart = pagePiPSession?.metrics.framesEnqueued ?? 0
        activeRun = run
        phase = .background
        // A failed page-PiP start is not a background-ready experiment. Without a live system
        // PiP window iOS may suspend the app immediately, so only report readiness when the
        // run either deliberately omits PiP or the system actually started it.
        backgroundHint = !usesPagePiP || run.pipStarted
        if currentScenePhase == .background {
            // The tester backgrounded the app during warmup. Background time starts now, not
            // at the beginning of the warmup.
            startedAt = Date()
            status = "后台计时中；返回 App 结束本轮"
        } else {
            status = "进入后台：请按 Home 键或锁屏，保持 \(Int(Self.backgroundDuration)) 秒后回到 App"
        }
    }

    /// Called by the view when the scene phase changes. Background time is measured from the
    /// native scene transition, not from the page's own clock.
    func scenePhaseChanged(_ phase: ScenePhase) {
        currentScenePhase = phase
        switch phase {
        case .background where self.phase == .background:
            startedAt = Date()
        case .active where self.phase == .background:
            finishRunIfNeeded()
        default:
            break
        }
    }

    static let backgroundDuration: TimeInterval = 60

    private func finishRunIfNeeded() {
        guard var run = activeRun else { return }
        let backgroundEndedAt = Date()
        run.endedAt = backgroundEndedAt
        // Without a real background transition there is no background evidence, so report a
        // zero sample rather than counting foreground warmup time.
        run.backgroundSeconds = startedAt.map {
            max(0, backgroundEndedAt.timeIntervalSince($0))
        } ?? 0
        // Read the monitor directly: the last heartbeat may have arrived without a SwiftUI
        // render, and a suspended page will not produce another event after foregrounding.
        run.ticksAtEnd = max(liveTicks, runtimeMonitor.heartbeatCount)
        run.maxGap = runtimeMonitor.maximumHeartbeatGap
        run.framesAtEnd = pagePiPSession?.metrics.framesEnqueued ?? run.framesAtStart
        run.webSocketMessages = max(
            pagePiPSession?.metrics.webSocketMessageCount ?? 0,
            runtimeMonitor.aggregate.webSocketMessageCount
        )
        run.memoryMB = (pagePiPSession?.metrics.peakMemoryFootprintBytes ?? 0) / 1_048_576
        run.pipStateAtEnd = pagePiPSession?.state ?? .idle
        runs.append(run)
        activeRun = nil
        phase = .idle
        isRunning = false
        startedAt = nil
        teardownSession()
        status = "已完成：\(run.conclusion)"
    }

    /// Writes the measured runs to a temporary JSON file for sharing. Only measured values are
    /// encoded; there is no synthesized heartbeat or placeholder run.
    func exportRunsJSON() throws -> URL {
        struct Payload: Encodable {
            let exportedAt: Date
            let appVersion: String
            let osVersion: String
            let device: String
            let activePolicy: String
            let runs: [Run]
        }
        let payload = Payload(
            exportedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "unknown",
            osVersion: UIDevice.current.systemVersion,
            device: UIDevice.current.model,
            activePolicy: activePolicyName,
            runs: runs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scheduling-experiment.json")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func tickRunIfNeeded() {
        guard phase == .background, let startedAt else { return }
        if Date().timeIntervalSince(startedAt) >= Self.backgroundDuration {
            // Do not end the run from a page event: the page may be suspended. This only
            // refreshes the status so a foreground return is not the only path to a result.
            status = "后台已 \(Int(Date().timeIntervalSince(startedAt))) 秒；返回 App 结束本轮"
        }
    }

    func cancel() {
        activeRun = nil
        phase = .idle
        isRunning = false
        startedAt = nil
        backgroundHint = false
        teardownSession()
        status = "已取消"
    }
}

/// Hosts whichever `WKWebView` the model currently uses. `UIViewRepresentable` creates its
/// container once, so `updateUIView` must swap the web view when a run starts with a new one.
private struct SchedulingWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        for subview in container.subviews where subview !== webView {
            subview.removeFromSuperview()
        }
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}

struct SchedulingExperimentView: View {
    @StateObject private var model = SchedulingExperimentModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var policy: FeatureFlags.InactiveSchedulingExperiment = .suspend
    @State private var usesPagePiP = true
    @State private var exportURL: URL?
    @State private var autoStarted = false

    var body: some View {
        List {
            Section {
                Picker("调度策略", selection: $policy) {
                    ForEach(FeatureFlags.InactiveSchedulingExperiment.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                Toggle("同时启动整个网页 PiP", isOn: $usesPagePiP)
                    .disabled(!model.isPagePiPSupported)
                Button {
                    Task {
                        await model.start(
                            policy: policy,
                            usesPagePiP: usesPagePiP,
                            warmupSeconds: 6
                        )
                    }
                } label: {
                    Label("开始一轮实验", systemImage: "play.circle")
                }
                .disabled(model.isRunning)
                Button(role: .destructive) {
                    model.cancel()
                } label: {
                    Label("取消", systemImage: "xmark.circle")
                }
                .disabled(!model.isRunning)
            } header: {
                Text("A/B 设置")
            } footer: {
                Text("每轮用所选策略新建 WebView（WKPreferences 只在 Web 进程启动时读取），在前台预热后进入后台。回到 App 时按原生场景时间结算后台时长，并记录真实 JS 心跳、WebSocket 与画面帧数。不会伪造心跳，也不会自动刷新页面。")
            }

            Section {
                ZStack {
                    Color.black
                    SchedulingWebViewHost(webView: model.webView)
                }
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .listRowInsets(EdgeInsets())
            } header: {
                Text("实验页面（必须留在窗口内才能启动系统 PiP）")
            }

            Section("当前状态") {
                LabeledContent("状态", value: model.status)
                    .accessibilityIdentifier("scheduling-status")
                Text(model.backgroundHint ? "background-ready" : "not-ready")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("scheduling-readiness")
                LabeledContent("测试服务器", value: model.serverStatus)
                LabeledContent("系统 PiP", value: model.isPagePiPSupported ? "支持" : "不支持")
                LabeledContent("已应用策略", value: model.activePolicyName)
                LabeledContent("心跳计数", value: "\(model.liveTicks)")
                LabeledContent("最大心跳间隔", value: String(format: "%.2f 秒", model.liveHeartbeatGap))
                LabeledContent("画面帧", value: "\(model.liveFrames)")
                LabeledContent("网页 PiP", value: model.pagePiPStateText)
                if let error = model.pagePiPErrorText {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("scheduling-pip-error")
                }
            }

            if !model.runs.isEmpty {
                Section("结果") {
                    ForEach(model.runs) { run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(run.policy.rawValue) · \(run.usesPagePiP ? "网页 PiP" : "仅后台")")
                                .font(.subheadline.weight(.semibold))
                            Text(run.conclusion)
                            Text(run.pipSummary)
                                .font(.caption)
                                .foregroundStyle(run.usesPagePiP && !run.pipStarted ? .orange : .secondary)
                            Text(String(
                                format: "后台 %.1f 秒 · 心跳 +%d · 最大间隔 %.2f 秒 · 帧 +%d · WS %d · 内存 %llu MB",
                                run.backgroundSeconds,
                                run.tickDelta,
                                run.maxGap,
                                run.frameDelta,
                                run.webSocketMessages,
                                run.memoryMB
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        do {
                            exportURL = try model.exportRunsJSON()
                        } catch {
                            model.errorMessage = "导出失败：\(error.localizedDescription)"
                        }
                    } label: {
                        Label("导出实验 JSON", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle("调度策略实验")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.prepare()
            await autoStartIfRequested()
        }
        .onDisappear { model.shutdown() }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(phase)
        }
        .sheet(
            isPresented: Binding(
                get: { exportURL != nil },
                set: { if !$0 { exportURL = nil } }
            )
        ) {
            if let exportURL {
                ShareSheet(items: [exportURL])
            }
        }
        .alert(
            "实验",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    /// Real-device automation hook: `-CFOpenSchedulingExperiment -CFSchedulePolicy none
    /// -CFSchedulePagePiP 1`. The run still needs a manual Home press so the native scene
    /// transition is real; this only removes the setup taps.
    private func autoStartIfRequested() async {
        #if DEBUG
        guard !autoStarted else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let policyIndex = arguments.firstIndex(of: "-CFSchedulePolicy"),
              arguments.indices.contains(policyIndex + 1),
              let requested = FeatureFlags.InactiveSchedulingExperiment(
                rawValue: arguments[policyIndex + 1]
              )
        else { return }
        autoStarted = true
        if let pipIndex = arguments.firstIndex(of: "-CFSchedulePagePiP"),
           arguments.indices.contains(pipIndex + 1) {
            usesPagePiP = arguments[pipIndex + 1] != "0"
        }
        policy = requested
        await model.start(policy: requested, usesPagePiP: usesPagePiP, warmupSeconds: 6)
        #endif
    }
}
