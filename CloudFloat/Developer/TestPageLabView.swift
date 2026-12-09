import AVKit
import SwiftUI
import WebKit

enum TestLabPage: String, CaseIterable, Identifiable {
    case nativeVideo
    case canvasOnly
    case nestedIframe
    case loginPopup
    case cloudSessionLab

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nativeVideo: return "原生视频"
        case .canvasOnly: return "仅 Canvas"
        case .nestedIframe: return "跨域 iframe"
        case .loginPopup: return "登录弹窗"
        case .cloudSessionLab: return "排队 → 游戏"
        }
    }

    var filename: String {
        switch self {
        case .nativeVideo: return "native-video.html"
        case .canvasOnly: return "canvas-only.html"
        case .nestedIframe: return "nested-iframe.html"
        case .loginPopup: return "login-popup.html"
        case .cloudSessionLab: return "cloud-session-lab.html"
        }
    }
}

@MainActor
final class TestPageLabModel: ObservableObject {
    @Published var page: TestLabPage = .nativeVideo {
        didSet {
            guard oldValue != page else { return }
            loadSelectedPage()
        }
    }
    @Published var showInPageControl: Bool = true {
        didSet {
            detector.setInPageControlEnabled(showInPageControl)
        }
    }
    @Published private(set) var serverStatus = "未启动"
    @Published private(set) var isRunning = false
    @Published private(set) var aggregate: MediaAggregate = .empty
    @Published private(set) var lastEventDescription = "—"
    @Published private(set) var lastSnapshotAt: Date?
    @Published private(set) var lastPiPResult: String?
    @Published private(set) var pagePiPState: WebPagePiPSessionState = .idle
    @Published private(set) var pagePiPMetrics = WebPagePiPMetrics()
    @Published private(set) var runtimeSummary = "尚未收到心跳"
    @Published private(set) var frameSummary = "尚未启动网页快照管线"
    @Published var errorMessage: String?

    let webView: WKWebView
    let detector: MediaDetector
    let runtimeMonitor: WebPageRuntimeMonitor
    private(set) var pagePiPSession: WebPagePictureInPictureSession?

    private var primaryServer: LocalHTTPServer?
    private var secondaryServer: LocalHTTPServer?
    private var urls: [TestLabPage: URL] = [:]
    private var started = false

