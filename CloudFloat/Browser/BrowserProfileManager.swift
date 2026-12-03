import Combine
import Foundation
import WebKit

enum BrowserProfileError: LocalizedError, Equatable {
    case notFound
    case emptyName
    case defaultProfile
    case lastProfile
    case pipActive
    case websiteDataRemovalFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "找不到该浏览器账户"
        case .emptyName:
            return "账户名称不能为空"
        case .defaultProfile:
            return "默认账户不可删除"
        case .lastProfile:
            return "至少需要保留一个浏览器账户"
        case .pipActive:
            return "该账户正在提供画中画。请先退出 PiP，再删除账户。"
        case .websiteDataRemovalFailed(let detail):
            return "网站数据删除失败：\(detail)。账户与本地数据已保留，可稍后重试。"
        }
    }
}

/// One profile's live browser state. Runtimes are lazy (except the default/active profile at
/// launch) and are never destroyed by switching accounts, so each profile keeps its WebViews,
/// page state and login state until the user explicitly deletes the profile.
@MainActor
final class BrowserProfileRuntime {
    let profileID: UUID
    let websiteDataStore: WKWebsiteDataStore
    let tabManager: BrowserTabManager
    let library: BrowserLibraryStore

    init(
        profileID: UUID,
        websiteDataStore: WKWebsiteDataStore,
        tabManager: BrowserTabManager,
        library: BrowserLibraryStore
    ) {
        self.profileID = profileID
        self.websiteDataStore = websiteDataStore
        self.tabManager = tabManager
        self.library = library
    }

    var sessions: [BrowserSession] { tabManager.sessions }
}

/// Owns profile metadata and one runtime per profile. It does not know about PiP or session
/// state; callers inject `isPiPActiveInProfile` so deletion can be blocked while a profile is
/// the system PiP source.
@MainActor
final class BrowserProfileManager: ObservableObject {
    struct Configuration {
        var navigationPolicy: NavigationPolicy = NavigationPolicy()
        var inPageControlEnabled: Bool = true
        var javaScriptCanOpenWindowsAutomatically: Bool = true
        var desktopModeEnabled: Bool = false
        var desktopViewportWidth: Int = 1280
        var credentialStore: CredentialStore?
        var remembersPasswords: () -> Bool = { false }
        /// Optional injection; nil creates one manager in `BrowserProfileManager.init` on the
        /// main actor so the default value has no isolation problem.
        var downloadManager: DownloadManager?
        var userDefaults: UserDefaults = .standard
        /// Test-only override for the default profile's tab file.
        var defaultTabPersistence: TabSessionStore?
        /// Test-only override for the default profile's recently-closed store.
        var defaultRecentlyClosed: RecentlyClosedStore?
        var historyLimit: Int = 5_000

        init() {}
    }

    @Published private(set) var profiles: [BrowserProfile] = []
    @Published private(set) var activeProfileID: UUID = BrowserProfile.defaultID

    let store: BrowserProfileStore

    /// Called once for every newly created runtime, including the initial default runtime if
    /// the caller sets it before touching other profiles. Callers bind tab/media/PiP events here.
    var onRuntimeCreated: ((BrowserProfileRuntime) -> Void)?
    /// Called after a profile's runtime and storage have been deleted.
    var onRuntimeRemoved: ((UUID) -> Void)?
    var onAnyChange: (() -> Void)?
    /// Injected by AppCoordinator: true when any tab in the profile owns the system PiP.
    var isPiPActiveInProfile: ((UUID) -> Bool)?

    private var configuration: Configuration
    private var runtimes: [UUID: BrowserProfileRuntime] = [:]
    private var persistenceCancellables: [UUID: AnyCancellable] = [:]
    private let sharedDownloadManager: DownloadManager
    private let dataStoreRemover: (UUID) async throws -> Void
    private let webViewReleaseDelay: TimeInterval

