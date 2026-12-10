import Combine
import SwiftUI
import UIKit
import WebKit

struct BrowserView: View {
    @EnvironmentObject private var coordinator: AppCoordinator

    @State private var toolbarVisible = true
    @State private var autoHideWorkItem: DispatchWorkItem?
    @State private var activeSheet: GameSheet?
    @State private var showMoreMenu = false
    @State private var moreMenuContentHeight: CGFloat = 561
    @State private var showExitConfirmation = false
    @State private var activeAlert: GameAlert?
    @State private var addressText = ""
    @State private var isBallMode = false
    @State private var showFullscreenMenu = false
    @State private var isEditingAddress = false
    @State private var topSafeAreaInset: CGFloat = BrowserView.windowSafeAreaTop
    /// At rest the web view itself starts below the status bar, exactly like Safari. A scroll
    /// content inset alone cannot move `position: fixed` page headers, and WKWebView maps the
    /// inset back into page coordinates on some sites, so the page still ended up underneath
    /// the status bar. Only after the user scrolls down do we extend the web view edge to edge.
    @State private var contentScrolledUnderStatusBar = false
    @State private var compactChrome = false
    @State private var scrollSubscription: AnyCancellable?
    @State private var atTopSubscription: AnyCancellable?
    @State private var pageFitSubscription: AnyCancellable?
    @State private var pageFitsOneScreen = false
    @FocusState private var addressFieldFocused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            if isBallMode {
                webContent
                    .ignoresSafeArea()
            } else {
                // Safari-like layout: the page runs edge to edge; the floating glass chrome
                // overlays it. Scroll views keep a top/bottom content inset so content starts
                // clear of the status bar and chrome, then scrolls underneath.
                ZStack(alignment: .bottom) {
                    webContent
                        .overlay {
                            if addressFieldFocused {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                    addressFieldFocused = false
                                    isEditingAddress = false
                                }
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityHidden(showMoreMenu)
                    chromeBar
                        .accessibilityHidden(showMoreMenu)
                    if showMoreMenu {
                        moreMenuOverlay
                            .transition(.opacity)
                            .zIndex(20)
                    }
                }
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .transition(.opacity)
            }

            if shouldShowLoadingOverlay {
                loadingOverlay
            }

            if isBallMode {
                GeometryReader { proxy in
                    FloatingEdgeControl(
                        containerSize: proxy.size,
                        normalizedPosition: CGPoint(
                            x: coordinator.settings.floatingBallX,
                            y: coordinator.settings.floatingBallY
                        ),
                        preferredEdge: FloatingBallGeometry.Edge(
                            rawValue: coordinator.settings.floatingBallEdge
                        ),
                        diameter: CGFloat(coordinator.settings.floatingBallDiameter),
                        tint: .accentColor,
                        icon: nil,
                        showsCenterDot: true,
                        showsPiPBadge: coordinator.isAnyPiPActive,
                        accessibilityLabel: "全屏菜单",
                        onTap: { showFullscreenMenu = true },
                        onMoved: { normalized in
                            coordinator.settings.floatingBallX = Double(normalized.x)
                            coordinator.settings.floatingBallY = Double(normalized.y)
                        },
                        onEdgeChanged: { edge in
                            coordinator.settings.floatingBallEdge = edge.rawValue
                        }
                    )
                }
                .transition(.scale.combined(with: .opacity))
            }

        }
        .confirmationDialog(
            "全屏菜单",
            isPresented: $showFullscreenMenu,
            titleVisibility: .visible
        ) {
            Button("退出全屏") {
                expandToolbarFromBall()
            }
            if coordinator.browser.canGoForward {
                Button("前进") {
                    coordinator.browser.goForward()
                }
            }
            Button("刷新页面") {
                coordinator.browser.reload()
            }
            Button("书签") {
                activeSheet = .bookmarks
            }
            Button("历史记录") {
                activeSheet = .history
            }
            Button("下载") {
                activeSheet = .downloads
            }
            Button("主页") {
                coordinator.openHome()
            }
            Button("退出会话", role: .destructive) {
                showExitConfirmation = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前为全屏模式")
        }
        .statusBarHidden(isBallMode)
        .onAppear {
            refreshWindowSafeArea()
            syncAddressText()
            bindScrollDirection()
            if coordinator.route == .game, coordinator.settings.collapseToolbarToBallOnOpen {
                isBallMode = true
            }
            if coordinator.settings.autoHideToolbar {
                scheduleAutoHide()
            }
        }
        .onDisappear {
            autoHideWorkItem?.cancel()
            scrollSubscription?.cancel()
            atTopSubscription?.cancel()
            pageFitSubscription?.cancel()
        }
        .onChange(of: coordinator.route) { _, newRoute in
            guard newRoute == .game else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                toolbarVisible = true
            }
            if coordinator.settings.collapseToolbarToBallOnOpen {
                isBallMode = true
            }
            syncAddressText()
            scheduleAutoHide()
        }
        .onChange(of: coordinator.browser.currentURL?.absoluteString) { _, _ in
            syncAddressText()
        }
        .onChange(of: coordinator.tabs.activeSessionID) { _, _ in
            compactChrome = false
            contentScrolledUnderStatusBar = false
            isEditingAddress = false
            syncAddressText()
            bindScrollDirection()
        }
        .onChange(of: coordinator.profileManager.activeProfileID) { _, _ in
            // A profile switch swaps the visible tab set without recreating any web view.
            compactChrome = false
            contentScrolledUnderStatusBar = false
            isEditingAddress = false
            addressFieldFocused = false
            syncAddressText()
            bindScrollDirection()
        }
        .onChange(of: coordinator.browser.loadGeneration) { _, _ in
            // A newly opened page always starts below the status bar, even when the previous
            // page was left scrolled underneath it.
            compactChrome = false
            contentScrolledUnderStatusBar = false
        }
        .onChange(of: isBallMode) { _, ballMode in
            if !ballMode { contentScrolledUnderStatusBar = false }
            if ballMode { showMoreMenu = false }
        }

