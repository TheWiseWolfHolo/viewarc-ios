import Foundation
import Security

actor AITranslationKeychain {
    static let shared = AITranslationKeychain()

    private let service = "app.viewarc.live-translation"

    func key(for slot: AITranslationPreferences.Slot, at url: URL) throws -> String? {
        var query = attributes(for: slot, at: url)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &raw)
        if result == errSecItemNotFound { return nil }
        try check(result)
        guard let data = raw as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw AITranslationConfigurationError.keychainUnavailable
        }
        return text
    }

    func store(_ key: String, for slot: AITranslationPreferences.Slot, at url: URL) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_096,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AITranslationConfigurationError.invalidKey
        }
        let query = attributes(for: slot, at: url)
        let values: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            try check(SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil))
        } else {
            try check(result)
        }
    }

    func remove(for slot: AITranslationPreferences.Slot, at url: URL) throws {
        let result = SecItemDelete(attributes(for: slot, at: url) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }

    private func attributes(for slot: AITranslationPreferences.Slot, at url: URL) -> [String: Any] {
        // An edited server address must not receive the key previously saved for another origin.
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccount as String: slot.rawValue + "|" + Self.origin(for: url),
        ]
    }

    static func origin(for url: URL) -> String {
        [url.scheme?.lowercased() ?? "", url.host?.lowercased() ?? "", String(url.port ?? 443)].joined(separator: "|")
    }

    private func check(_ result: OSStatus) throws {
        guard result == errSecSuccess else { throw AITranslationConfigurationError.keychainUnavailable }
    }
}
