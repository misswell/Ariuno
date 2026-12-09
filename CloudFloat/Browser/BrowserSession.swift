import Combine
import Foundation
import UIKit
import WebKit

struct BrowserNavigationFailure: Equatable {
    let code: Int
    let message: String
    let host: String?
    let isTLSError: Bool
    let isCancelled: Bool
    let isProvisional: Bool
}

enum BrowserEvent: Equatable {
    case loadStarted
    case navigationCommitted(host: String?)
    case loadFinished(host: String?)
    case navigationFailed(BrowserNavigationFailure)
    case webContentProcessTerminated
    case tlsChallenge(host: String)
    case redirect(host: String?)
    case blockedNavigation(host: String?, reason: NavigationBlockReason)
    case externalURLRequested(host: String?)
    case externalOpenFailed
    case httpError(status: Int, host: String?)
    case mediaCaptureDenied(host: String?)
    case downloadStarted(filename: String)
    case titleChanged
}

/// Long-lived browser session. The `WKWebView` is created exactly once and must be held by a
/// stable owner (AppCoordinator); SwiftUI view refreshes and PiP transitions must never
/// recreate it. It is never reloaded merely because the app backgrounds.
@MainActor
final class BrowserSession: NSObject, ObservableObject, Identifiable {
    let id: UUID
    /// Browser account that owns this tab. Every event and WebKit data access can be routed
    /// back to the correct profile, even after the user switches to another account.
    let profileID: UUID
    let isPrivate: Bool
    let webView: WKWebView
    let configuration: WKWebViewConfiguration
    let mediaDetector: MediaDetector
    let runtimeMonitor: WebPageRuntimeMonitor
    let cookieStore: CookieStore
    /// App-wide download queue. Injected so every tab reports into the same Downloads UI.
    let downloadManager: DownloadManager
    private(set) var navigationPolicy: NavigationPolicy

    /// New-window and close-window routing. BrowserTabManager installs these so target=_blank
    /// and window.open become real tabs, while window.close closes the source tab.
    var onCreateWindow: ((WKWebViewConfiguration, WKNavigationAction) -> WKWebView?)?
    var onCloseWindow: ((BrowserSession) -> Void)?
    /// Lets tab managers and coordinators mirror session changes upward.
    var onAnyChange: (() -> Void)?

    @Published private(set) var currentURL: URL?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var estimatedProgress = 0.0
    @Published private(set) var hasOnlySecureContent = false
    @Published private(set) var hasCommittedPage = false
    @Published private(set) var currentHost: String?
    @Published private(set) var pageTitle: String = ""
    @Published private(set) var isScrollingDown = false
    /// True while the document is at its resting top position. The browser uses this (rather
    /// than scroll velocity) to decide when the page may extend under the status bar.
    @Published private(set) var isAtTop = true
    @Published private(set) var pageFitsOneScreen = false
    @Published private(set) var lastVisitedAt: Date
    @Published private(set) var isClosed = false
    @Published private(set) var lastNavigationFailure: BrowserNavigationFailure?
    @Published private(set) var webContentTerminatedCount = 0
    @Published private(set) var pendingExternalURL: URL?
    @Published private(set) var loadGeneration = 0

    var onEvent: ((BrowserEvent) -> Void)?

