import WebKit
import XCTest
@testable import Ariuno

/// Upgrade checks: the default profile must reuse WKWebsiteDataStore.default() and every
/// pre-profile file/UserDefaults key. Existing tabs, history, bookmarks and recently-closed
/// entries must load after introducing profiles.
@MainActor
final class BrowserProfileMigrationTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var coordinator: AppCoordinator?
    private var removedProfiles: [UUID] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AriunoMigration-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        suiteName = "CloudFloatTests.Migration.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        removedProfiles = []
    }

    override func tearDown() {
        coordinator?.shutdown()
        coordinator = nil
        try? FileManager.default.removeItem(at: tempDirectory)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        tempDirectory = nil
        super.tearDown()
    }

    private func makeProfileStore() -> BrowserProfileStore {
        BrowserProfileStore(baseDirectory: tempDirectory, defaults: defaults)
    }

    private func makeCoordinator(
        recentlyClosed: RecentlyClosedStore? = nil,
        tabPersistence: TabSessionStore? = nil
    ) -> AppCoordinator {
        let created = AppCoordinator(
            settings: AppSettings(defaults: defaults),
            diagnostics: DiagnosticsStore(),
            recentlyClosed: recentlyClosed,
            tabPersistence: tabPersistence,
            profileStore: makeProfileStore(),
            userDefaults: defaults,
            removeProfileWebsiteData: { [weak self] identifier in
                self?.removedProfiles.append(identifier)
            }
        )
        coordinator = created
        return created
    }

    func testLegacyDataRemainsVisibleThroughTheDefaultProfile() throws {
        // Legacy bookmarks and recently-closed tabs live in UserDefaults.
        let legacyBookmarks = BookmarkStore(defaults: defaults)
        legacyBookmarks.add(
            title: "旧书签",
            url: URL(string: "https://example.com/legacy-bookmark")!
        )
        let legacyRecentlyClosed = RecentlyClosedStore(defaults: defaults)
        legacyRecentlyClosed.record(
            title: "旧关闭标签",
            url: URL(string: "https://example.com/legacy-closed")!,
            closedAt: Date()
        )

        // Legacy tabs and history live in Application Support/Ariuno (injected temp dir here).
        let legacyTabID = UUID()
        let tabsURL = tempDirectory.appendingPathComponent("tabs-v1.json")
        let legacyTabs = TabSessionStore(fileURL: tabsURL, debounce: 0)
        legacyTabs.scheduleSave(
            PersistedBrowserState(
                version: PersistedBrowserState.currentVersion,
                tabs: [
                    PersistedTab(
                        id: legacyTabID,
                        urlString: "https://example.com/legacy-tab",
                        title: "旧标签",
                        lastVisitedAt: Date()
                    )
                ],
                activeTabID: legacyTabID,
                updatedAt: Date()
            )
        )
        legacyTabs.flush()
        let tabsDataBefore = try Data(contentsOf: tabsURL)

        let historyURL = tempDirectory.appendingPathComponent("history-v1.json")
        let legacyHistory = HistoryStore(fileURL: historyURL)
        legacyHistory.record(
            title: "旧历史",
            url: URL(string: "https://example.com/legacy-history")!
        )
        legacyHistory.flush()
        let historyDataBefore = try Data(contentsOf: historyURL)

        let app = makeCoordinator(
            recentlyClosed: legacyRecentlyClosed,
            tabPersistence: legacyTabs
        )

        XCTAssertEqual(app.profileManager.profiles.count, 1)
        XCTAssertEqual(app.activeProfile.id, BrowserProfile.defaultID)
        XCTAssertTrue(app.activeProfile.isDefault)
        XCTAssertTrue(
            app.profileManager.activeRuntime.websiteDataStore
                === WKWebsiteDataStore.default()
        )

        XCTAssertTrue(app.bookmarks.bookmarks.contains { $0.title == "旧书签" })
        XCTAssertEqual(app.library.recentlyClosed.snapshots.first?.title, "旧关闭标签")
        XCTAssertEqual(app.library.history.entries.first?.title, "旧历史")
        XCTAssertEqual(app.tabs.sessions.count, 1)
        XCTAssertEqual(
            app.tabs.activeSession.displayURL?.absoluteString,
            "https://example.com/legacy-tab"
        )
        XCTAssertEqual(app.tabs.activeSession.displayTitle, "旧标签")

        // The migration is read-only: legacy files are not cleared or rewritten.
        XCTAssertEqual(try Data(contentsOf: tabsURL), tabsDataBefore)
        XCTAssertEqual(try Data(contentsOf: historyURL), historyDataBefore)
        XCTAssertEqual(removedProfiles, [])
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: makeProfileStore().metadataURL.path
            )
        )
    }

    func testDefaultProfileDoesNotClearExistingDefaultCookies() async throws {
        let defaultStore = WKWebsiteDataStore.default()
        let domain = "\(UUID().uuidString.prefix(8).lowercased()).example.com"
        let cookie = HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: "cf_migration_probe",
            .value: "kept",
            .expires: Date().addingTimeInterval(3_600)
        ])!
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            defaultStore.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }

        _ = makeCoordinator()

        let cookies = await withCheckedContinuation {
            (continuation: CheckedContinuation<[HTTPCookie], Never>) in
            defaultStore.httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertEqual(
            cookies.first(where: { $0.name == "cf_migration_probe" })?.value,
            "kept"
        )
        XCTAssertEqual(removedProfiles, [])

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            defaultStore.httpCookieStore.delete(cookie) {
                continuation.resume()
            }
        }
    }

    func testCorruptProfileMetadataStillBootsAndKeepsBackup() throws {
        let store = makeProfileStore()
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        try Data("not a profiles file".utf8).write(to: store.metadataURL)

        let app = makeCoordinator()

        XCTAssertEqual(app.profileManager.profiles.count, 1)
        XCTAssertTrue(app.activeProfile.isDefault)
        XCTAssertEqual(app.tabs.sessions.count, 1)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: tempDirectory
                    .appendingPathComponent(BrowserProfileStore.corruptBackupFileName)
                    .path
            )
        )
    }

    func testDeletingANewProfileNeverTouchesTheDefaultStore() async throws {
        let app = makeCoordinator()
        let profile = try app.createProfile(name: "A", iconName: "gamecontroller")

        try await app.deleteProfile(id: profile.id)

        XCTAssertEqual(removedProfiles, [profile.id])
        XCTAssertFalse(removedProfiles.contains(BrowserProfile.defaultID))
        XCTAssertTrue(
            app.profileManager.activeRuntime.websiteDataStore
                === WKWebsiteDataStore.default()
        )
        XCTAssertNotNil(app.profileManager.profile(withID: BrowserProfile.defaultID))
    }

    func testDefaultRuntimeIsWiredWhenNonDefaultProfileIsActiveAtLaunch() throws {
        let first = makeCoordinator()
        let profile = try first.createProfile(name: "A")
        first.shutdown()
        coordinator = nil

        let relaunched = makeCoordinator()

        XCTAssertEqual(relaunched.activeProfile.id, profile.id)
        let defaultManager = try XCTUnwrap(
            relaunched.profileManager.tabManager(forProfileID: BrowserProfile.defaultID)
        )
        XCTAssertNotNil(defaultManager.onSessionCreated)
        XCTAssertNotNil(defaultManager.onMediaEvent)
        XCTAssertNotNil(defaultManager.onMediaSnapshot)
        XCTAssertNotNil(defaultManager.pipProtection)
    }

    func testActiveProfileSelectionPersistsAcrossCoordinatorRelaunch() throws {
        let first = makeCoordinator()
        let profile = try first.createProfile(name: "日常浏览")
        first.shutdown()
        coordinator = nil

        let relaunched = makeCoordinator()

        XCTAssertEqual(relaunched.profileManager.profiles.count, 2)
        XCTAssertEqual(relaunched.activeProfile.name, "日常浏览")
        XCTAssertEqual(relaunched.activeProfile.id, profile.id)
    }
}
