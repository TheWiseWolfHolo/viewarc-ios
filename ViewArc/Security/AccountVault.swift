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
        let decoder = JSONDecoder()
        return records.compactMap { attributes -> AccountProfile? in
            guard let metadata = attributes[kSecAttrGeneric as String] as? Data,
                  let profile = try? decoder.decode(AccountProfile.self, from: metadata),
                  attributes[kSecAttrAccount as String] as? String == profile.id else {
                return nil
            }
            return profile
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
        let metadata = try JSONEncoder().encode(profile)
        try check(KeychainStore.save(account.keychainCredential, matching: query, metadata: metadata))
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
