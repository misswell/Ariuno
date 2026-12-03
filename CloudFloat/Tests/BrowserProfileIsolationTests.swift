import UIKit
import WebKit
import XCTest
@testable import Ariuno

/// Proves that WebKit's native per-identifier data stores keep cookies, localStorage and
/// IndexedDB isolated between profiles, survive a store re-open, and can be cleared per
/// profile. Local loopback pages are used; no real account is involved.
@MainActor
final class BrowserProfileIsolationTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var managers: [BrowserProfileManager] = []
    private var dataStoreIDs: [UUID] = []
    private var server: LocalHTTPServer?
    private var window: UIWindow?

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AriunoIsolation-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        suiteName = "CloudFloatTests.Isolation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        managers.forEach { $0.allTabManagers.forEach { $0.shutdown() } }
        managers.removeAll()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        server?.stop()
        server = nil
        if !dataStoreIDs.isEmpty {
            let cleanup = expectation(description: "remove test data stores")
            cleanup.expectedFulfillmentCount = dataStoreIDs.count
            for identifier in dataStoreIDs {
                WKWebsiteDataStore.remove(forIdentifier: identifier) { _ in
                    cleanup.fulfill()
                }
            }
            wait(for: [cleanup], timeout: 10)
        }
        try? FileManager.default.removeItem(at: tempDirectory)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        tempDirectory = nil
        dataStoreIDs.removeAll()
        super.tearDown()
    }

    private func makeStore() -> BrowserProfileStore {
        BrowserProfileStore(baseDirectory: tempDirectory, defaults: defaults)
    }

    @discardableResult
    private func makeManager(
        navigationPolicy: NavigationPolicy = NavigationPolicy(),
        inPageControlEnabled: Bool = true
    ) -> BrowserProfileManager {
        var configuration = BrowserProfileManager.Configuration()
        configuration.userDefaults = defaults
        configuration.navigationPolicy = navigationPolicy
        configuration.inPageControlEnabled = inPageControlEnabled
        configuration.downloadManager = DownloadManager(
            downloadsDirectory: tempDirectory.appendingPathComponent("Downloads")
        )
        let manager = BrowserProfileManager(
            store: makeStore(),
            configuration: configuration,
            removeWebsiteData: { _ in },
            webViewReleaseDelay: 0
        )
        managers.append(manager)
        return manager
    }

    // MARK: - Data store identity

    func testNormalTabsShareOneStorePerProfileAndDifferAcrossProfiles() throws {
        let manager = makeManager()
        let a = try manager.createProfile(name: "A")
        let aTabManager = manager.activeRuntime.tabManager
        let aFirst = aTabManager.activeSession
        let aSecond = aTabManager.createTab()

        XCTAssertTrue(
            aFirst.webView.configuration.websiteDataStore
                === aSecond.webView.configuration.websiteDataStore
        )
        XCTAssertEqual(aFirst.webView.configuration.websiteDataStore.identifier, a.id)
        XCTAssertEqual(aSecond.profileID, a.id)

        let b = try manager.createProfile(name: "B")
        let bFirst = manager.activeRuntime.tabManager.activeSession
        XCTAssertEqual(bFirst.webView.configuration.websiteDataStore.identifier, b.id)
        XCTAssertFalse(
            aFirst.webView.configuration.websiteDataStore
                === bFirst.webView.configuration.websiteDataStore
        )

        // Private tabs share one ephemeral store inside a profile, never across profiles.
        let aPrivate = aTabManager.createTab(isPrivate: true)
        XCTAssertTrue(
            aPrivate.webView.configuration.websiteDataStore === aTabManager.privateDataStore
        )
        XCTAssertFalse(
            aPrivate.webView.configuration.websiteDataStore
                === manager.activeRuntime.tabManager.privateDataStore
        )
        dataStoreIDs.append(contentsOf: [a.id, b.id])
    }

    func testPopupConfigurationInheritsProfileStoreAndPrivacy() throws {
        let manager = makeManager()
        let profile = try manager.createProfile(name: "A")
        let tabManager = manager.activeRuntime.tabManager

        let popup = tabManager.createTabWithInjectedConfiguration(
            configuration: WKWebViewConfiguration(),
            isPrivate: false
        )
        XCTAssertEqual(popup.profileID, profile.id)
        XCTAssertEqual(
            popup.webView.configuration.websiteDataStore.identifier,
            profile.id
        )

        let privatePopup = tabManager.createTabWithInjectedConfiguration(
            configuration: WKWebViewConfiguration(),
            isPrivate: true
        )
        XCTAssertTrue(privatePopup.isPrivate)
        XCTAssertTrue(
            privatePopup.webView.configuration.websiteDataStore
                === tabManager.privateDataStore
        )
        XCTAssertFalse(
            privatePopup.webView.configuration.websiteDataStore.isPersistent
        )
        dataStoreIDs.append(profile.id)
    }

    func testTargetBlankPopupInheritsNonDefaultProfile() async throws {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw IsolationTestError.missingTestPages
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        self.server = server
        let window = try makeWindow()
        self.window = window

        var policy = NavigationPolicy()
        policy.allowsLocalTestPages = true
        policy.localTestPorts = [Int(port)]
        let manager = makeManager(navigationPolicy: policy, inPageControlEnabled: false)
        let profile = try manager.createProfile(name: "A")
        let tabManager = manager.activeRuntime.tabManager
        let main = tabManager.activeSession
        attach(main.webView, to: window, frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        dataStoreIDs.append(profile.id)

        let url = try XCTUnwrap(
            URL(string: "http://127.0.0.1:\(port)/login-popup.html?auto=1")
        )
        main.loadURL(url)
        try await waitUntil(timeout: 25) {
            tabManager.sessions.count == 2
        }

        let popup = try XCTUnwrap(tabManager.sessions.last)
        XCTAssertEqual(popup.profileID, profile.id)
        XCTAssertFalse(popup.isPrivate)
        XCTAssertEqual(
            popup.webView.configuration.websiteDataStore.identifier,
            profile.id
        )
        XCTAssertTrue(tabManager.sessions.first === main)
        XCTAssertNotEqual(popup.id, main.id)
    }

    func testDataStoreIdentifierSurvivesManagerRelaunch() throws {
        let first = makeManager()
        let profile = try first.createProfile(name: "A")
        let firstIdentifier = first.activeRuntime.websiteDataStore.identifier
        XCTAssertEqual(firstIdentifier, profile.id)

        let relaunched = makeManager()
        let runtime = relaunched.runtime(for: profile)
        XCTAssertEqual(runtime.websiteDataStore.identifier, firstIdentifier)
        dataStoreIDs.append(profile.id)
    }

    // MARK: - Cookies

    func testCookiesAreIsolatedAndClearIsScoped() async {
        let idA = UUID()
        let idB = UUID()
        dataStoreIDs.append(contentsOf: [idA, idB])
        let storeA = WKWebsiteDataStore(forIdentifier: idA)
        let storeB = WKWebsiteDataStore(forIdentifier: idB)
        let domain = "\(UUID().uuidString.prefix(8).lowercased()).example.com"

        await setCookie(makeCookie(domain: domain, value: "A"), in: storeA)
        await setCookie(makeCookie(domain: domain, value: "B"), in: storeB)

        let cookiesA = await allCookies(in: storeA)
        let cookiesB = await allCookies(in: storeB)
        XCTAssertEqual(cookiesA.first(where: { $0.name == "cf_profile_probe" })?.value, "A")
        XCTAssertEqual(cookiesB.first(where: { $0.name == "cf_profile_probe" })?.value, "B")
        XCTAssertFalse(
            cookiesB.contains(where: { $0.name == "cf_profile_probe" && $0.value == "A" })
        )

        await removeData(from: storeA, types: [WKWebsiteDataTypeCookies])

        let clearedA = await allCookies(in: storeA)
        let untouchedB = await allCookies(in: storeB)
        XCTAssertFalse(clearedA.contains(where: { $0.name == "cf_profile_probe" }))
        XCTAssertEqual(
            untouchedB.first(where: { $0.name == "cf_profile_probe" })?.value,
            "B"
        )
    }

    func testCookiesSurviveDataStoreRecreationForBothProfiles() async {
        let idA = UUID()
        let idB = UUID()
        dataStoreIDs.append(contentsOf: [idA, idB])
        let domainA = "\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let domainB = "\(UUID().uuidString.prefix(8).lowercased()).example.com"
        // Keep the writers alive: WKWebsiteDataStore(forIdentifier:) is process-scoped, and a
        // temporary wrapper must not be the only handle while the write settles.
        let storeA = WKWebsiteDataStore(forIdentifier: idA)
        let storeB = WKWebsiteDataStore(forIdentifier: idB)
        await setCookie(makeCookie(domain: domainA, value: "persisted-A"), in: storeA)
        await setCookie(makeCookie(domain: domainB, value: "persisted-B"), in: storeB)

        let reopenedA = WKWebsiteDataStore(forIdentifier: idA)
        let reopenedB = WKWebsiteDataStore(forIdentifier: idB)
        // A fresh WKWebsiteDataStore handle can observe the persisted cookies slightly after
        // creation while WebKit finishes its store hand-off.
        let persistedA = await waitForCookie(value: "persisted-A", in: reopenedA)
        let persistedB = await waitForCookie(value: "persisted-B", in: reopenedB)
        XCTAssertTrue(persistedA)
        XCTAssertTrue(persistedB)

        let cookiesA = await allCookies(in: reopenedA)
        XCTAssertFalse(
            cookiesA.contains(where: { $0.value == "persisted-B" }),
            "profile A must not see profile B's cookie"
        )
    }

    private func waitForCookie(
        value: String,
        in store: WKWebsiteDataStore,
        timeout: TimeInterval = 5
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let cookies = await allCookies(in: store)
            if cookies.contains(where: {
                $0.name == "cf_profile_probe" && $0.value == value
            }) {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    // MARK: - localStorage / IndexedDB

    func testTabsInTheSameProfileShareWebsiteData() async throws {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw IsolationTestError.missingTestPages
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        self.server = server
        let window = try makeWindow()
        self.window = window

        let manager = makeManager()
        let profile = try manager.createProfile(name: "A")
        dataStoreIDs.append(profile.id)
        let store = try XCTUnwrap(
            manager.loadedRuntime(forProfileID: profile.id)?.websiteDataStore
        )
        let first = makeWebView(dataStore: store)
        let second = makeWebView(dataStore: store)
        attach(first, to: window, frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        attach(second, to: window, frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let url = try XCTUnwrap(
            URL(string: "http://127.0.0.1:\(port)/profile-storage-probe.html")
        )

        focus(first, in: window)
        try await loadPage(url, in: first)
        let wrote = try await evaluate(
            "window.__cfProfileProbe.writeLocal('shared')",
            in: first
        ) as? String
        XCTAssertEqual(wrote, "shared")

        focus(second, in: window)
        try await loadPage(url, in: second)
        let read = try await evaluate(
            "window.__cfProfileProbe.readLocal()",
            in: second
        ) as? String
        XCTAssertEqual(read, "shared", "same-profile tabs must share localStorage")
    }

    func testLocalStorageAndIndexedDBAreIsolatedAndClearedPerProfile() async throws {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw IsolationTestError.missingTestPages
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        self.server = server
        let window = try makeWindow()
        self.window = window

        let manager = makeManager()
        let a = try manager.createProfile(name: "A")
        let b = try manager.createProfile(name: "B")
        dataStoreIDs.append(contentsOf: [a.id, b.id])
        let storeA = try XCTUnwrap(manager.loadedRuntime(forProfileID: a.id)?.websiteDataStore)
        let storeB = try XCTUnwrap(manager.loadedRuntime(forProfileID: b.id)?.websiteDataStore)

        // Use the exact data stores owned by the profile runtimes. The runtime tab tests
        // separately prove each normal tab is created with these stores.
        let webViewA = makeWebView(dataStore: storeA)
        let webViewB = makeWebView(dataStore: storeB)
        attach(webViewA, to: window, frame: CGRect(x: 0, y: 0, width: 390, height: 600))

        let url = try XCTUnwrap(
            URL(string: "http://127.0.0.1:\(port)/profile-storage-probe.html")
        )

        focus(webViewA, in: window)
        try await loadPage(url, in: webViewA)
        let wroteLocalA = try await evaluate(
            "window.__cfProfileProbe.writeLocal('A')",
            in: webViewA
        ) as? String
        XCTAssertEqual(wroteLocalA, "A")
        _ = try await evaluate(
            "window.__cfProfileProbe.writeIDB('A')",
            in: webViewA
        )
        try await waitForProbeResult("done:A", in: webViewA)

        // Profile B starts with empty localStorage and IndexedDB.
        attach(webViewB, to: window, frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        focus(webViewB, in: window)
        try await loadPage(url, in: webViewB)
        let emptyLocalB = try await evaluate(
            "window.__cfProfileProbe.readLocal()",
            in: webViewB
        ) as? String
        XCTAssertEqual(emptyLocalB, "")
        _ = try await evaluate(
            "window.__cfProfileProbe.readIDB()",
            in: webViewB
        )
        try await waitForProbeResult("done:", in: webViewB)

        let wroteLocalB = try await evaluate(
            "window.__cfProfileProbe.writeLocal('B')",
            in: webViewB
        ) as? String
        XCTAssertEqual(wroteLocalB, "B")
        _ = try await evaluate(
            "window.__cfProfileProbe.writeIDB('B')",
            in: webViewB
        )
        try await waitForProbeResult("done:B", in: webViewB)

        // Re-opening A keeps its own values and never sees B's.
        focus(webViewA, in: window)
        try await loadPage(url, in: webViewA)
        let reopenedLocalA = try await evaluate(
            "window.__cfProfileProbe.readLocal()",
            in: webViewA
        ) as? String
        XCTAssertEqual(reopenedLocalA, "A")
        _ = try await evaluate(
            "window.__cfProfileProbe.readIDB()",
            in: webViewA
        )
        try await waitForProbeResult("done:A", in: webViewA)

        // Clearing A's website data must not touch B.
        await removeData(
            from: storeA,
            types: [
                WKWebsiteDataTypeCookies,
                WKWebsiteDataTypeLocalStorage,
                WKWebsiteDataTypeIndexedDBDatabases,
                WKWebsiteDataTypeDiskCache,
                WKWebsiteDataTypeMemoryCache
            ]
        )
        focus(webViewA, in: window)
        try await loadPage(url, in: webViewA)
        let clearedLocalA = try await evaluate(
            "window.__cfProfileProbe.readLocal()",
            in: webViewA
        ) as? String
        XCTAssertEqual(clearedLocalA, "")
        _ = try await evaluate(
            "window.__cfProfileProbe.readIDB()",
            in: webViewA
        )
        try await waitForProbeResult("done:", in: webViewA)

        focus(webViewB, in: window)
        try await loadPage(url, in: webViewB)
        let untouchedLocalB = try await evaluate(
            "window.__cfProfileProbe.readLocal()",
            in: webViewB
        ) as? String
        XCTAssertEqual(untouchedLocalB, "B")
        _ = try await evaluate(
            "window.__cfProfileProbe.readIDB()",
            in: webViewB
        )
        try await waitForProbeResult("done:B", in: webViewB)
    }

    // MARK: - Helpers

    private func makeCookie(domain: String, value: String) -> HTTPCookie {
        HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: "cf_profile_probe",
            .value: value,
            .expires: Date().addingTimeInterval(3_600)
        ])!
    }

    private func setCookie(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    private func allCookies(in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[HTTPCookie], Never>) in
            store.httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
    }

    private func removeData(from store: WKWebsiteDataStore, types: Set<String>) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }

    private func makeWindow() throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            throw IsolationTestError.noWindowScene
        }
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let root = UIViewController()
        root.view.backgroundColor = .black
        window.rootViewController = root
        window.makeKeyAndVisible()
        return window
    }

    private func makeWebView(dataStore: WKWebsiteDataStore) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        return WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: configuration
        )
    }

    private func loadPage(_ url: URL, in webView: WKWebView) async throws {
        webView.load(URLRequest(url: url))
        try await waitUntil(timeout: 25) {
            webView.url?.absoluteString == url.absoluteString && !webView.isLoading
        }
    }

    private func attach(_ webView: WKWebView, to window: UIWindow, frame: CGRect) {
        guard let root = window.rootViewController?.view else { return }
        webView.frame = frame
        root.addSubview(webView)
    }

    /// WKWebView suspends asynchronous page work when another web view covers it. Mirror the
    /// app's hidden-tab strategy: only the active web view is visible.
    private func focus(_ webView: WKWebView, in window: UIWindow) {
        guard let root = window.rootViewController?.view else { return }
        for case let candidate as WKWebView in root.subviews where candidate !== webView {
            candidate.removeFromSuperview()
        }
        if webView.superview !== root {
            root.addSubview(webView)
        } else {
            root.bringSubviewToFront(webView)
        }
        webView.frame = root.bounds
        // IndexedDB scheduling is tied to a visible, key window. Keep the test window key
        // while each profile's page performs storage work.
        window.makeKeyAndVisible()
    }

    private func load(_ url: URL, in session: BrowserSession) async throws {
        session.loadURL(url)
        try await waitUntil(timeout: 25) {
            session.hasLoadedPage
                && session.currentURL?.absoluteString == url.absoluteString
                && !session.isLoading
        }
    }

    private func evaluate(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value)
                }
            }
        }
    }

    private func waitForProbeResult(_ expected: String, in webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(15)
        var lastValue = "nil"
        while Date() < deadline {
            let value = try await evaluate(
                "localStorage.getItem('cf_profile_idb_state')",
                in: webView
            ) as? String
            lastValue = value ?? "nil"
            if value == expected { return }
            if value == "error" {
                XCTFail("IndexedDB probe reported an error")
                return
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let loads = try? await evaluate(
            "window.__cfProfileProbeLoads",
            in: webView
        ) as? Int
        let href = try? await evaluate(
            "location.href",
            in: webView
        ) as? String
        XCTFail(
            "Timed out waiting for IndexedDB result \(expected) "
                + "(last: \(lastValue), loads: \(String(describing: loads)), href: \(href ?? "nil"))"
        )
    }

    private func waitUntil(
        timeout: TimeInterval,
        interval: TimeInterval = 0.2,
        _ condition: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }
}

private enum IsolationTestError: LocalizedError {
    case missingTestPages
    case noWindowScene

    var errorDescription: String? {
        switch self {
        case .missingTestPages: return "TestPages resource missing"
        case .noWindowScene: return "No active UIWindowScene for isolation test"
        }
    }
}
