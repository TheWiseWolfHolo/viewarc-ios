import Foundation
import Security
import ViewArcCore

struct AccountVault {
    private let service = "ViewArc.Jellyfin.Account"

    func profiles() throws -> [AccountProfile] {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &raw)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let records = raw as? [[String: Any]] else { throw AccountVaultError.invalidRecord }
        return try records.map { attributes in
            guard let metadata = attributes[kSecAttrGeneric as String] as? Data else {
                throw AccountVaultError.invalidRecord
            }
            do { return try JSONDecoder().decode(AccountProfile.self, from: metadata) }
            catch { throw AccountVaultError.invalidRecord }
        }
        .sorted { lhs, rhs in
            let order = lhs.serverName.localizedStandardCompare(rhs.serverName)
            return order == .orderedSame ? lhs.username.localizedStandardCompare(rhs.username) == .orderedAscending
                : order == .orderedAscending
        }
    }

    func save(_ account: JellyfinAccount) throws {
        let profile = account.profile
        let query = baseQuery(profile)
        let values: [String: Any] = [
            kSecValueData as String: account.keychainCredential,
            kSecAttrGeneric as String: try JSONEncoder().encode(profile),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updated == errSecItemNotFound {
            let record = query.merging(values) { _, new in new }
            let added = SecItemAdd(record as CFDictionary, nil)
            if added == errSecDuplicateItem {
                try check(SecItemUpdate(query as CFDictionary, values as CFDictionary))
            } else {
                try check(added)
            }
        } else {
            try check(updated)
        }
    }

    func account(for profile: AccountProfile) throws -> JellyfinAccount {
        var query = baseQuery(profile)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &raw))
        guard let data = raw as? Data else { throw AccountVaultError.invalidRecord }
        do { return try JellyfinAccount(profile: profile, keychainCredential: data) }
        catch { throw AccountVaultError.invalidRecord }
    }

    func remove(_ profile: AccountProfile) throws {
        let status = SecItemDelete(baseQuery(profile) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func baseQuery(_ profile: AccountProfile? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if let profile { query[kSecAttrAccount as String] = profile.id }
        return query
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw AccountVaultError.keychain(status) }
    }
}

enum AccountVaultError: LocalizedError {
    case invalidRecord
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidRecord: "This Jellyfin account could not be restored from Keychain."
        case .keychain(let status):
            switch status {
            case errSecItemNotFound: "This Jellyfin sign-in is no longer saved on this device."
            case errSecInteractionNotAllowed: "Unlock the device before accessing saved Jellyfin accounts."
            default: "The device could not access Keychain (\(status))."
            }
        }
    }
}