    init(
        store: BrowserProfileStore = BrowserProfileStore(),
        configuration: Configuration = Configuration(),
        removeWebsiteData: ((UUID) async throws -> Void)? = nil,
        webViewReleaseDelay: TimeInterval = 0.1
    ) {
        self.store = store
        self.configuration = configuration
        self.sharedDownloadManager = configuration.downloadManager ?? DownloadManager()
        self.dataStoreRemover = removeWebsiteData ?? { identifier in
            try await BrowserProfileManager.removeWebsiteData(for: identifier)
        }
        self.webViewReleaseDelay = max(0, webViewReleaseDelay)

        let state = store.loadState()
        self.profiles = state.profiles
        self.activeProfileID = state.activeProfileID
        // Create/repair the metadata file on first launch. This is the migration point from
        // the single-profile app: no UUID data store is created for the default profile.
        store.saveState(
            PersistedProfilesState(
                version: PersistedProfilesState.currentVersion,
                activeProfileID: state.activeProfileID,
                profiles: state.profiles
            )
        )

        // The default profile is always created at launch so its migrated tabs/cookies are
        // ready and deleting the active non-default profile can fall back instantly.
        if let defaultProfile = profiles.first(where: { $0.isDefault }) {
            _ = runtime(for: defaultProfile)
        }
        if activeProfileID != BrowserProfile.defaultID,
           let active = profiles.first(where: { $0.id == activeProfileID }) {
            _ = runtime(for: active)
        }
    }

    // MARK: - Current profile

    var activeProfile: BrowserProfile {
        profiles.first(where: { $0.id == activeProfileID })
            ?? profiles.first
            ?? BrowserProfile.makeDefault()
    }

    var activeRuntime: BrowserProfileRuntime {
        runtime(for: activeProfile)
    }

    var activeTabManager: BrowserTabManager { activeRuntime.tabManager }

    var activeLibrary: BrowserLibraryStore { activeRuntime.library }

    /// Every live tab across every instantiated profile. Background profiles keep their
    /// WebViews so PiP sources and per-profile page state survive account switches.
    var allSessions: [BrowserSession] {
        profiles.flatMap { profile in
            runtimes[profile.id]?.tabManager.sessions ?? []
        }
    }

    var allTabManagers: [BrowserTabManager] {
        profiles.compactMap { runtimes[$0.id]?.tabManager }
    }

    var loadedRuntimes: [BrowserProfileRuntime] {
        profiles.compactMap { runtimes[$0.id] }
    }

    /// Global settings are applied to every existing runtime by AppCoordinator. This keeps the
    /// template used for lazily created (future) profiles in sync as well.
    var currentNavigationPolicy: NavigationPolicy { configuration.navigationPolicy }

    func updateRuntimeDefaults(
        desktopModeEnabled: Bool? = nil,
        desktopViewportWidth: Int? = nil,
        inPageControlEnabled: Bool? = nil,
        navigationPolicy: NavigationPolicy? = nil
    ) {
        if let desktopModeEnabled {
            configuration.desktopModeEnabled = desktopModeEnabled
        }
        if let desktopViewportWidth {
            configuration.desktopViewportWidth = min(max(desktopViewportWidth, 800), 1920)
        }
        if let inPageControlEnabled {
            configuration.inPageControlEnabled = inPageControlEnabled
        }
        if let navigationPolicy {
            configuration.navigationPolicy = navigationPolicy
        }
    }

    func profile(withID id: UUID) -> BrowserProfile? {
        profiles.first { $0.id == id }
    }

    func tabManager(forProfileID id: UUID) -> BrowserTabManager? {
        runtimes[id]?.tabManager
    }

    func loadedRuntime(forProfileID id: UUID) -> BrowserProfileRuntime? {
        runtimes[id]
    }

    @discardableResult
    func runtime(for profile: BrowserProfile) -> BrowserProfileRuntime {
        if let existing = runtimes[profile.id] {
            return existing
        }
        let runtime = makeRuntime(profile)
        runtimes[profile.id] = runtime
        onRuntimeCreated?(runtime)
        return runtime
    }

    // MARK: - Mutations

