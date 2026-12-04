import Foundation
import Security

enum KeychainStore {
    static let service = "com.veltrix.aurum-iv.aeternum.ios"

    static func set(_ value: Data, account: String) throws {
        let del: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(del as CFDictionary)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let st = SecItemAdd(add as CFDictionary, nil)
        guard st == errSecSuccess else {
            throw NSError(domain: "KeychainStore", code: Int(st))
        }
    }

    static func get(account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        guard st == errSecSuccess else { return nil }
        return out as? Data
    }
}