    var platformSupportsPiP: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        // Keep test pages completely separate from the game's persistent login data.
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let detector = MediaDetector(configuration: configuration, inPageControlEnabled: true)
        let runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration)
        self.detector = detector
        self.runtimeMonitor = runtimeMonitor
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .black
        webView.isOpaque = true
        #if DEBUG
        webView.isInspectable = true
        #endif
        detector.attach(webView: webView)
        runtimeMonitor.attach(webView: webView)
        detector.onUserScriptNeedsReinstall = { [weak self] in
            self?.installUserScripts()
        }
        installUserScripts()
        runtimeMonitor.onEvent = { [weak self] event in
            self?.handleRuntimeEvent(event)
        }
        detector.onSnapshot = { [weak self] aggregate, _ in
            self?.aggregate = aggregate
            self?.lastSnapshotAt = Date()
        }
        detector.onEvent = { [weak self] event in
            self?.lastEventDescription = [
                event.name.rawValue,
                event.origin,
                event.videoIndex.map { "#\($0)" } ?? ""
            ].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        detector.onProbeError = { [weak self] message in
            self?.errorMessage = message
        }
    }

    private func installUserScripts() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WebPageRuntimeMonitor.makeUserScript())
        if let mediaScript = detector.currentUserScript {
            controller.addUserScript(mediaScript)
        }
    }

    private func handleRuntimeEvent(_ event: WebPageRuntimeEvent) {
        switch event {
        case .snapshot(let snapshot):
            runtimeSummary = [
                snapshot.visibility,
                "\(snapshot.heartbeatCount) ticks",
                snapshot.online ? "online" : "offline",
                "ws \(snapshot.webSocketOpenCount)/\(snapshot.webSocketMessageCount)",
                snapshot.title ?? ""
            ].filter { !$0.isEmpty }.joined(separator: " · ")
        case .heartbeatStale(let age):
            runtimeSummary = "心跳已 \(Int(age)) 秒未更新"
        case .networkChanged(let online):
            runtimeSummary = online ? "页面恢复在线" : "页面离线"
        case .webSocketChanged(let aggregate):
            runtimeSummary = "WebSocket 打开 \(aggregate.webSocketOpenCount)，收到 \(aggregate.webSocketMessageCount)，发送 \(aggregate.webSocketSentCount)"
        case .processTerminated:
            runtimeSummary = "WebContent 进程已终止"
        }
    }

    func start() async {
        guard !started else {
            loadSelectedPage()
            return
        }
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            errorMessage = LocalHTTPServer.ServerError.testPagesMissing.localizedDescription
            serverStatus = "缺少测试页资源"
            return
        }
        do {
            let primary = LocalHTTPServer(rootDirectory: directory)
            let primaryPort = try await primary.start()
            let secondary = LocalHTTPServer(rootDirectory: directory)
            let secondaryPort = try await secondary.start()
            primaryServer = primary
            secondaryServer = secondary

            guard let primaryBase = URL(string: "http://127.0.0.1:\(primaryPort)/"),
                  let secondaryBase = URL(string: "http://127.0.0.1:\(secondaryPort)/") else {
                throw LocalHTTPServer.ServerError.failedToStart("无效端口")
            }

            urls[.nativeVideo] = primaryBase.appendingPathComponent(TestLabPage.nativeVideo.filename)
            urls[.canvasOnly] = primaryBase.appendingPathComponent(TestLabPage.canvasOnly.filename)
            var components = URLComponents(
                url: primaryBase.appendingPathComponent(TestLabPage.nestedIframe.filename),
                resolvingAgainstBaseURL: false
            )
            let childURL = secondaryBase.appendingPathComponent(TestLabPage.nativeVideo.filename)
            components?.queryItems = [URLQueryItem(name: "child", value: childURL.absoluteString)]
            urls[.nestedIframe] = components?.url
            urls[.loginPopup] = primaryBase.appendingPathComponent(TestLabPage.loginPopup.filename)
            var cloudComponents = URLComponents(
                url: primaryBase.appendingPathComponent(TestLabPage.cloudSessionLab.filename),
                resolvingAgainstBaseURL: false
            )
            cloudComponents?.queryItems = [
                URLQueryItem(name: "queue", value: "8"),
                URLQueryItem(name: "ws", value: "/runtime")
            ]
            urls[.cloudSessionLab] = cloudComponents?.url

            started = true
            isRunning = true
            serverStatus = "运行中 · 主 \(primaryPort) / 子 \(secondaryPort)"
            detector.startPolling()
            loadSelectedPage()
        } catch {
            errorMessage = error.localizedDescription
            serverStatus = "启动失败"
            stop()
        }
    }

    func stop() {
        pagePiPSession?.stop()
        pagePiPSession = nil
        detector.stopPolling()
        detector.shutdown()
        runtimeMonitor.shutdown()
        primaryServer?.stop()
        secondaryServer?.stop()
        primaryServer = nil
        secondaryServer = nil
        webView.stopLoading()
        started = false
        isRunning = false
    }

    func reload() {
        detector.clearFrames(reason: "lab-reload")
        webView.reload()
    }

    func loadSelectedPage() {
        guard let url = urls[page] else { return }
        detector.clearFrames(reason: "lab-page-change")
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func showInPagePiPControl() {
        _ = detector.showInPagePiPControl()
    }

    func requestPiP() async {
        let outcome = await detector.requestPiP()
        switch outcome {
        case .success(let method):
            lastPiPResult = "成功：\(method)"
        case .failure(let reason, let detail):
            lastPiPResult = "失败：\(reason.userMessage)\(detail.map { "（\($0)）" } ?? "")"
        }
    }

    func startPagePiP() async {
        if pagePiPSession == nil {
            let session = WebPagePictureInPictureSession(
                tabID: UUID(),
                webView: webView,
                runtimeMonitor: runtimeMonitor
            )
            session.onStateChanged = { [weak self] state in
                self?.pagePiPState = state
                if case .failed(let message) = state {
                    self?.errorMessage = message
                }
            }
            session.onMetricsChanged = { [weak self] metrics in
                self?.pagePiPMetrics = metrics
                self?.frameSummary = [
                    "\(metrics.framesEnqueued) 帧",
                    String(format: "%.1f fps", metrics.averageFramesPerSecond),
                    "唯一画面 \(metrics.uniqueFrameSignatures)",
                    "背压丢弃 \(metrics.framesDroppedForBackpressure)",
                    "心跳 \(metrics.heartbeatCount)",
                    "内存 \(metrics.memoryFootprintBytes / 1_048_576) MB"
                ].joined(separator: " · ")
            }
            pagePiPSession = session
        }
        do {
            try await pagePiPSession?.start(mode: .entirePage)
            lastPiPResult = "网页快照 PiP 已请求；以系统浮窗实际出现为准"
        } catch {
            lastPiPResult = "网页快照 PiP 失败：\(error.localizedDescription)"
        }
    }

    func stopPagePiP() {
        pagePiPSession?.stop()
        lastPiPResult = "已停止网页快照 PiP"
    }
}

struct TestPageLabView: View {
    @StateObject private var lab = TestPageLabModel()