    @discardableResult
    func createProfile(
        name: String,
        iconName: String = "person.crop.circle",
        now: Date = Date()
    ) throws -> BrowserProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BrowserProfileError.emptyName }
        let profile = BrowserProfile.make(
            name: String(trimmed.prefix(40)),
            iconName: BrowserProfile.sanitizedIconName(iconName),
            now: now
        )
        profiles.append(profile)
        activeProfileID = profile.id
        persist()
        // First use creates the runtime and its first blank tab. No site is preloaded and no
        // login state is copied from another profile.
        _ = runtime(for: profile)
        onAnyChange?()
        return profile
    }

    func renameProfile(id: UUID, name: String) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            throw BrowserProfileError.notFound
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BrowserProfileError.emptyName }
        profiles[index].name = String(trimmed.prefix(40))
        persist()
        onAnyChange?()
    }

    func updateProfileIcon(id: UUID, iconName: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let sanitized = BrowserProfile.sanitizedIconName(iconName)
        guard profiles[index].iconName != sanitized else { return }
        profiles[index].iconName = sanitized
        persist()
        onAnyChange?()
    }

    func switchProfile(id: UUID, now: Date = Date()) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            throw BrowserProfileError.notFound
        }
        guard activeProfileID != id else { return }
        if let currentIndex = profiles.firstIndex(where: { $0.id == activeProfileID }) {
            profiles[currentIndex].lastUsedAt = now
        }
        activeProfileID = id
        profiles[index].lastUsedAt = now
        persist()
        // Switching does not touch any other runtime; the target is created only on first use.
        _ = runtime(for: profiles[index])
        onAnyChange?()
    }

    /// Checks the non-destructive deletion rules before a caller tears anything down.
    func validateDeletion(id: UUID) throws {
        guard let profile = profiles.first(where: { $0.id == id }) else {
            throw BrowserProfileError.notFound
        }
        guard !profile.isDefault else { throw BrowserProfileError.defaultProfile }
        guard profiles.count > 1 else { throw BrowserProfileError.lastProfile }
        if isPiPActiveInProfile?(id) == true {
            throw BrowserProfileError.pipActive
        }
    }

    /// Deletes one non-default profile. WebKit refuses to remove a data store that still has
    /// live web views, so every tab is torn down first. If WebKit removal fails, metadata and
    /// local data are kept so the user can retry.
    func deleteProfile(id: UUID) async throws {
        try validateDeletion(id: id)
        guard let profile = profiles.first(where: { $0.id == id }) else {
            throw BrowserProfileError.notFound
        }
        if activeProfileID == id {
            try switchProfile(id: BrowserProfile.defaultID)
        }

        if let runtime = runtimes.removeValue(forKey: id) {
            // Stop queued tab/history writes before deleting the directory; otherwise a late
            // utility write could recreate Profiles/<uuid>/ after cleanup.
            runtime.library.history.discardPersistedData()
            runtime.tabManager.persistence?.clear()
            // Release the WebViews themselves; WebKit refuses to delete a data store that is
            // still in use by a live WKWebView. SwiftUI keeps a view snapshot for a moment,
            // so wait for the actual objects to deallocate before asking WebKit to delete.
            let weakViews = runtime.tabManager.sessions.map {
                WeakWebView($0.webView)
            }
            runtime.tabManager.releaseSessions()
            if webViewReleaseDelay > 0 {
                await waitForWebViewsToRelease(
                    weakViews,
                    timeout: max(webViewReleaseDelay * 5, 2.0)
                )
            } else {
                await Task.yield()
            }
        }

        // SwiftUI may keep a just-closed WebView alive for a frame. WebKit refuses to delete a
        // data store in that window, so retry briefly before surfacing a real failure. The
        // injected remover in tests still fails deterministically, preserving the error path.
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                try await dataStoreRemover(id)
                lastError = nil
                break
            } catch {
                lastError = error
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
        }
        if let lastError {
            throw BrowserProfileError.websiteDataRemovalFailed(
                lastError.localizedDescription
            )
        }

        persistenceCancellables.removeValue(forKey: id)?.cancel()
        store.removeLocalData(for: profile)
        profiles.removeAll { $0.id == id }
        persist()
        onRuntimeRemoved?(id)
        onAnyChange?()
    }

    // MARK: - Runtime construction

    private func makeRuntime(_ profile: BrowserProfile) -> BrowserProfileRuntime {
        // One data store object per live runtime. Runtimes are never rebuilt on account
        // switches; only a failed deletion can recreate one, and then a fresh WebKit handle
        // is safer than keeping a reference to a store that removal may still be using.
        let websiteDataStore: WKWebsiteDataStore = profile.isDefault
            ? .default()
            : WKWebsiteDataStore(forIdentifier: profile.id)

        let tabsPersistence: TabSessionStore
        if profile.isDefault, let override = configuration.defaultTabPersistence {
            tabsPersistence = override
        } else {
            tabsPersistence = TabSessionStore(fileURL: store.tabsURL(for: profile))
        }
        persistenceCancellables[profile.id] = tabsPersistence.objectWillChange.sink {
            [weak self] _ in
            self?.onAnyChange?()
        }

        let recentlyClosed: RecentlyClosedStore
        if profile.isDefault, let override = configuration.defaultRecentlyClosed {
            recentlyClosed = override
        } else {
            recentlyClosed = RecentlyClosedStore(
                defaults: configuration.userDefaults,
                storageKey: store.recentlyClosedKey(for: profile)
            )
        }

        let bookmarks = BookmarkStore(
            defaults: configuration.userDefaults,
            foldersKey: store.bookmarkFoldersKey(for: profile),
            bookmarksKey: store.bookmarksKey(for: profile)
        )
        let history = HistoryStore(
            fileURL: store.historyURL(for: profile),
            limit: configuration.historyLimit
        )
        let library = BrowserLibraryStore(
            bookmarks: bookmarks,
            history: history,
            recentlyClosed: recentlyClosed
        )
        let tabManager = BrowserTabManager(
            profileID: profile.id,
            websiteDataStore: websiteDataStore,
            downloadManager: sharedDownloadManager,
            navigationPolicy: configuration.navigationPolicy,
            inPageControlEnabled: configuration.inPageControlEnabled,
            javaScriptCanOpenWindowsAutomatically:
                configuration.javaScriptCanOpenWindowsAutomatically,
            desktopModeEnabled: configuration.desktopModeEnabled,
            desktopViewportWidth: configuration.desktopViewportWidth,
            credentialStore: configuration.credentialStore,
            remembersPasswords: configuration.remembersPasswords,
            recentlyClosed: recentlyClosed,
            persistence: tabsPersistence
        )
        return BrowserProfileRuntime(
            profileID: profile.id,
            websiteDataStore: websiteDataStore,
            tabManager: tabManager,
            library: library
        )
    }

    private func persist() {
        store.saveState(
            PersistedProfilesState(
                version: PersistedProfilesState.currentVersion,
                activeProfileID: activeProfileID,
                profiles: profiles
            )
        )
    }

    @MainActor
    private static func removeWebsiteData(for identifier: UUID) async throws {
        let _: Void = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let gate = RemovalGate(continuation)
            WKWebsiteDataStore.remove(forIdentifier: identifier) { error in
                gate.finish(error)
            }
            // WebKit has been observed to leave the completion pending when a data store is
            // still winding down. Fail closed instead of leaving the account manager stuck.
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                gate.finish(
                    NSError(
                        domain: "CFProfileRemoval",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "操作超时"]
                    )
                )
            }
        }
    }

    private func waitForWebViewsToRelease(
        _ views: [WeakWebView],
        timeout: TimeInterval
    ) async {
        guard !views.isEmpty else { return }
        let deadline = Date().addingTimeInterval(max(timeout, 1.0))
        while views.contains(where: { $0.webView != nil }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Weak handle used to confirm the old profile's WKWebViews really deallocated before asking
/// WebKit to remove their data store.
private final class WeakWebView {
    weak var webView: WKWebView?

    init(_ webView: WKWebView) {
        self.webView = webView
    }
}

/// Ensures a WebKit completion handler and the timeout race resume the continuation once.
private final class RemovalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func finish(_ error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }
}
