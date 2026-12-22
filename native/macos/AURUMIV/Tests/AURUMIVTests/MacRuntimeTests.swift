import XCTest
@testable import AURUMCore

final class MacRuntimeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var vault: URL { root.appendingPathComponent("modes/vita") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func select(_ mode: AurumProductMode = .vita, force: Bool = false, rust: Bool = false) throws -> MacRuntime {
        try MacRuntime.select(mode: mode, root: root, vault: vault, forceHybrid: force, requireRust: rust)
    }

    func testFreshDefaultAndForcedHybrid() throws {
        XCTAssertEqual(try select(), .rust)
        XCTAssertEqual(try select(force: true, rust: true), .newHybrid)
    }

    @MainActor
    func testCustomRootReopensSameRustIdentity() async throws {
        let previous = ProcessInfo.processInfo.environment["AURUM_DATA_DIR"]
        setenv("AURUM_DATA_DIR", root.path, 1)
        defer {
            if let previous { setenv("AURUM_DATA_DIR", previous, 1) }
            else { unsetenv("AURUM_DATA_DIR") }
        }
        let pass = UUID().uuidString
        func open() async throws -> AurumIdentity {
            let store = AurumAppStore()
            defer { store.shutdown() }
            await store.boot(passphraseOverride: pass, relayURL: "", productModeOverride: .vita)
            XCTAssertNil(store.errorMessage)
            XCTAssertFalse(store.ipc.isRunning)
            XCTAssertNotNil(store.rustBridge)
            return try XCTUnwrap(store.identity)
        }
        let first = try await open()
        let second = try await open()
        XCTAssertTrue(first == second)
    }

    func testHybridCannotSwitchOrRegenerate() throws {
        let device = vault.appendingPathComponent("device")
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: false)
        XCTAssertThrowsError(try select())
        let db = device.appendingPathComponent("aurum_client.sqlite3")
        try Data([1]).write(to: db)
        XCTAssertEqual(try select(), .hybrid)
        XCTAssertThrowsError(try select(rust: true))
        XCTAssertEqual(try Data(contentsOf: db), Data([1]))
        try Data([2]).write(to: vault.appendingPathComponent("aurum_rust_state.enc"))
        XCTAssertThrowsError(try select())
    }

    func testAmbiguousAndConflictingRoots() throws {
        try Data().write(to: root.appendingPathComponent("client.sqlite"))
        XCTAssertThrowsError(try select())
        try FileManager.default.removeItem(at: root.appendingPathComponent("client.sqlite"))
        try Data().write(to: vault.appendingPathComponent("unknown"))
        XCTAssertThrowsError(try select())
        try Data([1]).write(to: vault.appendingPathComponent("aurum_rust_state.enc"))
        XCTAssertThrowsError(try select(force: true))
    }

    @MainActor
    func testOperaSkipsMessagingEvenWithLegacyDevice() async throws {
        let store = AurumAppStore(dataDirectory: root)
        let dir = store.vaultDirectory(for: .opera)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("device"), withIntermediateDirectories: true)
        await store.boot(passphraseOverride: UUID().uuidString, productModeOverride: .opera)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.ipc.isRunning)
        XCTAssertNil(store.rustBridge)
        XCTAssertNil(store.identity)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["device"])
    }
}