        .onChange(of: addressFieldFocused) { _, focused in
            if focused { compactChrome = false }
        }
        .onChange(of: coordinator.settings.autoHideToolbar) { _, _ in
            scheduleAutoHide()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            DispatchQueue.main.async { refreshWindowSafeArea() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshWindowSafeArea()
        }
        .onChange(of: coordinator.recoveryPrompt) { _, prompt in
            if let prompt {
                activeAlert = .recovery(prompt)
            }
        }
        .onChange(of: coordinator.browser.pendingExternalURL) { _, url in
            if url != nil {
                activeAlert = .externalLink(coordinator.browser.pendingExternalHost)
            }
        }
        .alert(item: $activeAlert) { alert in
            alertContent(for: alert)
        }
        .confirmationDialog(
            "退出会话？",
            isPresented: $showExitConfirmation,
            titleVisibility: .visible
        ) {
            Button("退出会话", role: .destructive) {
                coordinator.exitSession()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止当前标签页并关闭画中画。登录 Cookie 与网站数据会保留，除非你在设置中清除。")
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .diagnostics:
                NavigationStack {
                    DiagnosticsView()
                }
            case .capability:
                PiPCapabilityView()
            case .status:
                PiPStatusSheet()
            case .pipMenu:
                NavigationStack {
                    PiPMenuDetailView(
                        onOpenSheet: { sheet in
                            activeSheet = sheet
                        },
                        dismissSheet: {
                            activeSheet = nil
                        }
                    )
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .tabs:
                TabsView()
            case .bookmarks:
                BookmarksView(canAddCurrentPage: true)
            case .history:
                HistoryView()
            case .downloads:
                DownloadsView()
            case .profiles:
                BrowserProfilePickerView()
            case .share:
                if let url = shareablePageURL {
                    ShareSheet(items: [url])
                        .ignoresSafeArea()
                }
            }
        }
    }

    private var webContent: some View {
        GeometryReader { proxy in
            // Fullscreen uses the user's explicit safe margins as a frame inset. Normal
            // browsing uses scroll content insets instead, so content can scroll underneath
            // the status bar and bottom chrome.
            let insets = isBallMode ? contentInsets : EdgeInsets()
            // Short pages reserve the bottom chrome as a real safe area (fixed bottom
            // elements stay above it). Long pages run under the floating chrome and use a
            // scroll content inset instead.
            let bottomFrameInset = (!isBallMode && pageFitsOneScreen)
                ? bottomChromeContentInset
                : 0
            let topFrameInset = (!isBallMode && !contentScrolledUnderStatusBar)
                ? topSafeAreaInset
                : 0
            let width = max(1, proxy.size.width - insets.leading - insets.trailing)
            let height = max(
                1,
                proxy.size.height - topFrameInset - insets.top - insets.bottom - bottomFrameInset
            )
            BrowserTabHostView(
                // Every profile's tabs stay mounted so a PiP source WebView is never removed
                // from the hierarchy by an account switch. Hidden profiles remain invisible.
                sessions: coordinator.profileManager.allSessions,
                activeSessionID: coordinator.tabs.activeSessionID,
                topContentInset: 0,
                bottomContentInset: isBallMode
                    ? 0
                    : (pageFitsOneScreen ? 0 : bottomChromeContentInset)
            )
            .frame(width: width, height: height)
            .position(
                x: insets.leading + width / 2,
                y: topFrameInset + insets.top + height / 2
            )
        }
    }

    private var chromeBar: some View {
        Group {
            if !toolbarVisible {
                HStack {
                    Spacer()
                    toolbarHandle
                }
                .padding(.trailing, 12)
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 4) {
                    if addressFieldFocused, !addressSuggestions.isEmpty {
                        addressSuggestionList
                    }
                    sessionBanner
                    compactBar
                }
                .padding(.top, compactChrome ? 2 : 4)
                .padding(.bottom, compactChrome ? 4 : 8)
            }
        }
        .background(Color.clear)
        .environment(\.colorScheme, .dark)
        .padding(.bottom, 12)
        .zIndex(10)
    }

