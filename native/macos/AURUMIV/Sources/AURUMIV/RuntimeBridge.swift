import Foundation
import Security
import UserNotifications

/// Spawns the Python Aeternum runtime and stores the vault secret in Keychain.
final class RuntimeBridge: ObservableObject {
    static let shared = RuntimeBridge()

    @Published var uiURL: URL?
    @Published var lastError: String?

    private var process: Process?
    private let dataRoot: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("AURUM-IV-Aeternum", isDirectory: true)
    }()

    func start() {
        do {
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            let pass = try loadOrCreateVaultSecret()
            let repo = locateRepoRoot()
            let script = repo.appendingPathComponent("native/macos/run_aeternum_runtime.py")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [
                "python3", script.path,
                "--data-dir", dataRoot.path,
                "--ui-port", "8791",
                "--relay-port", "8790",
                "--passphrase-fd", "3",
            ]
            proc.standardInput = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "AURUM_VAULT_PASSPHRASE")
            env["AURUM_PREFER_OLM"] = "1"
            env["AURUM_REQUIRE_OLM"] = "1"
            env["PYTHONPATH"] = repo.path
            proc.environment = env
            proc.currentDirectoryURL = repo
            try proc.run()
            if let input = proc.standardInput as? Pipe {
                input.fileHandleForWriting.write(Data(pass.utf8))
                input.fileHandleForWriting.write(Data([0x0A]))
                try? input.fileHandleForWriting.close()
            }
            process = proc
            uiURL = URL(string: "http://127.0.0.1:8791/")
            notifyReady()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }

    private func locateRepoRoot() -> URL {
        // Dev: walk up from bundle / source. Packaged .app embeds Resources/AURUM-IV.
        if let res = Bundle.main.resourceURL?.appendingPathComponent("AURUM-IV"),
           FileManager.default.fileExists(atPath: res.path) {
            return res
        }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("aurum_iv").path) {
                return url
            }
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    private func loadOrCreateVaultSecret() throws -> String {
        let service = "com.veltrix.aurum-iv.aeternum"
        let account = "vault-passphrase"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let s = String(data: data, encoding: .utf8) {
            return s
        }
        let fresh = UUID().uuidString + "-" + UUID().uuidString
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(fresh.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw NSError(domain: "AURUMIV", code: Int(addStatus), userInfo: [NSLocalizedDescriptionKey: "Keychain write failed"])
        }
        return fresh
    }

    private func notifyReady() {
        let content = UNMutableNotificationContent()
        content.title = "AURUM IV"
        content.body = "Runtime ready — message content hidden"
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
