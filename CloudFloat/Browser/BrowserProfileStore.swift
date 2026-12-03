import Foundation

struct PersistedProfilesState: Codable, Equatable {
    var version: Int
    var activeProfileID: UUID
    var profiles: [BrowserProfile]

    static let currentVersion = 1

    static func initialState(now: Date = Date()) -> PersistedProfilesState {
        let profile = BrowserProfile.makeDefault(now: now)
        return PersistedProfilesState(
            version: currentVersion,
            activeProfileID: profile.id,
            profiles: [profile]
        )
    }
}

/// Versioned, atomically replaced JSON metadata for browser profiles plus the on-disk layout
/// for per-profile tab/history files and UserDefaults keys.
///
/// The default profile deliberately reuses the pre-profile paths and keys:
///   Application Support/Ariuno/tabs-v1.json
///   Application Support/Ariuno/history-v1.json
///   cf.bookmarkFolders.v1 / cf.bookmarks.v2 / cf.recentlyClosedTabs.v1
///
/// Other profiles use:
///   Application Support/Ariuno/Profiles/<uuid>/tabs-v1.json
///   Application Support/Ariuno/Profiles/<uuid>/history-v1.json
///   cf.profile.<uuid>.bookmarkFolders.v1 / cf.profile.<uuid>.bookmarks.v2
///   cf.profile.<uuid>.recentlyClosedTabs.v1
final class BrowserProfileStore {
    static let metadataFileName = "profiles-v1.json"
    static let corruptBackupFileName = "profiles-v1.corrupt.json"

    static let legacyBookmarkFoldersKey = "cf.bookmarkFolders.v1"
    static let legacyBookmarksKey = "cf.bookmarks.v2"
    static let legacyRecentlyClosedKey = "cf.recentlyClosedTabs.v1"

    let baseDirectory: URL
    let defaults: UserDefaults

    init(baseDirectory: URL? = nil, defaults: UserDefaults = .standard) {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first
        let root = baseDirectory ?? (support ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("Ariuno", isDirectory: true)
        self.baseDirectory = root
        self.defaults = defaults
    }

    var metadataURL: URL {
        baseDirectory.appendingPathComponent(Self.metadataFileName)
    }

    var profilesDirectory: URL {
        baseDirectory.appendingPathComponent("Profiles", isDirectory: true)
    }

    func dataDirectory(for profile: BrowserProfile) -> URL {
        profilesDirectory.appendingPathComponent(
            profile.id.uuidString.lowercased(),
            isDirectory: true
        )
    }

    /// The default profile keeps the original single-profile tab file.
    func tabsURL(for profile: BrowserProfile) -> URL {
        if profile.isDefault {
            return baseDirectory.appendingPathComponent("tabs-v1.json")
        }
        return dataDirectory(for: profile).appendingPathComponent("tabs-v1.json")
    }

    /// The default profile keeps the original single-profile history file.
    func historyURL(for profile: BrowserProfile) -> URL {
        if profile.isDefault {
            return baseDirectory.appendingPathComponent("history-v1.json")
        }
        return dataDirectory(for: profile).appendingPathComponent("history-v1.json")
    }

    func bookmarksKey(for profile: BrowserProfile) -> String {
        profile.isDefault
            ? Self.legacyBookmarksKey
            : "cf.profile.\(profile.id.uuidString.lowercased()).bookmarks.v2"
    }

    func bookmarkFoldersKey(for profile: BrowserProfile) -> String {
        profile.isDefault
            ? Self.legacyBookmarkFoldersKey
            : "cf.profile.\(profile.id.uuidString.lowercased()).bookmarkFolders.v1"
    }

    func recentlyClosedKey(for profile: BrowserProfile) -> String {
        profile.isDefault
            ? Self.legacyRecentlyClosedKey
            : "cf.profile.\(profile.id.uuidString.lowercased()).recentlyClosedTabs.v1"
    }

    // MARK: - Metadata

    /// Loads and repairs profile metadata. A missing file migrates to a single default
    /// profile. A corrupt file is moved aside and the default profile is returned so a broken
    /// metadata file can never prevent the browser from launching.
    func loadState(now: Date = Date()) -> PersistedProfilesState {
        guard let data = try? Data(contentsOf: metadataURL) else {
            return .initialState(now: now)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(PersistedProfilesState.self, from: data),
              state.version == PersistedProfilesState.currentVersion else {
            backupCorruptMetadata()
            return .initialState(now: now)
        }
        return normalised(state, now: now)
    }

    /// Atomic, versioned write. Failures are non-fatal for the current session: the browser
    /// keeps running with in-memory profiles and retries on the next change.
    func saveState(_ state: PersistedProfilesState) {
        do {
            try FileManager.default.createDirectory(
                at: baseDirectory,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: metadataURL, options: [.atomic])
        } catch {
            // Profile metadata is a convenience; a failed write must never break browsing.
        }
    }

    /// Removes the non-WebKit storage owned by a profile. Only used after the profile's
    /// WebKit data store has been removed successfully.
    func removeLocalData(for profile: BrowserProfile) {
        guard !profile.isDefault else { return }
        try? FileManager.default.removeItem(at: dataDirectory(for: profile))
        defaults.removeObject(forKey: bookmarksKey(for: profile))
        defaults.removeObject(forKey: bookmarkFoldersKey(for: profile))
        defaults.removeObject(forKey: recentlyClosedKey(for: profile))
    }

    /// QA-only reset used by `-CFResetProfiles` in Debug builds and by tests. Never called
    /// during normal app usage.
    func resetAllProfileStorage() {
        try? FileManager.default.removeItem(at: metadataURL)
        try? FileManager.default.removeItem(at: profilesDirectory)
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("cf.profile.") {
            defaults.removeObject(forKey: key)
        }
    }

    private func normalised(
        _ state: PersistedProfilesState,
        now: Date
    ) -> PersistedProfilesState {
        var seen = Set<UUID>()
        var profiles: [BrowserProfile] = state.profiles.compactMap { profile in
            guard seen.insert(profile.id).inserted else { return nil }
            let isDefault = profile.id == BrowserProfile.defaultID
            return BrowserProfile(
                id: profile.id,
                name: BrowserProfile.sanitizedName(profile.name, isDefault: isDefault),
                iconName: BrowserProfile.sanitizedIconName(profile.iconName),
                createdAt: profile.createdAt,
                lastUsedAt: profile.lastUsedAt,
                isDefault: isDefault
            )
        }
        if !profiles.contains(where: { $0.isDefault }) {
            profiles.insert(BrowserProfile.makeDefault(now: now), at: 0)
        }
        // Stable order: default first, then creation order as stored.
        profiles.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.createdAt < rhs.createdAt
        }
        let active = profiles.contains(where: { $0.id == state.activeProfileID })
            ? state.activeProfileID
            : BrowserProfile.defaultID
        return PersistedProfilesState(
            version: PersistedProfilesState.currentVersion,
            activeProfileID: active,
            profiles: profiles
        )
    }

    private func backupCorruptMetadata() {
        let backup = baseDirectory.appendingPathComponent(Self.corruptBackupFileName)
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: metadataURL, to: backup)
    }
}
