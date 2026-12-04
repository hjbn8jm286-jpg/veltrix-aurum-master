import AURUMCore
import Foundation
import XCTest

final class NativitasNativeTests: XCTestCase {
    private var repoRoot: URL {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { u.deleteLastPathComponent() }
        return u
    }

    func testZeroWebKitOrWKWebViewInAllNativeSwiftSources() throws {
        let macSrc = repoRoot.appendingPathComponent("native/macos/AURUMIV/Sources")
        let iosSrc = repoRoot.appendingPathComponent("native/ios/AURUMIV/Sources")
        let fm = FileManager.default
        var scannedCount = 0
        for root in [macSrc, iosSrc] {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
                XCTFail("Missing sources dir \(root.path)")
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                scannedCount += 1
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                XCTAssertFalse(content.contains("import WebKit"), "WebKit forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("WKWebView"), "WKWebView forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("LocalWebView"), "LocalWebView forbidden in \(fileURL.path)")
                XCTAssertFalse(content.contains("127.0.0.1:8791"), "localhost HTTP UI forbidden in \(fileURL.path)")
            }
        }
        XCTAssertGreaterThanOrEqual(scannedCount, 12, "Expected native Swift files across macOS and iOS")
    }

    func testFourMainTabsStrictlyEnforced() {
        XCTAssertEqual(AurumMainTab.allCases, [.chat, .letters, .memory, .me])
        XCTAssertEqual(AurumMainTab.allCases.count, 4)
    }

    func testCoreIPCClientRealBootInviteAndCleanShutdown() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let client = CoreIPCClient(coreRoot: repoRoot)
        let snap = try await client.start(
            passphrase: "XCTest-Native-Passphrase-2026",
            dataDir: tmpDir,
            displayName: "Swift XCTest User",
            deviceLabel: "macOS XCTest",
            fastKDF: true
        )
        XCTAssertTrue(client.isRunning)
        XCTAssertEqual(snap["ipc_transport"] as? String, "stdio-jsonrpc-2.0")
        XCTAssertEqual(snap["localhost_http_ui_server"] as? Bool, false)

        let diag = try await client.call(method: "diagnostics.get")
        XCTAssertEqual(diag["version"] as? String, "0.6.0-nativitas")
        XCTAssertEqual(diag["webview_used"] as? Bool, false)
        XCTAssertEqual(diag["localhost_http_ui_server"] as? Bool, false)

        let inv = try await client.call(method: "binding.invite", params: ["ttl_hours": 12])
        XCTAssertNotNil(inv["invite_code"])
        XCTAssertNotNil(inv["invite_token"])

        client.stop()
        XCTAssertFalse(client.isRunning)
    }

    @MainActor
    func testAppStoreEndToEndNativeStateHydration() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-store-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = AurumAppStore(ipc: CoreIPCClient(coreRoot: repoRoot), dataDirectory: tmpDir)
        await store.boot(
            passphraseOverride: "XCTest-Store-Secret-2026",
            displayName: "Lin Native",
            fastKDF: true
        )
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isBooting)
        XCTAssertNotNil(store.identity)
        XCTAssertEqual(store.selectedTab, .chat)
        XCTAssertFalse(store.isBound)
        XCTAssertFalse(store.bookEligibility.unlocked)

        await store.createInvite(ttlHours: 24)
        XCTAssertNotNil(store.latestInvite?.inviteCode)

        let exportFile = tmpDir.appendingPathComponent("personal.json")
        await store.exportPersonalData(to: exportFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportFile.path))

        store.shutdown()
        XCTAssertFalse(store.ipc.isRunning)
    }
}