    // MARK: - Address bar

    private var compactBar: some View {
        HStack(spacing: 8) {
            compactBackButton
            compactAddressPill
            compactTabsButton
            compactMoreButton
        }
        .padding(.horizontal, 10)
        .padding(.vertical, barVerticalPadding)
    }

    private var barSegmentSize: CGFloat { compactChrome ? 34 : 44 }
    private var barVerticalPadding: CGFloat { compactChrome ? 5 : 8 }
    private var barIconSize: CGFloat { compactChrome ? 15 : 17 }
    private var barAddressFont: CGFloat { compactChrome ? 12 : 13 }
    private var barReloadSize: CGFloat { compactChrome ? 24 : 28 }
    private var bottomChromeHeight: CGFloat { compactChrome ? 50 : 72 }
    private var bottomChromeMargin: CGFloat { 12 }
    private var bottomChromeContentInset: CGFloat { bottomChromeHeight + bottomChromeMargin }

    private var compactBackButton: some View {
        Button {
            coordinator.browser.goBack()
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: barIconSize, weight: .semibold))
                .frame(width: barSegmentSize, height: barSegmentSize)
                .liquidGlassCircle(tint: .black.opacity(0.44), interactive: true)
                .shadow(color: .black.opacity(0.18), radius: 9, y: 3)
        }
        .buttonStyle(.plain)
        .disabled(!coordinator.browser.canGoBack)
        .opacity(coordinator.browser.canGoBack ? 1 : 0.4)
        .accessibilityLabel("后退")
    }

    private var compactAddressPill: some View {
        HStack(spacing: 6) {
            Image(systemName: securityIcon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(securityIcon == "globe" ? .orange : .secondary)

            if isEditingAddress {
                TextField("搜索或输入网址", text: $addressText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($addressFieldFocused)
                    .font(.system(size: barAddressFont, weight: .medium))
                    .lineLimit(1)
                    .onSubmit { openAddress() }
                    .onAppear {
                        DispatchQueue.main.async {
                            addressFieldFocused = true
                        }
                    }
                    .onChange(of: addressFieldFocused) { _, focused in
                        if !focused {
                            isEditingAddress = false
                        }
                    }
                if !addressText.isEmpty {
                    Button {
                        addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空地址栏")
                }
            } else {
                Button {
                    compactChrome = false
                    isEditingAddress = true
                } label: {
                    Text(compactAddressText)
                        .font(.system(size: barAddressFont, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("地址栏，点击编辑")
                .accessibilityValue(compactChrome ? "compact" : "full")
            }

            Button {
                if coordinator.browser.isLoading {
                    coordinator.browser.stop()
                } else {
                    coordinator.browser.reload()
                }
            } label: {
                Image(systemName: coordinator.browser.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: barReloadSize, height: barReloadSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(coordinator.browser.isLoading ? "停止加载" : "重新加载")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity)
        .frame(height: barSegmentSize)
        .liquidGlassCapsule(tint: .black.opacity(0.44))
        .shadow(color: .black.opacity(0.18), radius: 9, y: 3)
    }

    private var compactTabsButton: some View {
        Button {
            activeSheet = .tabs
        } label: {
            Image(systemName: "square.on.square")
                .font(.system(size: barIconSize, weight: .semibold))
                .frame(width: barSegmentSize, height: barSegmentSize)
                .contentShape(Rectangle())
                .liquidGlass(cornerRadius: compactChrome ? 12 : 14, tint: .black.opacity(0.44), interactive: true)
                .shadow(color: .black.opacity(0.18), radius: 9, y: 3)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .zIndex(2)
        .accessibilityLabel("标签页，共 \(coordinator.tabs.sessions.count) 个")
    }

    private var compactMoreButton: some View {
        Button {
            openMoreMenu()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: barIconSize, weight: .semibold))
                .frame(width: barSegmentSize, height: barSegmentSize)
                .liquidGlass(cornerRadius: compactChrome ? 12 : 14, tint: .black.opacity(0.44), interactive: true)
                .shadow(color: .black.opacity(0.18), radius: 9, y: 3)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
    }

    private var shareablePageURL: URL? {
        currentPageURL
    }

    private var currentPageURL: URL? {
        guard let url = coordinator.browser.currentURL,
              url.absoluteString != "about:blank" else {
            return nil
        }
        return url
    }

    // MARK: - More menu

    private var moreMenuOverlay: some View {
        GeometryReader { proxy in
            let bottomGap = bottomChromeHeight + 20
            ZStack(alignment: .bottomTrailing) {
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeMoreMenu()
                    }
                    .accessibilityHidden(true)

                moreMenuPanel(
                    width: min(340, proxy.size.width - 24),
                    maxHeight: max(320, proxy.size.height - bottomGap - 24)
                )
                .padding(.trailing, 12)
                .padding(.bottom, bottomGap)
            }
        }
        .accessibilityAction(.escape) {
            closeMoreMenu()
        }
    }

    private func moreMenuPanel(width: CGFloat, maxHeight: CGFloat) -> some View {
        ScrollView(showsIndicators: false) {
            moreMenuContent
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: MoreMenuContentHeightKey.self,
                            value: proxy.size.height
                        )
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: width)
        .frame(height: min(max(maxHeight - 10, 200), moreMenuContentHeight))
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("more-menu")
        .onPreferenceChange(MoreMenuContentHeightKey.self) { height in
            guard height > 0, abs(height - moreMenuContentHeight) > 0.5 else { return }
            moreMenuContentHeight = height
        }
    }

    private var moreMenuContent: some View {
        VStack(spacing: 0) {
            Toggle(
                isOn: Binding(
                    get: { coordinator.settings.requestDesktopSite },
                    set: { coordinator.settings.requestDesktopSite = $0 }
                )
            ) {
                Label("桌面版网站", systemImage: "desktopcomputer")
                    .font(.system(size: 15.5, weight: .medium))
            }
            .toggleStyle(.switch)
            .tint(.green)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .accessibilityIdentifier("more-desktop-site")

            menuDivider

            moreMenuButton("全屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                closeMoreMenu { collapseToolbarToBall() }
            }
            moreMenuButton("画中画", systemImage: "pip") {
                closeMoreMenu { activeSheet = .pipMenu }
            }
            moreMenuButton("添加书签", systemImage: "bookmark", isEnabled: currentPageURL != nil) {
                addCurrentPageBookmark()
            }
            moreMenuButton("分享当前网页", systemImage: "square.and.arrow.up", isEnabled: currentPageURL != nil) {
                closeMoreMenu { activeSheet = .share }
            }

            menuDivider

            moreMenuButton("前进", systemImage: "chevron.right", isEnabled: coordinator.browser.canGoForward) {
                closeMoreMenu { coordinator.browser.goForward() }
            }
            moreMenuButton("标签页", systemImage: "square.on.square") {
                closeMoreMenu { activeSheet = .tabs }
            }
            moreMenuButton("书签", systemImage: "book") {
                closeMoreMenu { activeSheet = .bookmarks }
            }
            moreMenuButton("历史记录", systemImage: "clock") {
                closeMoreMenu { activeSheet = .history }
            }
            moreMenuButton("下载", systemImage: "arrow.down.circle") {
                closeMoreMenu { activeSheet = .downloads }
            }
            moreMenuButton("主页", systemImage: "house") {
                closeMoreMenu { coordinator.openHome() }
            }

            menuDivider

            moreMenuButton(
                "浏览器账户",
                systemImage: coordinator.profileUnlock.isUnlocked ? "person.2" : "lock"
            ) {
                closeMoreMenu { activeSheet = .profiles }
            }
            moreMenuButton("退出会话", systemImage: "xmark.circle", isDestructive: true) {
                closeMoreMenu { showExitConfirmation = true }
            }
        }
    }

    private func moreMenuButton(
        _ title: String,
        systemImage: String,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 22, alignment: .center)
                Text(title)
                    .font(.system(size: 16, weight: .regular))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDestructive ? Color.red : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
    }

    private var menuDivider: some View {
        Divider()
            .overlay(Color.white.opacity(0.14))
            .padding(.leading, 50)
            .padding(.vertical, 4)
    }

    private func openMoreMenu() {
        addressFieldFocused = false
        isEditingAddress = false
        autoHideWorkItem?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
            showMoreMenu = true
        }
    }

    private func closeMoreMenu(then action: (() -> Void)? = nil) {
        guard showMoreMenu else {
            action?()
            return
        }
        autoHideWorkItem?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            showMoreMenu = false
        }
        if let action {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: action)
        } else {
            scheduleAutoHide()
        }
    }

    private func addCurrentPageBookmark() {
        guard let url = currentPageURL else { return }
        coordinator.bookmarks.add(
            title: coordinator.browser.pageTitle,
            url: url
        )
        coordinator.showToast("已添加书签", .info)
        closeMoreMenu()
    }

    private var addressSuggestions: [AddressSuggestion] {
        guard !coordinator.browser.isPrivate else { return [] }
        return AddressSuggestionProvider.suggestions(
            query: addressText,
            history: coordinator.library.history.entries,
            bookmarks: coordinator.bookmarks.bookmarks
        )
    }

    private var addressSuggestionList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(addressSuggestions) { suggestion in
                    Button {
                        addressText = suggestion.urlString
                        openAddress()
                    } label: {
                        AddressSuggestionRow(suggestion: suggestion)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        "\(suggestion.kind == .bookmark ? "书签" : "历史记录")，\(suggestion.displayTitle)，\(suggestion.displayHost)"
                    )
                    if suggestion.id != addressSuggestions.last?.id {
                        Divider().opacity(0.35)
                    }
                }
            }
        }
        .frame(maxHeight: 210)
        .liquidGlass(cornerRadius: 16, tint: .accentColor.opacity(0.05))
        .padding(.horizontal, 12)
    }

    private var compactAddressText: String {
        if let host = coordinator.browser.currentHost, !host.isEmpty {
            return host
        }
        if let url = coordinator.browser.currentURL, url.absoluteString != "about:blank" {
            return url.absoluteString
        }
        return "搜索或输入网址"
    }

    private var tabsBarButton: some View {
        Button {
            activeSheet = .tabs
        } label: {
            Image(systemName: "square.on.square")
                .font(.system(size: 16, weight: .semibold))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("标签页，共 \(coordinator.tabs.sessions.count) 个")
    }

    private var isScreenshotMode: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-CFScreenshotMode")
        #else
        return false
        #endif
    }

    private var contentInsets: EdgeInsets {
        EdgeInsets(
            top: coordinator.settings.fullscreenInsetTop,
            leading: coordinator.settings.fullscreenInsetLeft,
            bottom: coordinator.settings.fullscreenInsetBottom,
            trailing: coordinator.settings.fullscreenInsetRight
        )
    }

    private var securityIcon: String {
        if let url = coordinator.browser.currentURL, url.scheme?.lowercased() == "https" {
            return "lock.fill"
        }
        return "globe"
    }

    private var toolbarHandle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                toolbarVisible = true
            }
            scheduleAutoHide()
        } label: {
            HStack(spacing: 5) {
                Capsule()
                    .fill(Color.white.opacity(0.42))
                    .frame(width: 34, height: 4)
                if !pipAvailability.isAvailable, !coordinator.session.pipVisible {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 4, height: 4)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .liquidGlassCapsule(tint: .white.opacity(0.04), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("显示工具栏")
    }

    // MARK: - Banners

    @ViewBuilder
    private var sessionBanner: some View {
        if let failure = coordinator.browser.lastNavigationFailure,
           coordinator.session.state == .failed {
            GameBanner(
                title: "页面加载失败",
                message: TLSErrorClassifier.userMessage(for: failure),
                primaryTitle: "重新加载",
                onPrimary: { coordinator.requestUserReload() },
                onDiagnostics: { activeSheet = .diagnostics }
            )
        } else if coordinator.session.state == .failed {
            GameBanner(
                title: "页面进程异常",
                message: coordinator.session.failureReason ?? "需要你确认后才能恢复页面。",
                primaryTitle: "恢复",
                onPrimary: { coordinator.requestUserReload() },
                onDiagnostics: { activeSheet = .diagnostics }
            )
        } else if coordinator.session.state == .streamStalled {
            GameBanner(
                title: "画面停滞",
                message: "视频已长时间没有进展。App 不会自动重连，避免重复启动云游戏会话。",
                primaryTitle: "手动重试",
                onPrimary: { coordinator.requestUserReload() },
                onDiagnostics: { activeSheet = .diagnostics }
            )
        } else if coordinator.session.state == .disconnected {
            GameBanner(
                title: "连接中断",
                message: "网络不可用或媒体连接已断开。等待网络恢复后可手动重试。",
                primaryTitle: "重试",
                onPrimary: { coordinator.requestUserReload() },
                onDiagnostics: { activeSheet = .diagnostics }
            )
        }
    }

    private var loadingOverlay: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text("正在加载页面")
                .font(.headline)
                .foregroundStyle(.white)
            Text("登录与网页内容均在官方网站内完成\nAirpip 不接触账号密码或令牌")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.72))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.55))
        .allowsHitTesting(false)
    }

    // MARK: - PiP

    // MARK: - Actions

    private func openAddress() {
        addressFieldFocused = false
        isEditingAddress = false
        coordinator.openAddressText(addressText)
        syncAddressText()
    }

    private func bindScrollDirection() {
        scrollSubscription?.cancel()
        pageFitSubscription?.cancel()
        atTopSubscription?.cancel()
        atTopSubscription = coordinator.browser.$isAtTop
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { atTop in
                guard !isBallMode, !addressFieldFocused else { return }
                let extendUnderStatusBar = !atTop
                if contentScrolledUnderStatusBar != extendUnderStatusBar {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        contentScrolledUnderStatusBar = extendUnderStatusBar
                    }
                }
            }
        scrollSubscription = coordinator.browser.$isScrollingDown
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { isDown in
                guard !isBallMode, !addressFieldFocused else { return }
                guard !pageFitsOneScreen else { return }
                withAnimation(.easeInOut(duration: 0.22)) {
                    compactChrome = isDown
                }
            }
        pageFitsOneScreen = coordinator.browser.pageFitsOneScreen
        pageFitSubscription = coordinator.browser.$pageFitsOneScreen
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { fits in
                withAnimation(.easeInOut(duration: 0.22)) {
                    pageFitsOneScreen = fits
                    if fits { compactChrome = false }
                }
            }
    }

    private static var windowSafeAreaTop: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        let window = windows.first(where: \.isKeyWindow) ?? windows.first
        return window?.safeAreaInsets.top ?? 0
    }

    private func refreshWindowSafeArea() {
        topSafeAreaInset = Self.windowSafeAreaTop
    }

    private func syncAddressText() {
        guard !addressFieldFocused else { return }
        addressText = coordinator.browser.currentURL?.absoluteString ?? ""
    }

    private func collapseToolbarToBall() {
        addressFieldFocused = false
        isEditingAddress = false
        autoHideWorkItem?.cancel()
        showMoreMenu = false
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            isBallMode = true
        }
    }

    private func expandToolbarFromBall() {
        autoHideWorkItem?.cancel()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            isBallMode = false
            toolbarVisible = true
        }
    }

    private func scheduleAutoHide() {
        autoHideWorkItem?.cancel()
        guard coordinator.settings.autoHideToolbar else { return }
        let item = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.2)) {
                toolbarVisible = false
            }
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + coordinator.settings.toolbarAutoHideDelay,
            execute: item
        )
    }

    private func alertContent(for alert: GameAlert) -> Alert {
        switch alert {
        case .recovery(let prompt):
            return Alert(
                title: Text(prompt.title),
                message: Text(prompt.message),
                primaryButton: .default(Text(prompt.confirmTitle)) {
                    coordinator.confirmRecovery()
                },
                secondaryButton: .cancel(Text("取消")) {
                    coordinator.dismissRecoveryPrompt()
                }
            )
        case .externalLink(let host):
            return Alert(
                title: Text("打开外部链接？"),
                message: Text("目标：\(host)。链接将在系统浏览器中打开，不会在应用内执行。"),
                primaryButton: .default(Text("在系统浏览器打开")) {
                    coordinator.confirmExternalOpen()
                },
                secondaryButton: .cancel(Text("取消")) {
                    coordinator.cancelExternalOpen()
                }
            )
        case .pipFailure(let message):
            return Alert(
                title: Text("无法进入画中画"),
                message: Text(message),
                dismissButton: .default(Text("知道了"))
            )
        }
    }

    // MARK: - Derived state

    private var pipAvailability: PiPAvailability {
        coordinator.pip.availability
    }

    private var shouldShowLoadingOverlay: Bool {
        coordinator.browser.isLoading
            && !coordinator.browser.hasCommittedPage
            && coordinator.media.lastSnapshotReceivedAt == nil
    }
}

