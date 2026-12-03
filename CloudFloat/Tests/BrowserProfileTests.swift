import XCTest
import WebKit
@testable import Ariuno

@MainActor
final class BrowserProfileTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var managers: [BrowserProfileManager] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AriunoProfileTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true
        )
        suiteName = "CloudFloatTests.Profiles.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        for manager in managers {
            manager.allTabManagers.forEach { $0.shutdown() }
        }
        managers.removeAll()
        try? FileManager.default.removeItem(at: tempDirectory)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        tempDirectory = nil
        super.tearDown()
    }

    private func makeStore() -> BrowserProfileStore {
        BrowserProfileStore(baseDirectory: tempDirectory, defaults: defaults)
    }

    @discardableResult
    private func makeManager(
        store: BrowserProfileStore? = nil,
        removal: ((UUID) async throws -> Void)? = nil
    ) -> BrowserProfileManager {
        var configuration = BrowserProfileManager.Configuration()
        configuration.userDefaults = defaults
        configuration.downloadManager = DownloadManager(
            downloadsDirectory: tempDirectory.appendingPathComponent("Downloads")
        )
        let manager = BrowserProfileManager(
            store: store ?? makeStore(),
            configuration: configuration,
            removeWebsiteData: removal ?? { _ in },
            webViewReleaseDelay: 0
        )
        managers.append(manager)
        return manager
    }

    // MARK: - Default profile / migration shape

    func testDefaultProfileUsesStableIDAndSystemDefaultDataStore() {
        let manager = makeManager()

        XCTAssertEqual(manager.profiles.count, 1)
        XCTAssertEqual(manager.activeProfile.id, BrowserProfile.defaultID)
        XCTAssertEqual(manager.activeProfileID, BrowserProfile.defaultID)
        XCTAssertTrue(manager.activeProfile.isDefault)
        XCTAssertEqual(manager.activeProfile.name, "默认")

        let runtime = manager.activeRuntime
        XCTAssertTrue(runtime.websiteDataStore === WKWebsiteDataStore.default())
        XCTAssertEqual(runtime.tabManager.profileID, BrowserProfile.defaultID)
        XCTAssertEqual(runtime.tabManager.sessions.count, 1)
        XCTAssertEqual(runtime.tabManager.activeSession.profileID, BrowserProfile.defaultID)
        XCTAssertTrue(runtime.tabManager.activeSession.isShowingBlankPage)
    }

    func testDefaultProfileKeepsLegacyPathsAndKeys() {
        let store = makeStore()
        let profile = BrowserProfile.makeDefault()

        XCTAssertEqual(store.tabsURL(for: profile).deletingLastPathComponent(), tempDirectory)
        XCTAssertEqual(store.historyURL(for: profile).deletingLastPathComponent(), tempDirectory)
        XCTAssertEqual(store.tabsURL(for: profile).lastPathComponent, "tabs-v1.json")
        XCTAssertEqual(store.historyURL(for: profile).lastPathComponent, "history-v1.json")
        XCTAssertEqual(store.bookmarksKey(for: profile), "cf.bookmarks.v2")
        XCTAssertEqual(store.bookmarkFoldersKey(for: profile), "cf.bookmarkFolders.v1")
        XCTAssertEqual(store.recentlyClosedKey(for: profile), "cf.recentlyClosedTabs.v1")
    }

    func testNewProfileUsesUUIDNamespacedPathsAndKeys() {
        let store = makeStore()
        let profile = BrowserProfile.make(name: "崩铁 A")

        let expectedDirectory = tempDirectory
            .appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profile.id.uuidString.lowercased(), isDirectory: true)
        XCTAssertEqual(store.tabsURL(for: profile).deletingLastPathComponent(), expectedDirectory)
        XCTAssertEqual(store.historyURL(for: profile).deletingLastPathComponent(), expectedDirectory)
        XCTAssertEqual(
            store.bookmarksKey(for: profile),
            "cf.profile.\(profile.id.uuidString.lowercased()).bookmarks.v2"
        )
        XCTAssertEqual(
            store.bookmarkFoldersKey(for: profile),
            "cf.profile.\(profile.id.uuidString.lowercased()).bookmarkFolders.v1"
        )
        XCTAssertEqual(
            store.recentlyClosedKey(for: profile),
            "cf.profile.\(profile.id.uuidString.lowercased()).recentlyClosedTabs.v1"
        )
    }

    // MARK: - CRUD

    func testCreateProfileSwitchesAndStartsWithBlankTab() throws {
        let manager = makeManager()
        let defaultRuntime = manager.activeRuntime
        let profile = try manager.createProfile(name: "  崩铁 A  ", iconName: "gamecontroller")

        XCTAssertEqual(profile.name, "崩铁 A")
        XCTAssertEqual(profile.iconName, "gamecontroller")
        XCTAssertFalse(profile.isDefault)
        XCTAssertEqual(manager.profiles.count, 2)
        XCTAssertEqual(manager.activeProfileID, profile.id)
        XCTAssertEqual(manager.activeProfile.name, "崩铁 A")

        let runtime = manager.activeRuntime
        XCTAssertEqual(runtime.profileID, profile.id)
        XCTAssertNotNil(runtime.websiteDataStore.identifier)
        XCTAssertEqual(runtime.websiteDataStore.identifier, profile.id)
        XCTAssertEqual(runtime.tabManager.sessions.count, 1)
        XCTAssertTrue(runtime.tabManager.activeSession.isShowingBlankPage)
        XCTAssertFalse(runtime.websiteDataStore === WKWebsiteDataStore.default())

        // The previous profile and its WebView are untouched.
        XCTAssertEqual(defaultRuntime.tabManager.sessions.count, 1)
        XCTAssertTrue(manager.loadedRuntime(forProfileID: BrowserProfile.defaultID) === defaultRuntime)
    }

    func testCreateProfileRejectsEmptyName() {
        let manager = makeManager()
        XCTAssertThrowsError(try manager.createProfile(name: "   ")) { error in
            XCTAssertEqual(error as? BrowserProfileError, .emptyName)
        }
        XCTAssertEqual(manager.profiles.count, 1)
    }

    func testRenameAndIconUpdatePersist() throws {
        let manager = makeManager()
        let profile = try manager.createProfile(name: "A")
        try manager.renameProfile(id: profile.id, name: "  工作账户  ")
        manager.updateProfileIcon(id: profile.id, iconName: "briefcase")

        XCTAssertEqual(manager.profile(withID: profile.id)?.name, "工作账户")
        XCTAssertEqual(manager.profile(withID: profile.id)?.iconName, "briefcase")
        XCTAssertEqual(manager.activeProfile.name, "工作账户")

        let reloaded = makeManager(store: makeStore())
        XCTAssertEqual(reloaded.profile(withID: profile.id)?.name, "工作账户")
        XCTAssertEqual(reloaded.profile(withID: profile.id)?.iconName, "briefcase")
    }

    func testRenameRejectsEmptyName() throws {
        let manager = makeManager()
        let profile = try manager.createProfile(name: "A")
        XCTAssertThrowsError(try manager.renameProfile(id: profile.id, name: " ")) { error in
            XCTAssertEqual(error as? BrowserProfileError, .emptyName)
        }
        XCTAssertEqual(manager.profile(withID: profile.id)?.name, "A")
    }

    func testSwitchProfileDoesNotRecreateRuntimesOrWebViews() throws {
        let manager = makeManager()
        let a = try manager.createProfile(name: "A")
        let aRuntime = manager.activeRuntime
        let aSessionID = aRuntime.tabManager.activeSession.id
        let aWebView = ObjectIdentifier(aRuntime.tabManager.activeSession.webView)

        try manager.switchProfile(id: BrowserProfile.defaultID)
        XCTAssertEqual(manager.activeProfileID, BrowserProfile.defaultID)
        try manager.switchProfile(id: a.id)

        let restored = manager.activeRuntime
        XCTAssertTrue(restored === aRuntime)
        XCTAssertEqual(restored.tabManager.activeSession.id, aSessionID)
        XCTAssertEqual(ObjectIdentifier(restored.tabManager.activeSession.webView), aWebView)
        XCTAssertFalse(restored.tabManager.activeSession.isClosed)
    }

    func testRuntimeIsLazyUntilACreatedProfileIsUsed() throws {
        let manager = makeManager()
        let a = try manager.createProfile(name: "A")
        // Creation itself switches to the new profile and creates its runtime.
        XCTAssertNotNil(manager.loadedRuntime(forProfileID: a.id))

        try manager.switchProfile(id: BrowserProfile.defaultID)
        let b = try manager.createProfile(name: "B")
        XCTAssertNotNil(manager.loadedRuntime(forProfileID: b.id))
        XCTAssertNotNil(manager.loadedRuntime(forProfileID: a.id), "A runtime must survive switching")
    }

    func testLastUsedAtUpdatesOnSwitch() throws {
        let manager = makeManager()
        let a = try manager.createProfile(name: "A", now: Date(timeIntervalSince1970: 100))
        let firstUse = manager.profile(withID: a.id)?.lastUsedAt
        try manager.switchProfile(
            id: BrowserProfile.defaultID,
            now: Date(timeIntervalSince1970: 200)
        )
        try manager.switchProfile(id: a.id, now: Date(timeIntervalSince1970: 300))
        XCTAssertNotEqual(manager.profile(withID: a.id)?.lastUsedAt, firstUse)
        XCTAssertEqual(
            manager.profile(withID: a.id)?.lastUsedAt,
            Date(timeIntervalSince1970: 300)
        )
    }

    func testLibraryDataIsIsolatedPerProfileAndDownloadsStayShared() throws {
        let manager = makeManager()
        let a = try manager.createProfile(name: "A")
        let runtimeA = manager.activeRuntime
        runtimeA.library.bookmarks.add(
            title: "A 书签",
            url: URL(string: "https://example.com/a-bookmark")!
        )
        runtimeA.library.history.record(
            title: "A 历史",
            url: URL(string: "https://example.com/a-history")!
        )
        runtimeA.library.recentlyClosed.record(
            title: "A 最近关闭",
            url: URL(string: "https://example.com/a-closed")!,
            closedAt: Date()
        )

        _ = try manager.createProfile(name: "B")
        let runtimeB = manager.activeRuntime
        XCTAssertTrue(runtimeB.library.bookmarks.bookmarks.isEmpty)
        XCTAssertTrue(runtimeB.library.history.entries.isEmpty)
        XCTAssertTrue(runtimeB.library.recentlyClosed.snapshots.isEmpty)
        XCTAssertTrue(
            runtimeA.tabManager.downloadManager
                === runtimeB.tabManager.downloadManager,
            "downloads stay in one app-level queue"
        )

        try manager.switchProfile(id: a.id)
        XCTAssertTrue(
            manager.activeLibrary.bookmarks.bookmarks.contains {
                $0.title == "A 书签"
            }
        )
        XCTAssertTrue(
            manager.activeLibrary.history.entries.contains {
                $0.title == "A 历史"
            }
        )
        XCTAssertEqual(
            manager.activeLibrary.recentlyClosed.snapshots.first?.title,
            "A 最近关闭"
        )
    }

    // MARK: - Deletion guards

    func testDefaultProfileCannotBeDeleted() async {
        let manager = makeManager()
        do {
            try await manager.deleteProfile(id: BrowserProfile.defaultID)
            XCTFail("default profile must not be deletable")
        } catch {
            XCTAssertEqual(error as? BrowserProfileError, .defaultProfile)
        }
        XCTAssertNotNil(manager.profile(withID: BrowserProfile.defaultID))
    }

    func testUnknownProfileCannotBeDeleted() async {
        let manager = makeManager()
        do {
            try await manager.deleteProfile(id: UUID())
            XCTFail("unknown profile must not be deletable")
        } catch {
            XCTAssertEqual(error as? BrowserProfileError, .notFound)
        }
    }

    func testDeletionBlockedWhileProfileProvidesPiP() async throws {
        let manager = makeManager()
        let profile = try manager.createProfile(name: "A")
        manager.isPiPActiveInProfile = { $0 == profile.id }
        do {
            try await manager.deleteProfile(id: profile.id)
            XCTFail("PiP source profile must not be deletable")
        } catch {
            XCTAssertEqual(error as? BrowserProfileError, .pipActive)
        }
        XCTAssertNotNil(manager.profile(withID: profile.id))
        XCTAssertNotNil(manager.loadedRuntime(forProfileID: profile.id))
        XCTAssertFalse(manager.activeRuntime.tabManager.activeSession.isClosed)
    }

    func testDeletionFailureKeepsMetadataAndAllowsRetry() async throws {
        // The first attempt simulates WebKit refusing/failing to remove the data store.
        var shouldFail = true
        let failingRemoval: (UUID) async throws -> Void = { _ in
            if shouldFail {
                throw NSError(
                    domain: "CloudFloatTests",
                    code: 42,
                    userInfo: [NSLocalizedDescriptionKey: "simulated failure"]
                )
            }
        }
        let targetManager = makeManager(store: makeStore(), removal: failingRemoval)
        let target = try targetManager.createProfile(name: "C")
        do {
            try await targetManager.deleteProfile(id: target.id)
            XCTFail("deletion should fail when WebKit removal fails")
        } catch {
            guard case .websiteDataRemovalFailed(let detail) = error as? BrowserProfileError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(detail.contains("simulated failure"))
        }
        XCTAssertNotNil(targetManager.profile(withID: target.id), "metadata must be retained")
        XCTAssertTrue(targetManager.activeProfile.id == BrowserProfile.defaultID)

        shouldFail = false
        try await targetManager.deleteProfile(id: target.id)
        XCTAssertNil(targetManager.profile(withID: target.id))
    }

    func testDeletingActiveProfileFallsBackToDefaultAndRemovesLocalData() async throws {
        let store = makeStore()
        var removedIDs: [UUID] = []
        let manager = makeManager(store: store, removal: { removedIDs.append($0) })
        let profile = try manager.createProfile(name: "A")
        let runtime = manager.activeRuntime
        runtime.library.bookmarks.add(
            title: "仅 A",
            url: URL(string: "https://example.com/a")!
        )
        runtime.library.history.record(
            title: "仅 A",
            url: URL(string: "https://example.com/a")!
        )
        runtime.tabManager.savePersistedStateNow()
        let bookmarksKey = store.bookmarksKey(for: profile)
        XCTAssertNotNil(defaults.data(forKey: bookmarksKey))
        let dataDirectory = store.dataDirectory(for: profile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataDirectory.path))

        try await manager.deleteProfile(id: profile.id)

        XCTAssertNil(manager.profile(withID: profile.id))
        XCTAssertNil(manager.loadedRuntime(forProfileID: profile.id))
        XCTAssertEqual(manager.activeProfileID, BrowserProfile.defaultID)
        XCTAssertEqual(removedIDs, [profile.id])
        XCTAssertNil(defaults.data(forKey: bookmarksKey))
        XCTAssertNil(defaults.data(forKey: store.bookmarkFoldersKey(for: profile)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataDirectory.path))
        // A queued utility history write must not recreate the deleted profile directory.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataDirectory.path))
        XCTAssertTrue(manager.activeRuntime.websiteDataStore === WKWebsiteDataStore.default())
    }

    // MARK: - Persistence / corruption

    func testMetadataPersistsAcrossManagerRelaunch() throws {
        let store = makeStore()
        let manager = makeManager(store: store)
        let a = try manager.createProfile(name: "A", iconName: "flame")
        let b = try manager.createProfile(name: "B")
        try manager.renameProfile(id: a.id, name: "工作")
        try manager.switchProfile(id: b.id)

        let relaunched = makeManager(store: makeStore())
        XCTAssertEqual(relaunched.profiles.count, 3)
        XCTAssertEqual(relaunched.activeProfileID, b.id)
        XCTAssertEqual(relaunched.profile(withID: a.id)?.name, "工作")
        XCTAssertEqual(relaunched.profile(withID: a.id)?.iconName, "flame")
        XCTAssertEqual(relaunched.profile(withID: b.id)?.name, "B")
        XCTAssertTrue(relaunched.activeProfile.isDefault == false)
    }

    func testMetadataFileIsVersionedJSON() throws {
        let store = makeStore()
        let manager = makeManager(store: store)
        _ = try manager.createProfile(name: "A")

        let data = try Data(contentsOf: store.metadataURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(PersistedProfilesState.self, from: data)
        XCTAssertEqual(state.version, PersistedProfilesState.currentVersion)
        XCTAssertEqual(state.profiles.count, 2)
        XCTAssertTrue(state.profiles.contains(where: { $0.isDefault }))
    }

    func testCorruptMetadataFallsBackToDefaultProfileAndKeepsBackup() throws {
        let store = makeStore()
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try Data("{ not valid json".utf8).write(to: store.metadataURL)

        let manager = makeManager(store: store)

        XCTAssertEqual(manager.profiles.count, 1)
        XCTAssertTrue(manager.activeProfile.isDefault)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: tempDirectory
                    .appendingPathComponent(BrowserProfileStore.corruptBackupFileName)
                    .path
            )
        )
        // The repaired metadata file is written immediately and can be read next launch.
        let relaunched = makeManager(store: makeStore())
        XCTAssertEqual(relaunched.profiles.count, 1)
        XCTAssertEqual(relaunched.activeProfileID, BrowserProfile.defaultID)
    }

    func testProfileWithUnknownVersionIsTreatedAsCorrupt() throws {
        let store = makeStore()
        let profile = BrowserProfile.makeDefault()
        let futureState = PersistedProfilesState(
            version: 99,
            activeProfileID: profile.id,
            profiles: [profile]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(futureState).write(to: store.metadataURL)

        let manager = makeManager(store: store)
        XCTAssertEqual(manager.profiles.count, 1)
        XCTAssertTrue(manager.activeProfile.isDefault)
    }

    func testMetadataRepairsDuplicateIDsAndMissingDefault() throws {
        let store = makeStore()
        let stray = BrowserProfile.make(name: "A")
        let duplicate = BrowserProfile(
            id: stray.id,
            name: "A duplicate",
            iconName: "star",
            createdAt: Date(),
            lastUsedAt: Date(),
            isDefault: false
        )
        let state = PersistedProfilesState(
            version: PersistedProfilesState.currentVersion,
            activeProfileID: stray.id,
            profiles: [stray, duplicate]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: store.metadataURL)

        let manager = makeManager(store: store)
        XCTAssertEqual(manager.profiles.count, 2)
        XCTAssertEqual(manager.activeProfileID, stray.id)
        XCTAssertNotNil(manager.profile(withID: stray.id))
    }
}
