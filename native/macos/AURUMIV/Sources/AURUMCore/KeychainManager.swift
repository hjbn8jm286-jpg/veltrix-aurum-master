import Foundation
import LocalAuthentication
import Security

/// Native macOS Keychain & Biometric Authentication manager (Touch ID / device owner auth).
public enum KeychainManager {
    public static let service = "com.veltrix.aurum-iv.nativitas"
    public static let legacyService = "com.veltrix.aurum-iv.aeternum"
    public static let vaultAccount = "vault-passphrase"

    public static func loadOrCreateVaultSecret() throws -> String {
        try loadOrCreateVaultSecret(forMode: .vita)
    }

    /// Per-mode vault secrets — VITA and OPERA must not share Keychain material.
    public static func loadOrCreateVaultSecret(forMode mode: AurumProductMode) throws -> String {
        let account = "\(vaultAccount).\(mode.rawValue)"
        if let existing = readSecret(service: service, account: account) {
            return existing
        }
        // VITA inherits legacy single-secret so existing private vaults keep unlocking.
        if mode == .vita {
            if let existing = readSecret(service: service, account: vaultAccount) {
                try? writeSecret(existing, service: service, account: account)
                return existing
            }
            if let migrated = readSecret(service: legacyService, account: vaultAccount) {
                try? writeSecret(migrated, service: service, account: vaultAccount)
                try? writeSecret(migrated, service: service, account: account)
                return migrated
            }
        }
        let fresh = UUID().uuidString + "-" + UUID().uuidString
        try writeSecret(fresh, service: service, account: account)
        if mode == .vita {
            try? writeSecret(fresh, service: service, account: vaultAccount)
        }
        return fresh
    }

    public static func readSecret(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func writeSecret(_ value: String, service: String, account: String) throws {
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw NSError(
                domain: "AURUMIV.Keychain",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "macOS Keychain 写入失败 (OSStatus \(status))"]
            )
        }
    }

    /// Authenticate app unlock using Touch ID or macOS user password (LocalAuthentication).
    public static func authenticateOwner(reason: String = "解锁 AURUM IV 私人空间") async -> Result<Void, Error> {
        await withCheckedContinuation { cont in
            let ctx = LAContext()
            var authError: NSError?
            let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError)
                ? .deviceOwnerAuthenticationWithBiometrics
                : .deviceOwnerAuthentication
            if !ctx.canEvaluatePolicy(policy, error: &authError) {
                cont.resume(returning: .failure(authError ?? NSError(domain: "AURUMIV.Auth", code: -1, userInfo: [NSLocalizedDescriptionKey: "当前设备不支持本地身份验证"])))
                return
            }
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, err in
                if ok {
                    cont.resume(returning: .success(()))
                } else {
                    cont.resume(returning: .failure(err ?? NSError(domain: "AURUMIV.Auth", code: -2, userInfo: [NSLocalizedDescriptionKey: "身份验证已取消"])))
                }
            }
        }
    }
}