private struct PiPMenuDetailView: View {
    @EnvironmentObject private var coordinator: AppCoordinator

    let onOpenSheet: (GameSheet) -> Void
    let dismissSheet: () -> Void

    var body: some View {
        List {
            Section("模式") {
                Picker(
                    "画中画模式",
                    selection: Binding(
                        get: { coordinator.pipMode },
                        set: { coordinator.pipMode = $0 }
                    )
                ) {
                    ForEach(PiPMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("more-pip-mode")
            }

            Section {
                Button {
                    dismissSheet()
                    Task { @MainActor in
                        _ = await coordinator.requestPictureInPicture()
                    }
                } label: {
                    Label("进入画中画", systemImage: "pip.enter")
                }
                .disabled(
                    coordinator.isAnyPiPActive
                        || coordinator.browser.isShowingBlankPage
                )

                Button {
                    coordinator.exitActivePictureInPicture()
                    dismissSheet()
                } label: {
                    Label("退出画中画", systemImage: "pip.exit")
                }
                .disabled(!coordinator.isAnyPiPActive)

                Button {
                    dismissSheet()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        onOpenSheet(.status)
                    }
                } label: {
                    Label("画中画状态", systemImage: "waveform.path.ecg")
                }
            }
        }
        .navigationTitle("画中画")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum GameSheet: Identifiable {
    case pipMenu
    case diagnostics
    case capability
    case status
    case tabs
    case bookmarks
    case history
    case downloads
    case profiles
    case share

    var id: String {
        switch self {
        case .pipMenu: return "pipMenu"
        case .diagnostics: return "diagnostics"
        case .capability: return "capability"
        case .status: return "status"
        case .tabs: return "tabs"
        case .bookmarks: return "bookmarks"
        case .history: return "history"
        case .downloads: return "downloads"
        case .profiles: return "profiles"
        case .share: return "share"
        }
    }
}

private enum GameAlert: Identifiable {
    case recovery(RecoveryPrompt)
    case externalLink(String)
    case pipFailure(String)

    var id: String {
        switch self {
        case .recovery(let prompt): return "recovery-\(prompt.id.uuidString)"
        case .externalLink(let host): return "external-\(host)"
        case .pipFailure(let message): return "pip-\(message.hashValue)"
        }
    }
}

private struct GameBanner: View {
    let title: String
    let message: String
    let primaryTitle: String
    let onPrimary: () -> Void
    let onDiagnostics: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(title)
                    .font(.footnote.weight(.semibold))
                Spacer()
            }
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(primaryTitle, action: onPrimary)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("诊断", action: onDiagnostics)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Spacer()
            }
        }
        .padding(12)
        .liquidGlass(cornerRadius: 16, tint: .orange.opacity(0.05))
        .padding(.horizontal, 12)
    }
}

private struct MoreMenuContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
