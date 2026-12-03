import XCTest
import WebKit
@testable import Ariuno

/// Profile-aware tab, scheduling, PiP-close and cleanup behavior at the coordinator level.
@MainActor
final class BrowserProfileTabTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var recentlyClosed: RecentlyClosedStore!
    private var coordinator: AppCoordinator!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AriunoProfileTabs-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        suiteName = "CloudFloatTests.ProfileTabs.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        recentlyClosed = RecentlyClosedStore(defaults: defaults)
    }

    override func tearDown() {
        coordinator?.shutdown()
        coordinator = nil
        try? FileManager.default.removeItem(at: tempDirectory)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        tempDirectory = nil
        recentlyClosed = nil
        super.tearDown()
    }

    private func makeProfileStore() -> BrowserProfileStore {
        BrowserProfileStore(baseDirectory: tempDirectory, defaults: defaults)
    }

    private func makeCoordinator(store: BrowserProfileStore? = nil) -> AppCoordinator {
        let created = AppCoordinator(
            settings: AppSettings(defaults: defaults),
            diagnostics: DiagnosticsStore(),
            recentlyClosed: recentlyClosed,
            tabPersistence: TabSessionStore(
                fileURL: tempDirectory.appendingPathComponent("tabs-v1.json"),
                debounce: 0
            ),
            profileStore: store ?? makeProfileStore(),
            userDefaults: defaults,
            removeProfileWebsiteData: { _ in }
        )
        coordinator = created
        return created
    }

    // MARK: - Tab isolation

    func testTabsAreIndependentAndWebViewsSurviveSwitching() throws {
        let app = makeCoordinator()
        let profileA = try app.createProfile(name: "崩铁 A", iconName: "gamecontroller")
        let sessionA = app.browser
        let managerA = app.tabs
        app.openURL(URL(string: "https://example.com/a")!)
        let webViewA = ObjectIdentifier(sessionA.webView)

        let profileB = try app.createProfile(name: "崩铁 B", iconName: "flame")
        let sessionB = app.browser
        XCTAssertNotEqual(sessionA.id, sessionB.id)
        XCTAssertFalse(managerA.sessions.contains(where: { $0.id == sessionB.id }))

        XCTAssertTrue(app.switchProfile(id: profileA.id))
        XCTAssertTrue(app.browser === sessionA)
        XCTAssertTrue(app.tabs === managerA)
        XCTAssertEqual(ObjectIdentifier(app.browser.webView), webViewA)
        XCTAssertFalse(app.tabs.sessions.contains(where: { $0.id == sessionB.id }))
        XCTAssertEqual(app.browser.loadGeneration, 1, "switching back must not reload the page")

        XCTAssertTrue(app.switchProfile(id: profileB.id))
        XCTAssertTrue(app.browser === sessionB)
        XCTAssertEqual(app.profileManager.allSessions.count, 3)
    }

    func testDifferentProfilesCanOpenTheSameURL() throws {
        let app = makeCoordinator()
        let profileA = try app.createProfile(name: "A")
        let sessionA = app.browser
        let url = URL(string: "https://example.com/same-page")!
        app.openURL(url)

        let profileB = try app.createProfile(name: "B")
        let sessionB = app.browser
        app.openURL(url)

        XCTAssertNotEqual(sessionA.id, sessionB.id)
        XCTAssertNotEqual(
            ObjectIdentifier(sessionA.webView),
            ObjectIdentifier(sessionB.webView)
        )
        XCTAssertEqual(sessionA.loadGeneration, 1)
        XCTAssertEqual(sessionB.loadGeneration, 1)
        XCTAssertEqual(sessionA.profileID, profileA.id)
        XCTAssertEqual(sessionB.profileID, profileB.id)
    }

    func testCreatingTabBelongsToActiveProfile() throws {
        let app = makeCoordinator()
        let profileA = try app.createProfile(name: "A")
        let newTab = app.tabs.createTab(url: URL(string: "https://example.com/new")!)
        XCTAssertEqual(newTab.profileID, profileA.id)

        let profileB = try app.createProfile(name: "B")
        app.createTab(url: URL(string: "https://example.com/b")!)
        let tabB = app.browser
        XCTAssertEqual(tabB.profileID, profileB.id)
        XCTAssertFalse(app.profileManager.tabManager(forProfileID: profileA.id)!
            .sessions.contains(where: { $0.id == tabB.id }))
    }

    func testNewProfileUsesLatestGlobalDesktopSettings() throws {
        let app = makeCoordinator()
        app.settings.requestDesktopSite = true
        app.settings.desktopViewportWidth = 1440

        _ = try app.createProfile(name: "A")

        XCTAssertTrue(app.browser.desktopModeEnabled)
        XCTAssertEqual(app.browser.desktopViewportWidth, 1440)
    }

    // MARK: - Media scheduling

    func testOnlyActiveProfileAndPiPSourcePoll() throws {
        let app = makeCoordinator()
        _ = try app.createProfile(name: "A")
        let sessionA = app.browser
        app.openURL(URL(string: "https://example.com/a")!)

        _ = try app.createProfile(name: "B")
        let sessionB = app.browser
        app.openURL(URL(string: "https://example.com/b")!)
        app.handleScenePhase(.active)

        XCTAssertTrue(sessionB.mediaDetector.isPolling)
        XCTAssertFalse(sessionA.mediaDetector.isPolling)
        XCTAssertEqual(app.activelyPollingTabCount, 1)

        enterPiP(on: sessionA, in: app)
        app.handleScenePhase(.active)

        XCTAssertEqual(app.pipManager.activePiPTabID, sessionA.id)
        XCTAssertTrue(sessionB.mediaDetector.isPolling, "当前账户活动标签继续探测")
        XCTAssertTrue(sessionA.mediaDetector.isPolling, "后台账户的 PiP 来源保留必要探测")
        XCTAssertEqual(app.activelyPollingTabCount, 2)

        let defaultSession = app.profileManager
            .tabManager(forProfileID: BrowserProfile.defaultID)!
            .activeSession
        XCTAssertFalse(defaultSession.mediaDetector.isPolling)
    }

    // MARK: - PiP across profiles

    func testPiPSourceSurvivesProfileSwitchAndDeferredCloseRoutesBack() throws {
        let app = makeCoordinator()
        let profileA = try app.createProfile(name: "A")
        let sessionA = app.browser
        app.openURL(URL(string: "https://example.com/a")!)
        enterPiP(on: sessionA, in: app)

        let profileB = try app.createProfile(name: "B")
        let sessionB = app.browser
        XCTAssertEqual(app.pipManager.activePiPTabID, sessionA.id)
        XCTAssertFalse(sessionA.isClosed)
        XCTAssertTrue(
            app.profileManager.tabManager(forProfileID: profileA.id)!
                .sessions.contains(where: { $0.id == sessionA.id })
        )
        XCTAssertTrue(app.browser === sessionB)

        XCTAssertEqual(app.closeTab(sessionA, force: true), .closed)
        XCTAssertTrue(app.pipManager.pendingCloseTabIDs.contains(sessionA.id))
        XCTAssertFalse(sessionA.isClosed)

        let managerA = try XCTUnwrap(
            app.profileManager.tabManager(forProfileID: profileA.id)
        )
        managerA.onMediaEvent?(
            sessionA,
            makeEvent(name: .leavepictureinpicture, mode: "inline")
        )

        XCTAssertTrue(sessionA.isClosed)
        XCTAssertFalse(managerA.sessions.contains(where: { $0.id == sessionA.id }))
        XCTAssertEqual(managerA.sessions.count, 1)
        XCTAssertNil(app.pipManager.activePiPTabID)
        // The visible profile did not change and B's tab is untouched.
        XCTAssertTrue(app.browser === sessionB)
        XCTAssertFalse(sessionB.isClosed)
        _ = profileB
    }

    func testReturningToPiPSourceProfileKeepsPageAndExitingPiPKeepsTab() throws {
        let app = makeCoordinator()
        let profileA = try app.createProfile(name: "A")
        let sessionA = app.browser
        app.openURL(URL(string: "https://example.com/a")!)
        let loadGenerationA = sessionA.loadGeneration
        let webViewA = ObjectIdentifier(sessionA.webView)
        enterPiP(on: sessionA, in: app)

        _ = try app.createProfile(name: "B")
        XCTAssertTrue(app.switchProfile(id: profileA.id))
        XCTAssertTrue(app.browser === sessionA)
        XCTAssertEqual(ObjectIdentifier(app.browser.webView), webViewA)
        XCTAssertEqual(app.browser.loadGeneration, loadGenerationA)
        XCTAssertEqual(app.pipManager.activePiPTabID, sessionA.id)

        let managerA = try XCTUnwrap(
            app.profileManager.tabManager(forProfileID: profileA.id)
        )
        managerA.onMediaEvent?(
            sessionA,
            makeEvent(name: .leavepictureinpicture, mode: "inline")
        )

        XCTAssertNil(app.pipManager.activePiPTabID)
        XCTAssertFalse(sessionA.isClosed)
        XCTAssertTrue(managerA.sessions.contains(where: { $0.id == sessionA.id }))
        XCTAssertTrue(app.browser === sessionA)
        XCTAssertEqual(app.browser.loadGeneration, loadGenerationA)
    }

    func testDeletingProfileWithActivePiPIsBlocked() async throws {
        let app = makeCoordinator()
        let profile = try app.createProfile(name: "A")
        let session = app.browser
        enterPiP(on: session, in: app)

        do {
            try await app.deleteProfile(id: profile.id)
            XCTFail("deletion must be blocked while the profile provides PiP")
        } catch {
            XCTAssertEqual(error as? BrowserProfileError, .pipActive)
        }
        XCTAssertNotNil(app.profileManager.profile(withID: profile.id))
        XCTAssertFalse(session.isClosed)
        XCTAssertEqual(app.pipManager.activePiPTabID, session.id)
    }

    // MARK: - Cleanup

    func testDeletingActiveProfileFallsBackToDefault() async throws {
        let app = makeCoordinator()
        let profile = try app.createProfile(name: "A")
        let session = app.browser
        app.openURL(URL(string: "https://example.com/a")!)

        try await app.deleteProfile(id: profile.id)

        XCTAssertNil(app.profileManager.profile(withID: profile.id))
        XCTAssertTrue(session.isClosed)
        XCTAssertEqual(app.activeProfile.id, BrowserProfile.defaultID)
        XCTAssertTrue(app.browser.isShowingBlankPage)
        XCTAssertEqual(app.route, .home)
    }

    func testClearingWebsiteDataOnlyResetsTheActiveProfile() async throws {
        let app = makeCoordinator()
        _ = try app.createProfile(name: "A")
        let sessionA = app.browser
        app.openURL(URL(string: "https://example.com/a")!)
        let loadGenerationA = sessionA.loadGeneration

        _ = try app.createProfile(name: "B")
        let sessionB = app.browser
        app.openURL(URL(string: "https://example.com/b")!)
        let loadGenerationB = sessionB.loadGeneration

        let cleared = await app.clearWebsiteData()

        XCTAssertTrue(cleared)
        XCTAssertTrue(sessionB.isShowingBlankPage)
        XCTAssertGreaterThan(sessionB.loadGeneration, loadGenerationB)
        XCTAssertEqual(sessionA.loadGeneration, loadGenerationA, "other profile must not reload")
        XCTAssertFalse(sessionA.isClosed)
        XCTAssertTrue(
            app.profileManager.tabManager(forProfileID: sessionA.profileID)!
                .sessions.contains(where: { $0.id == sessionA.id })
        )
    }

    // MARK: - Persistence per profile

    func testTabsPersistToProfileDirectoryAndRestoreAfterRelaunch() throws {
        let store = makeProfileStore()
        let app = makeCoordinator(store: store)
        let profile = try app.createProfile(name: "A")
        let url = URL(string: "https://example.com/persisted")!
        // Persist committed metadata without requiring a real network commit in the test host.
        app.tabs.activeSession.applyRestoredMetadata(
            url: url,
            title: "Persisted",
            lastVisitedAt: Date()
        )
        app.tabs.savePersistedStateNow()

        let profileTabURL = store.tabsURL(for: profile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profileTabURL.path))
        XCTAssertEqual(profileTabURL.deletingLastPathComponent().lastPathComponent,
                       profile.id.uuidString.lowercased())

        app.shutdown()
        coordinator = nil

        let relaunched = makeCoordinator(store: makeProfileStore())
        XCTAssertEqual(relaunched.activeProfile.id, profile.id)
        XCTAssertEqual(
            relaunched.browser.displayURL?.absoluteString,
            "https://example.com/persisted"
        )
    }

    // MARK: - Helpers

    private func enterPiP(on session: BrowserSession, in app: AppCoordinator) {
        app.pipManager.coordinator(for: session)
            .handle(event: makeEvent(name: .enterpictureinpicture, mode: "picture-in-picture"))
        XCTAssertEqual(app.pipManager.activePiPTabID, session.id)
    }

    private func makeEvent(name: MediaPlaybackEvent.Name, mode: String) -> MediaPlaybackEvent {
        let json = """
        {
          "type": "event", "frameId": "frame", "origin": "https://example.com",
          "isTopFrame": true, "name": "\(name.rawValue)", "videoIndex": 0,
          "readyState": 4, "presentationMode": "\(mode)", "isPlaying": true,
          "hasVideo": true, "timestamp": 1700000000000
        }
        """
        let wire = try! JSONDecoder().decode(MediaProbeWireMessage.self, from: Data(json.utf8))
        return MediaPlaybackEvent(wire: wire, receivedAt: Date())!
    }
}
