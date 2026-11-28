import Foundation
import Security

/// Stores the destination and its credential as one device-only Keychain item.
struct ConnectionKeychain<Value: Codable> {
    let service: String
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    struct Unavailable: LocalizedError {
        var errorDescription: String? { "Couldn’t access the saved connection. Unlock the device and try again." }
    }

    func read() throws -> Value? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(Value.self, from: data) else { throw Unavailable() }
        return value
    }

    func save(_ value: Value) throws {
        let fields: [String: Any] = [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                     kSecValueData as String: try JSONEncoder().encode(value)]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(fields) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, fields as CFDictionary) }
        }
        guard status == errSecSuccess else { throw Unavailable() }
    }

    func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Unavailable() }
    }
}
