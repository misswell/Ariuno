import Foundation
import Security

/// A credential the user explicitly agreed to remember for one web host.
/// Passwords only live in the Keychain and in memory for the fill operation.
struct SavedCredential: Equatable {
    let host: String
    let username: String
    let password: String
    let updatedAt: Date
}

/// Settings-list representation. Never contains the password.
struct SavedCredentialSummary: Identifiable, Equatable {
    var id: String { host }
    let host: String
    let username: String
}

enum CredentialStoreError: Error, Equatable {
    case emptyHost
    case emptyUsername
    case keychain(OSStatus)
    case malformedPayload
}

/// Per-host, on-device-only Keychain storage for the optional "记住密码" feature.
///
/// - One item per host, stored as a generic password with the app-specific service.
/// - `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: not available while locked, never synced
///   to iCloud Keychain, and not migrated to another device.
/// - No password is written to UserDefaults, diagnostics or logs.
final class CredentialStore {
    static let defaultService = "com.misswell.Ariuno.web-passwords"

    private let service: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(service: String = CredentialStore.defaultService) {
        self.service = service
    }

    var isEmpty: Bool {
        summaries().isEmpty
    }

    /// Returns the saved credential for the given host, or nil when nothing is stored.
    func credential(for host: String) -> SavedCredential? {
        guard let normalized = Self.normalizedHost(host) else { return nil }
        var query = baseQuery(host: normalized)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        guard let payload = try? decoder.decode(Payload.self, from: data) else { return nil }
        return SavedCredential(
            host: normalized,
            username: payload.username,
            password: payload.password,
            updatedAt: payload.updatedAt
        )
    }

    /// Saves or replaces the single credential for a host. Empty credentials are rejected.
    func save(host: String, username: String, password: String, updatedAt: Date = Date()) throws {
        guard let normalized = Self.normalizedHost(host) else {
            throw CredentialStoreError.emptyHost
        }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else {
            throw CredentialStoreError.emptyUsername
        }
        guard !password.isEmpty else {
            throw CredentialStoreError.emptyUsername
        }

        let payload = Payload(username: trimmedUser, password: password, updatedAt: updatedAt)
        guard let data = try? encoder.encode(payload) else {
            throw CredentialStoreError.malformedPayload
        }

        // Replace any previous credential for this host so only one row can exist.
        SecItemDelete(baseQuery(host: normalized) as CFDictionary)

        var attributes = baseQuery(host: normalized)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CredentialStoreError.keychain(status)
        }
    }

    func delete(host: String) throws {
        guard let normalized = Self.normalizedHost(host) else {
            throw CredentialStoreError.emptyHost
        }
        let status = SecItemDelete(baseQuery(host: normalized) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    func clearAll() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    /// Host + username only; the password is never exposed to the settings UI.
    func summaries() -> [SavedCredentialSummary] {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let host = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let payload = try? decoder.decode(Payload.self, from: data) else {
                return nil
            }
            return SavedCredentialSummary(host: host, username: payload.username)
        }
        .sorted { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }
    }

    // MARK: - Private

    private struct Payload: Codable {
        let username: String
        let password: String
        let updatedAt: Date
    }

    private func baseQuery(host: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        if let host {
            query[kSecAttrAccount as String] = host
        }
        return query
    }

    static func normalizedHost(_ host: String) -> String? {
        let normalized = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}