    private(set) var navigationDelegate: BrowserNavigationDelegate!
    private(set) var uiDelegate: BrowserUIDelegate!
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var navigationObservation: NSKeyValueObservation?
    private var backForwardObservation: NSKeyValueObservation?
    private var progressObservation: NSKeyValueObservation?
    private var securityObservation: NSKeyValueObservation?
    private var scrollObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    private var contentInsetObservation: NSKeyValueObservation?
    private var lastScrollOffsetY: CGFloat = 0
    /// Page script can move the scroll view while loading (Bing focuses its search field).
    /// Only a real user drag may give the page the status-bar area.
    private var hasUserScrolled = false
    private var pendingScrollDown: Bool?
    private var pendingScrollSince: Date?
    private var objectWillChangeObservation: AnyCancellable?
    private let now: () -> Date
    /// Suppresses delegate-driven session events while the page is being torn down with
    /// about:blank (user exit) or during explicit teardown.
    private var suppressNavigationEvents = false
    private var hasRequestedInitialLoad = false
    private var sessionEnded = false
    /// Title/URL restored from cold-start persistence. The page itself is only loaded when the
    /// tab is first activated, so restoring 20 tabs does not start 20 network requests.
    private var restoredTitle = ""
    private var restoredURL: URL?
    private var pendingRestoredURL: URL?
    private(set) var desktopModeEnabled = false
    private(set) var desktopViewportWidth = 1280
    /// Optional local web-credential store. Nil keeps the current no-credential behavior used by
    /// tests and standalone media pages.
    let credentialStore: CredentialStore?
    /// Called for a native save/fill confirmation. The completion must be called exactly once.
    var onCredentialPrompt: ((CredentialPrompt, @escaping (Bool) -> Void) -> Void)?
    var onCredentialSaved: ((String) -> Void)?
    var onCredentialFilled: ((String) -> Void)?
    /// A background tab never presents a credential prompt over the active tab.
    var isActiveTab: (() -> Bool)?
    private let remembersPasswords: () -> Bool
    private var credentialHandler: CredentialScriptHandler?
    private var declinedSaveKeys: Set<String> = []

    init(
        id: UUID = UUID(),
        profileID: UUID = BrowserProfile.defaultID,
        navigationPolicy: NavigationPolicy = NavigationPolicy(),
        inPageControlEnabled: Bool = true,
        javaScriptCanOpenWindowsAutomatically: Bool = false,
        websiteDataStore: WKWebsiteDataStore = .default(),
        isPrivate: Bool = false,
        injectedConfiguration: WKWebViewConfiguration? = nil,
        downloadManager: DownloadManager? = nil,
        desktopModeEnabled: Bool = false,
        desktopViewportWidth: Int = 1280,
        credentialStore: CredentialStore? = nil,
        remembersPasswords: @escaping () -> Bool = { false },
        inactiveSchedulingPolicy: WKPreferences.InactiveSchedulingPolicy? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.id = id
        self.profileID = profileID
        self.downloadManager = downloadManager ?? DownloadManager()
        self.desktopModeEnabled = desktopModeEnabled
        self.desktopViewportWidth = min(max(desktopViewportWidth, 800), 1920)
        self.credentialStore = credentialStore
        self.remembersPasswords = remembersPasswords
        self.now = now
        self.lastVisitedAt = now()
        self.isPrivate = isPrivate || (injectedConfiguration?.websiteDataStore.isPersistent == false)
        let configuration = injectedConfiguration ?? WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        if injectedConfiguration == nil {
            configuration.websiteDataStore = websiteDataStore
        }
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.inactiveSchedulingPolicy =
            inactiveSchedulingPolicy
            ?? FeatureFlags.inactiveSchedulingExperiment.preferenceValue
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        // The content mode must be set on the configuration *before* the web view is created.
        // Runtime changes are applied per navigation by BrowserNavigationDelegate because
        // `webView.configuration` returns a copy.
        configuration.defaultWebpagePreferences.preferredContentMode =
            desktopModeEnabled ? .desktop : .mobile
        // Default false: script-initiated popups require a user gesture. Tests may opt in to
        // exercise the popup plumbing; production never enables automatic windows.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically =
            javaScriptCanOpenWindowsAutomatically
        self.configuration = configuration

        self.mediaDetector = MediaDetector(
            configuration: configuration,
            inPageControlEnabled: inPageControlEnabled,
            now: now
        )
        self.runtimeMonitor = WebPageRuntimeMonitor(configuration: configuration, now: now)
        self.webView = BrowserWebView(frame: .zero, configuration: configuration)
        self.cookieStore = CookieStore(dataStore: configuration.websiteDataStore, now: now)
        self.navigationPolicy = navigationPolicy

        super.init()

        self.navigationDelegate = BrowserNavigationDelegate(session: self)
        self.uiDelegate = BrowserUIDelegate(session: self)
        webView.navigationDelegate = navigationDelegate
        webView.uiDelegate = uiDelegate
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .black
        webView.isOpaque = true
        // Mobile by default. Desktop mode is an explicit user choice (Safari-style
        // "Request Desktop Website"), applied below with a desktop UA and viewport width.
        webView.customUserAgent = desktopModeEnabled ? Self.desktopUserAgent : nil
        #if DEBUG
        webView.isInspectable = true
        #endif

        // The session owns every user script. MediaDetector reports when its probe source
        // changes and the registry re-registers both scripts together, so a PiP preference
        // change can never drop the desktop viewport script.
        mediaDetector.onUserScriptNeedsReinstall = { [weak self] in
            self?.installUserScripts()
        }
        if credentialStore != nil, !isPrivate {
            let handler = CredentialScriptHandler()
            handler.session = self
            configuration.userContentController.add(
                handler,
                name: CredentialScriptHandler.messageHandlerName
            )
            credentialHandler = handler
        }
        applyDesktopMode(
            enabled: desktopModeEnabled,
            viewportWidth: self.desktopViewportWidth,
            reload: false
        )
        mediaDetector.attach(webView: webView)
        runtimeMonitor.attach(webView: webView)
        cookieStore.start()
        observeWebView()
        observeScrollDirection()
        observePageFit()
        objectWillChangeObservation = objectWillChange.sink { [weak self] _ in
            self?.onAnyChange?()
        }
    }