    var body: some View {
        List {
            Section {
                ZStack {
                    Color.black
                    CloudWebView(webView: lab.webView)
                }
                .frame(height: 240)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .listRowInsets(EdgeInsets())
            }

            Section("测试页面") {
                Picker("页面", selection: $lab.page) {
                    ForEach(TestLabPage.allCases) { page in
                        Text(page.title).tag(page)
                    }
                }
                .pickerStyle(.segmented)
                LabeledContent("服务器", value: lab.serverStatus)
                LabeledContent("系统 PiP", value: lab.platformSupportsPiP ? "支持" : "不支持（模拟器常见）")
            }

            Section("媒体探测") {
                LabeledContent("媒体类型", value: lab.aggregate.kind.displayName)
                LabeledContent("视频", value: "\(lab.aggregate.videoCount) 个 / 播放中 \(lab.aggregate.playingVideoCount) 个")
                LabeledContent("可 PiP 播放中", value: "\(lab.aggregate.piPCapablePlayingVideoCount) 个")
                LabeledContent("Canvas / iframe", value: "\(lab.aggregate.canvasCount) / \(lab.aggregate.iframeCount)")
                LabeledContent("frame", value: "\(lab.aggregate.frameCount) 个")
                LabeledContent("站点", value: lab.aggregate.origins.isEmpty ? "—" : lab.aggregate.origins.joined(separator: ", "))
                LabeledContent("最近事件", value: lab.lastEventDescription)
                if let at = lab.lastSnapshotAt {
                    LabeledContent("最近快照", value: Self.timeFormatter.string(from: at))
                }
                if let result = lab.lastPiPResult {
                    LabeledContent("最近 PiP 结果", value: result)
                }
            }

            Section("网页运行时（真实 JS / WebSocket）") {
                LabeledContent("运行时", value: lab.runtimeSummary)
                LabeledContent("快照管线", value: lab.frameSummary)
                LabeledContent("网页 PiP", value: lab.pagePiPState.displayText)
                LabeledContent("心跳", value: "\(lab.pagePiPMetrics.heartbeatCount)")
                LabeledContent("WebSocket 消息", value: "收 \(lab.pagePiPMetrics.webSocketMessageCount) / 发 \(lab.pagePiPMetrics.webSocketSentCount)")
                LabeledContent("唯一画面", value: "\(lab.pagePiPMetrics.uniqueFrameSignatures)")
                LabeledContent("后台累计", value: String(format: "%.1f 秒", lab.pagePiPMetrics.backgroundDuration))
                LabeledContent("内存", value: "\(lab.pagePiPMetrics.memoryFootprintBytes / 1_048_576) MB")
            }

            Section("操作") {
                NavigationLink {
                    SchedulingExperimentView()
                } label: {
                    Label("调度策略 A/B 实验", systemImage: "chart.bar.xaxis")
                }
                Button {
                    lab.reload()
                } label: {
                    Label("重新加载页面", systemImage: "arrow.clockwise")
                }
                Button {
                    lab.showInPagePiPControl()
                } label: {
                    Label("显示网页内 PiP 按钮", systemImage: "pip")
                }
                Button {
                    Task { @MainActor in
                        await lab.requestPiP()
                    }
                } label: {
                    Label("尝试原生触发 PiP", systemImage: "pip.fill")
                }
                Button {
                    Task { @MainActor in
                        await lab.startPagePiP()
                    }
                } label: {
                    Label("启动整个网页 PiP", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                Button(role: .destructive) {
                    lab.stopPagePiP()
                } label: {
                    Label("停止网页 PiP", systemImage: "pip.exit")
                }
                Toggle("网页内 PiP 控件", isOn: $lab.showInPageControl)
            }

            Section {
                Text("测试页服务器只绑定 127.0.0.1，并使用 nonPersistent 网站数据，不会影响游戏登录。跨域 iframe 页面由两个不同端口的回环服务器提供，因此父子 frame 确实是不同源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("系统画中画通常只在真实 iPhone 上可用。模拟器可以验证 DOM 探测、Canvas/iframe 分类与错误映射，但不能证明 PiP 成功。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("“排队 → 游戏”页面使用真实 setInterval 心跳、WebSocket 每秒 tick/ack 和 Canvas 动画。模拟器可验证前台执行与画面变化；后台是否继续执行必须在真机 A/B 中记录，不能以浮窗存在代替。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("“尝试原生触发 PiP”走 evaluateJavaScript，通常缺少 WebKit 要求的用户激活，预期会失败并提示使用网页内按钮；该失败路径本身也是需要验证的行为。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("说明")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("测试页实验室")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await lab.start()
        }
        .onDisappear {
            lab.stop()
        }
        .alert(
            "测试页实验室",
            isPresented: Binding(
                get: { lab.errorMessage != nil },
                set: { if !$0 { lab.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) { lab.errorMessage = nil }
        } message: {
            Text(lab.errorMessage ?? "")
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
