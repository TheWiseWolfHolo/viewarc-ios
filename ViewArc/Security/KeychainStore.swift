import Foundation
import Security

enum KeychainStore {
    static func save(_ data: Data, matching query: [String: Any], metadata: Data? = nil) -> OSStatus {
        var values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let metadata { values[kSecAttrGeneric as String] = metadata }

        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        let record = query.merging(values) { _, new in new }
        let added = SecItemAdd(record as CFDictionary, nil)
        if added == errSecDuplicateItem { return SecItemUpdate(query as CFDictionary, values as CFDictionary) }
        return added
    }
}
