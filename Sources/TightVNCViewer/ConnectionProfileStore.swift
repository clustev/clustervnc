import Foundation
import Security

struct SavedConnectionProfile: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var host: String
    var port: String
    var useSSHTunnel: Bool?
    var sshEndpoint: String?
    var sshPort: String?
    var colorDepth: Int?
    var compressionType: String?
    var jpegQuality: Int?
    var compressionLevel: Int?

    var label: String { "\(name) · \(host):\(port)" }
}

@MainActor
enum ProfilePasswordStore {
    private static let service = "org.tightvnc.viewer-swift.connection-profile"
    private static let vaultService = "org.tightvnc.viewer-swift.password-vault"
    private static let vaultAccount = "profiles-v1"
    private static var cachedVault: [String: String]?

    private static var vaultQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: vaultService,
         kSecAttrAccount as String: vaultAccount]
    }

    private static func readVault() throws -> [String: String]? {
        if let cachedVault { return cachedVault }
        var query = vaultQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ProfilePasswordError(status) }
        guard let data = result as? Data,
              let passwords = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw ProfilePasswordError(errSecDecode)
        }
        cachedVault = passwords
        return passwords
    }

    private static func writeVault(_ passwords: [String: String]) throws {
        let data = try JSONEncoder().encode(passwords)
        let query = vaultQuery
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "ClusterVNC saved passwords"
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw ProfilePasswordError(addStatus) }
        } else if status != errSecSuccess {
            throw ProfilePasswordError(status)
        }
        cachedVault = passwords
    }

    static func passwords(for profileIDs: [UUID]) throws -> [UUID: String] {
        if let vault = try readVault() {
            return Dictionary(uniqueKeysWithValues: profileIDs.map { ($0, vault[$0.uuidString] ?? "") })
        }
        var vault: [String: String] = [:]
        for id in profileIDs {
            if let password = try legacyPassword(for: id), !password.isEmpty {
                vault[id.uuidString] = password
            }
        }
        // The old Keychain entries are retained so a failed migration never loses passwords.
        try writeVault(vault)
        return Dictionary(uniqueKeysWithValues: profileIDs.map { ($0, vault[$0.uuidString] ?? "") })
    }

    static func password(for profileID: UUID) throws -> String? {
        if let vault = try readVault() { return vault[profileID.uuidString] }
        return try legacyPassword(for: profileID)
    }

    private static func legacyPassword(for profileID: UUID) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ProfilePasswordError(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw ProfilePasswordError(errSecDecode)
        }
        return password
    }

    static func set(_ password: String?, for profileID: UUID) throws {
        if var vault = try readVault() {
            if let password, !password.isEmpty { vault[profileID.uuidString] = password }
            else { vault.removeValue(forKey: profileID.uuidString) }
            try writeVault(vault)
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
        ]
        guard let password, !password.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ProfilePasswordError(status) }
            return
        }
        let value = [kSecValueData as String: Data(password.utf8)]
        let updateStatus = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw ProfilePasswordError(updateStatus) }
        var item = query
        item.merge(value) { _, new in new }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw ProfilePasswordError(status) }
    }

    static func remove(for profileID: UUID) throws {
        var vault = try readVault()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProfilePasswordError(status)
        }
        if vault != nil {
            vault?.removeValue(forKey: profileID.uuidString)
            try writeVault(vault ?? [:])
        }
    }
}

private struct ProfilePasswordError: LocalizedError {
    let status: OSStatus

    init(_ status: OSStatus) { self.status = status }

    var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error"
        return "Could not access the saved connection password: \(message)"
    }
}
