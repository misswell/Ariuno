import Foundation

/// A local browser account. A profile owns one WebKit data space, one tab manager and one
/// library (bookmarks/history/recently closed). It never stores credentials, cookies, tokens
/// or any cloud account information.
///
/// The default profile keeps a stable local UUID purely for metadata and per-profile storage
/// keys. Its WebKit data space is always `WKWebsiteDataStore.default()` so upgrading from the
/// single-profile browser keeps every existing login, tab, history entry and bookmark.
struct BrowserProfile: Codable, Identifiable, Equatable {
    /// Fixed identity for the migrated/default profile. Never regenerate this value: it is
    /// the UserDefaults namespace for future per-profile settings and the stable display key.
    static let defaultID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    let id: UUID
    var name: String
    var iconName: String
    let createdAt: Date
    var lastUsedAt: Date
    let isDefault: Bool

    static func makeDefault(now: Date = Date()) -> BrowserProfile {
        BrowserProfile(
            id: defaultID,
            name: "默认",
            iconName: "person.crop.circle",
            createdAt: now,
            lastUsedAt: now,
            isDefault: true
        )
    }

    static func make(
        name: String,
        iconName: String = "person.crop.circle",
        now: Date = Date()
    ) -> BrowserProfile {
        BrowserProfile(
            id: UUID(),
            name: name,
            iconName: iconName,
            createdAt: now,
            lastUsedAt: now,
            isDefault: false
        )
    }

    /// Display fallback for metadata written by an older/broken build.
    static func sanitizedName(_ value: String, isDefault: Bool) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(40)) }
        return isDefault ? "默认" : "浏览器账户"
    }

    static func sanitizedIconName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "person.crop.circle" : trimmed
    }
}