    var pictureInPictureAllowedByConfiguration: Bool {
        configuration.allowsPictureInPictureMediaPlayback
    }

    private static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    /// Applies desktop mode. Exactly one desktop viewport script is registered while the mode
    /// is on; switching or changing the width re-registers it through the session registry.
    /// The caller decides whether the page is reloaded.
    func applyDesktopMode(enabled: Bool, viewportWidth: Int, reload: Bool) {
        desktopModeEnabled = enabled
        desktopViewportWidth = min(max(viewportWidth, 800), 1920)
        webView.customUserAgent = enabled ? Self.desktopUserAgent : nil
        installUserScripts()
        if reload {
            webView.reload()
        }
    }

    /// Single source of truth for every `WKUserScript` on this web view. `removeAllUserScripts`
    /// is only ever called here so the media probe and desktop viewport script can never drop
    /// each other. Mobile-only sessions keep exactly the MediaProbe script.
    private func installUserScripts() {
        let controller = configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WebPageRuntimeMonitor.makeUserScript())
        if let mediaScript = mediaDetector.currentUserScript {
            controller.addUserScript(mediaScript)
        }
        if credentialStore != nil, !isPrivate {
            controller.addUserScript(Self.credentialUserScript())
        }
        if desktopModeEnabled {
            controller.addUserScript(Self.desktopViewportUserScript(layoutWidth: desktopViewportWidth))
        }
    }

    /// Detects login forms and asks the native session for a save/fill confirmation. It never
    /// reads the Keychain and never fills until the native prompt is approved.
    static func credentialUserScript() -> WKUserScript {
        WKUserScript(
            source: CredentialAutofillScript.source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    /// Fit-to-width desktop viewport.
    ///
    /// iOS WKWebView ignores `width=<N>` for visual scaling when `initial-scale` is also set
    /// (the old `width=1920, initial-scale=1` combination laid the page out at 1920 CSS px but
    /// displayed it at 1:1, so only the top-left slice was visible). It also clamps its own
    /// shrink-to-fit zoom at 0.25, which is not enough for a 1920 px layout on a phone.
    ///
    /// The fix sets the zoom explicitly to `deviceCSSWidth / layoutWidth` and mirrors it into
    /// `minimum-scale`, so the first load is already fitted. Re-applying the same meta content
    /// is a no-op; when the visual viewport width changes (rotation) the scale is recomputed
    /// and WebKit re-fits. Pinch-zoom stays native because the value only changes when the
    /// device width changes, not when the user zooms.
    static func desktopViewportUserScript(layoutWidth: Int) -> WKUserScript {
        let source = """
        (function() {
          var layoutWidth = \(layoutWidth);
          function deviceWidth() {
            var viewport = window.visualViewport;
            var scale = viewport && viewport.scale ? viewport.scale : 1;
            var width = (window.innerWidth || 0) * scale;
            if (!(width > 0)) {
              width = (window.screen && window.screen.width) || 0;
            }
            if (!(width > 0)) {
              width = document.documentElement.clientWidth || 0;
            }
            return width;
          }
          function viewportContent() {
            var fit = layoutWidth > 0 ? deviceWidth() / layoutWidth : 1;
            if (!(fit > 0) || !isFinite(fit)) { fit = 1; }
            var maximum = Math.max(5, fit);
            return 'width=' + layoutWidth +
              ', initial-scale=' + fit +
              ', minimum-scale=' + fit +
              ', maximum-scale=' + maximum +
              ', user-scalable=yes';
          }
          function viewportMetas() {
            var metas = document.querySelectorAll('meta[name="viewport"]');
            if (metas.length === 0) {
              var meta = document.createElement('meta');
              meta.setAttribute('name', 'viewport');
              (document.head || document.documentElement).appendChild(meta);
              metas = [meta];
            }
            return metas;
          }
          function apply() {
            try {
              var content = viewportContent();
              var metas = viewportMetas();
              for (var i = 0; i < metas.length; i++) {
                if (metas[i].getAttribute('content') !== content) {
                  metas[i].setAttribute('content', content);
                }
              }
            } catch (error) {}
          }
          apply();
          document.addEventListener('DOMContentLoaded', apply);
          window.addEventListener('load', apply);
          window.addEventListener('resize', apply);
          window.addEventListener('orientationchange', apply);
          new MutationObserver(apply).observe(document.documentElement, {
            childList: true,
            subtree: true,
            attributes: true,
            attributeFilter: ['content']
          });
        })();
        """
        return WKUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    // MARK: - Saved web credentials

    /// Handles the credential script's lookup/submit messages. The host comes from the actual
    /// top-level URL, never from the page-supplied payload, so a page cannot request another
    /// site's saved password. Nothing here is written to diagnostics or logs.
    func handleCredentialMessage(_ body: [String: Any]) {
        guard let store = credentialStore,
              !isPrivate,
              remembersPasswords(),
              (isActiveTab?() ?? true),
              let url = webView.url,
              let host = Self.credentialHost(for: url),
              let type = body["type"] as? String else { return }

        switch type {
        case "lookup":
            guard let credential = store.credential(for: host) else { return }
            let prompt = CredentialPrompt(kind: .fill, host: host, username: credential.username)
            onCredentialPrompt?(prompt) { [weak self] approved in
                guard approved, let self else { return }
                self.fill(credential)
            }

        case "submit":
            guard let username = body["username"] as? String,
                  let password = body["password"] as? String else { return }
            let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUsername.isEmpty, !password.isEmpty else { return }
            if let existing = store.credential(for: host),
               existing.username == trimmedUsername,
               existing.password == password {
                return
            }
            let declinedKey = host + "|" + trimmedUsername
            guard !declinedSaveKeys.contains(declinedKey) else { return }
            let prompt = CredentialPrompt(kind: .save, host: host, username: trimmedUsername)
            onCredentialPrompt?(prompt) { [weak self] approved in
                guard let self else { return }
                guard approved else {
                    self.declinedSaveKeys.insert(declinedKey)
                    return
                }
                do {
                    try store.save(host: host, username: trimmedUsername, password: password)
                } catch {
                    return
                }
                self.onCredentialSaved?(host)
            }

        default:
            break
        }
    }

    private func fill(_ credential: SavedCredential) {
        let username = Self.javascriptStringLiteral(credential.username)
        let password = Self.javascriptStringLiteral(credential.password)
        let script = "window.__cfCredentialFill ? window.__cfCredentialFill(\(username), \(password)) : false;"
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            Task { @MainActor in
                guard let self, (result as? Bool) == true else { return }
                self.onCredentialFilled?(credential.host)
            }
        }
    }

    /// Only HTTPS sites can use saved credentials. Plain HTTP is additionally allowed for the
    /// local test server (loopback) so the developer login page can exercise the flow.
    nonisolated static func credentialHost(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        switch url.scheme?.lowercased() {
        case "https":
            return host
        case "http" where host == "localhost" || host == "127.0.0.1" || host == "::1":
            return host
        default:
            return nil
        }
    }

    /// Produces a valid JavaScript string literal via JSON escaping. Used only for the fill call.
    nonisolated static func javascriptStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let literal = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return literal
    }

    /// Developer test-page access is a runtime switch, but only ever enabled in DEBUG builds.
    func updateLocalTestAccess(enabled: Bool) {
        var policy = navigationPolicy
        policy.allowsLocalTestPages = enabled && FeatureFlags.localTestServerEnabled
        navigationPolicy = policy
    }

    #if DEBUG
    /// Debug-only hook used by the local-game smoke-test launch argument. Never available in
    /// Release builds.
    func applyDebugNavigationPolicy(_ policy: NavigationPolicy) {
        guard FeatureFlags.localTestServerEnabled else { return }
        navigationPolicy = policy
    }
    #endif

    var hasLoadedPage: Bool {
        hasCommittedPage
    }

    /// Title to show in tab UI: live page title first, restored metadata second.
    var displayTitle: String {
        let live = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !live.isEmpty { return live }
        let restored = restoredTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !restored.isEmpty { return restored }
        return restoredURL?.host ?? ""
    }

    /// Metadata shown while a restored tab has not been loaded yet.
    var displayURL: URL? {
        currentURL ?? restoredURL
    }

    /// Applies cold-start metadata without touching the network. `resumeRestoredPageIfNeeded()`
    /// performs the actual load when the user first activates the tab.
    func applyRestoredMetadata(url: URL, title: String, lastVisitedAt: Date) {
        restoredURL = url
        pendingRestoredURL = url
        restoredTitle = title
        self.lastVisitedAt = lastVisitedAt
        currentURL = url
        currentHost = url.host
    }

    /// Loads the persisted URL exactly once. Cold-start restoration is allowed to reload the
    /// page; ordinary tab switches never do.
    @discardableResult
    func resumeRestoredPageIfNeeded() -> Bool {
        guard let url = pendingRestoredURL, isShowingBlankPage else { return false }
        pendingRestoredURL = nil
        loadURL(url)
        return true
    }

    var pendingExternalHost: String {
        guard let url = pendingExternalURL else { return "" }
        return url.host ?? (url.scheme ?? "外部链接")
    }

    var isShowingBlankPage: Bool {
        sessionEnded || webView.url == nil || webView.url?.absoluteString == "about:blank"
    }

    // MARK: - Navigation

    /// Loads an arbitrary URL. NavigationPolicy still gates the navigation; no URL is
    /// hard-coded into the browser session.
    func loadURL(_ url: URL) {
        sessionEnded = false
        suppressNavigationEvents = false
        hasRequestedInitialLoad = true
        restoredURL = nil
        pendingRestoredURL = nil
        restoredTitle = ""
        webView.stopLoading()
        pendingExternalURL = nil
        lastNavigationFailure = nil
        loadGeneration += 1
        mediaDetector.clearFrames(reason: "user-navigation")
        runtimeMonitor.reset(reason: "user-navigation")
        webView.load(URLRequest(
            url: url,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: 60
        ))
    }

    func reload() {
        guard let url = webView.url else { return }
        sessionEnded = false
        suppressNavigationEvents = false
        hasRequestedInitialLoad = true
        pendingExternalURL = nil
        lastNavigationFailure = nil
        loadGeneration += 1
        mediaDetector.clearFrames(reason: "user-reload")
        runtimeMonitor.reset(reason: "user-reload")
        webView.reload()
        _ = url
    }

    func stop() {
        webView.stopLoading()
    }

    @discardableResult
    func goBack() -> Bool {
        guard canGoBack else { return false }
        suppressNavigationEvents = false
        return webView.goBack() != nil
    }

    @discardableResult
    func goForward() -> Bool {
        guard canGoForward else { return false }
        suppressNavigationEvents = false
        return webView.goForward() != nil
    }

    /// Keeps the API surface browser-like while preserving WebKit website data.
    func resetToBlank() {
        suppressNavigationEvents = true
        sessionEnded = true
        hasRequestedInitialLoad = false
        webView.stopLoading()
        pendingExternalURL = nil
        lastNavigationFailure = nil
        hasCommittedPage = false
        isLoading = false
        currentURL = nil
        currentHost = nil
        pageTitle = ""
        loadGeneration += 1
        mediaDetector.clearFrames(reason: "user-exit")
        runtimeMonitor.reset(reason: "user-exit")
        mediaDetector.stopPolling()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    /// Called on foreground only to refresh observations. It never reloads.
    func verifyExistingPageOnForeground() {
        guard !isShowingBlankPage else { return }
        mediaDetector.refreshNow()
    }

    // MARK: - Delegate callbacks

    func handleNavigationStarted() {
        guard !suppressNavigationEvents else { return }
        isLoading = true
        hasCommittedPage = false
        lastNavigationFailure = nil
        pendingScrollDown = nil
        pendingScrollSince = nil
        hasUserScrolled = false
        setScrollingDown(false)
        setAtTop(true)
        mediaDetector.clearFrames(reason: "navigation-started")
        runtimeMonitor.reset(reason: "navigation-started")
        onEvent?(.loadStarted)
    }

    func handleNavigationCommitted() {
        guard !suppressNavigationEvents else { return }
        hasCommittedPage = true
        isLoading = true
        currentHost = webView.url?.host
        onEvent?(.navigationCommitted(host: currentHost))
    }

    func handleNavigationFinished() {
        guard !suppressNavigationEvents else { return }
        isLoading = false
        hasCommittedPage = true
        lastNavigationFailure = nil
        lastVisitedAt = now()
        currentHost = webView.url?.host
        mediaDetector.refreshNow()
        onEvent?(.loadFinished(host: currentHost))
    }

    func handleNavigationFailure(error: Error, isProvisional: Bool) {
        guard !suppressNavigationEvents else { return }
        let nsError = error as NSError
        let failure = BrowserNavigationFailure(
            code: nsError.code,
            message: PrivacyRedactor.redact(nsError.localizedDescription),
            host: webView.url?.host,
            isTLSError: TLSErrorClassifier.isTLSFailure(domain: nsError.domain, code: nsError.code),
            isCancelled: nsError.code == NSURLErrorCancelled,
            isProvisional: isProvisional
        )
        isLoading = false
        guard !failure.isCancelled else { return }
        lastNavigationFailure = failure
        hasCommittedPage = false
        onEvent?(.navigationFailed(failure))
    }

    func handleWebContentProcessTermination() {
        guard !suppressNavigationEvents else { return }
        webContentTerminatedCount += 1
        isLoading = false
        hasCommittedPage = false
        mediaDetector.clearFrames(reason: "webcontent-terminated")
        runtimeMonitor.reset(reason: "webcontent-terminated")
        hasRequestedInitialLoad = true
        sessionEnded = false
        onEvent?(.webContentProcessTerminated)
    }

    func recordTLSChallenge(host: String) {
        onEvent?(.tlsChallenge(host: host))
    }

    func recordRedirect(host: String?) {
        onEvent?(.redirect(host: host))
    }

    func recordBlockedNavigation(url: URL?, reason: NavigationBlockReason) {
        onEvent?(.blockedNavigation(host: url?.host, reason: reason))
    }

    func recordHTTPError(status: Int, host: String?) {
        onEvent?(.httpError(status: status, host: host))
    }

    func recordMediaCaptureDenied(host: String?) {
        onEvent?(.mediaCaptureDenied(host: host))
    }

    func recordDownloadStarted(response: URLResponse) {
        onEvent?(.downloadStarted(filename: response.suggestedFilename ?? "download"))
    }

    func registerDownload(_ download: WKDownload) {
        downloadManager.register(download: download)
    }

    // MARK: - External links

    /// External schemes are never executed inside WebKit. http(s)/mailto/tel are queued for
    /// an explicit user confirmation, then opened by the system.
    func requestExternalOpen(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              ["https", "http", "mailto", "tel", "sms", "facetime", "facetime-audio"].contains(scheme) else {
            recordBlockedNavigation(url: url, reason: .unsafeScheme)
            return
        }
        pendingExternalURL = url
        onEvent?(.externalURLRequested(host: url.host))
    }

    func confirmExternalOpen() {
        guard let url = pendingExternalURL else { return }
        pendingExternalURL = nil
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            guard !success else { return }
            Task { @MainActor in
                self?.onEvent?(.externalOpenFailed)
            }
        }
    }

    func cancelExternalOpen() {
        pendingExternalURL = nil
    }

    // MARK: - New windows / tabs

    func handleCreateWindow(
        configuration: WKWebViewConfiguration,
        navigationAction: WKNavigationAction
    ) -> WKWebView? {
        onCreateWindow?(configuration, navigationAction)
    }

    func requestClose() {
        onCloseWindow?(self)
    }

    // MARK: - Teardown (tests / explicit exit)

    func tearDown() {
        guard !isClosed else { return }
        isClosed = true
        cookieStore.stop()
        if credentialHandler != nil {
            configuration.userContentController.removeScriptMessageHandler(
                forName: CredentialScriptHandler.messageHandlerName
            )
            credentialHandler = nil
        }
        onCredentialPrompt = nil
        onCredentialSaved = nil
        onCredentialFilled = nil
        isActiveTab = nil
        declinedSaveKeys.removeAll()
        mediaDetector.shutdown()
        runtimeMonitor.shutdown()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        titleObservation = nil
        urlObservation = nil
        navigationObservation = nil
        backForwardObservation = nil
        progressObservation = nil
        securityObservation = nil
        contentSizeObservation = nil
        contentInsetObservation = nil
        objectWillChangeObservation = nil
        onEvent = nil
        onCreateWindow = nil
        onCloseWindow = nil
        onAnyChange = nil
    }

    // MARK: - KVO

    private func observePageFit() {
        contentSizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updatePageFit() }
        }
        contentInsetObservation = webView.scrollView.observe(\.contentInset, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updatePageFit() }
        }
    }

    private func updatePageFit() {
        let scrollView = webView.scrollView
        // Compare the document height with the full screen, not the current web-view frame:
        // after we reserve the bottom safe area the frame shrinks and would otherwise flip
        // the classification back to "scrollable" immediately.
        let referenceHeight = max(
            scrollView.bounds.height,
            webView.window?.bounds.height ?? 0
        )
        guard scrollView.contentSize.height > 0, referenceHeight > 0 else {
            setPageFitsOneScreen(false)
            return
        }
        setPageFitsOneScreen(scrollView.contentSize.height <= referenceHeight + 2)
    }

    private func setPageFitsOneScreen(_ value: Bool) {
        guard pageFitsOneScreen != value else { return }
        pageFitsOneScreen = value
    }

    private func observeScrollDirection() {
        scrollObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            let y = scrollView.contentOffset.y
            let top = -scrollView.adjustedContentInset.top
            let velocity = scrollView.panGestureRecognizer.velocity(in: scrollView).y
            Task { @MainActor in
                guard let self else { return }
                self.lastScrollOffsetY = y
                if scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking {
                    self.hasUserScrolled = true
                }
                self.setAtTop(!self.hasUserScrolled || y <= top + 4)
                if y <= top + 4 {
                    self.pendingScrollDown = nil
                    self.pendingScrollSince = nil
                    self.setScrollingDown(false)
                    return
                }
                let candidate: Bool?
                if velocity < -150 {
                    candidate = true
                } else if velocity > 150 {
                    candidate = false
                } else {
                    candidate = nil
                }
                if candidate != self.pendingScrollDown {
                    self.pendingScrollDown = candidate
                    self.pendingScrollSince = candidate == nil ? nil : Date()
                }
                if let candidate,
                   let since = self.pendingScrollSince,
                   Date().timeIntervalSince(since) > 0.12 {
                    self.pendingScrollDown = nil
                    self.pendingScrollSince = nil
                    self.setScrollingDown(candidate)
                }
            }
        }
    }

    private func setScrollingDown(_ value: Bool) {
        guard isScrollingDown != value else { return }
        isScrollingDown = value
    }

    private func setAtTop(_ value: Bool) {
        guard isAtTop != value else { return }
        isAtTop = value
    }

    func resetScrollDirection() {
        lastScrollOffsetY = webView.scrollView.contentOffset.y
        hasUserScrolled = false
        setScrollingDown(false)
        setAtTop(true)
    }

    private func observeWebView() {
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            let title = webView.title ?? ""
            Task { @MainActor in
                guard let self else { return }
                self.pageTitle = String(title.prefix(120))
                self.onEvent?(.titleChanged)
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            let url = webView.url
            let host = url?.host
            Task { @MainActor in
                guard let self else { return }
                self.currentURL = url
                self.currentHost = host
            }
        }
        navigationObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] webView, _ in
            let value = webView.canGoBack
            Task { @MainActor in
                self?.canGoBack = value
            }
        }
        backForwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] webView, _ in
            let value = webView.canGoForward
            Task { @MainActor in
                self?.canGoForward = value
            }
        }
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            let value = webView.estimatedProgress
            Task { @MainActor in
                self?.estimatedProgress = value
            }
        }
        securityObservation = webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] webView, _ in
            let value = webView.hasOnlySecureContent
            Task { @MainActor in
                self?.hasOnlySecureContent = value
            }
        }
    }
}

enum TLSErrorClassifier {
    static let tlsErrorCodes: Set<Int> = [
        NSURLErrorSecureConnectionFailed,
        NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected,
        NSURLErrorClientCertificateRequired,
        NSURLErrorAppTransportSecurityRequiresSecureConnection
    ]

    static func isTLSFailure(domain: String, code: Int) -> Bool {
        domain == NSURLErrorDomain && tlsErrorCodes.contains(code)
    }

    static func userMessage(for failure: BrowserNavigationFailure) -> String {
        if failure.isTLSError {
            return "TLS/证书校验失败。App 使用系统默认校验并已拒绝连接，不会忽略证书错误。"
        }
        switch failure.code {
        case NSURLErrorNotConnectedToInternet:
            return "设备当前没有网络连接。"
        case NSURLErrorTimedOut:
            return "页面加载超时。"
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
            return "无法连接官方服务器。"
        case NSURLErrorNetworkConnectionLost:
            return "网络连接已断开。"
        case NSURLErrorCancelled:
            return "加载已取消。"
        default:
            return "页面加载失败（错误码 \(failure.code)）。"
        }
    }
}
