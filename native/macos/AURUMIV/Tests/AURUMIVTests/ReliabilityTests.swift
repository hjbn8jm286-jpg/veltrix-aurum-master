import Foundation
import XCTest
@testable import AURUMCore

final class ReliabilityTests: XCTestCase {
    @MainActor
    func testRecoveryAndLoad() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["AURUM_STRESS"], let seed = env["AURUM_STRESS_SEED"],
              let endpoint = env["AURUM_TEST_RELAY"], endpoint.hasPrefix("http://127.0.0.1:"),
              let phase = env["AURUM_PHASE"] else { throw XCTSkip("Run scripts/test_reliability.py") }
        let folder = URL(fileURLWithPath:root)
        let marker = folder.appendingPathComponent("queued")
        func boot(_ label:String) async -> AurumAppStore {
            let dir = folder.appendingPathComponent(label)
            let store = AurumAppStore(ipc:CoreIPCClient(coreRoot:dir),dataDirectory:dir)
            // Use ephemeral per-device credentials in CI, never a person's Keychain.
            store.nativeRelay = AurumZeroPythonRelay(credentials:{ _ in seed + "-" + label + "-test-only" })
            await store.boot(passphraseOverride:seed+label, displayName:label, relayURL:"",
                             preferZeroPython:true, productModeOverride:.vita)
            XCTAssertNil(store.errorMessage)
            return store
        }
        var a = await boot("a")
        let b = await boot("b")
        defer { a.shutdown(); b.shutdown() }
        if phase == "crash" {
            let invite = await b.exportOwnIdentityBundleJSON()
            await a.bindWithPeerIdentityBundleJSON(try XCTUnwrap(invite))
            let reply = await a.exportOwnIdentityBundleJSON()
            await b.bindWithPeerIdentityBundleJSON(try XCTUnwrap(reply))
            let cancel = await a.sendTextMessage("cancel fixture")
            XCTAssertTrue(cancel)
            let cid = try XCTUnwrap(a.messages.last?.msgId)
            try a.nativeRelay.cancelPending(cid)
            XCTAssertEqual(a.messages.last?.deliveryState,"cancelled")
            let payload = Data(repeating:0x5a,count:100*1024*1024)
            let id = try a.nativeRelay.queueFile(data:payload,filename:"large.bin")
            guard a.nativeRelay.summary.attachments == 1 else { XCTFail("enqueue failed"); return }
            try Data(id.utf8).write(to:marker,options:.atomic)
            Darwin.kill(getpid(),SIGKILL)
            return
        }
        let fileID = try String(contentsOf:marker,encoding:.utf8)
        XCTAssertEqual(a.messages.last?.msgId,fileID)
        XCTAssertEqual(a.nativeRelay.summary.attachments,1)
        b.nativeRelay.configure(endpoint,save:false)
        a.nativeRelay.configure(endpoint,save:false)
        func waitFor(_ predicate:() -> Bool) async throws {
            for _ in 0..<1500 {
                if predicate() { return }
                try await Task.sleep(nanoseconds:20_000_000)
            }
            throw NSError(domain:"Timeout \(a.nativeRelay.status) / \(b.nativeRelay.status) / \(a.nativeRelay.pending) / \(b.messages.count)",code:1)
        }
        try await waitFor { a.nativeRelay.problem[fileID] != nil }
        XCTAssertThrowsError(try a.nativeRelay.cancelPending(fileID))
        a.shutdown()
        a = await boot("a")
        a.nativeRelay.configure(endpoint,save:false)
        try await waitFor { a.messages.last?.deliveryState == "delivered" && !a.nativeRelay.busy }
        let (_,data) = try await b.nativeRelay.openFile(id:fileID)
        XCTAssertEqual(data,Data(repeating:0x5a,count:100*1024*1024))
        XCTAssertEqual(b.messages.count,1)
        print("PASS interrupted 100 MiB transfer and byte comparison")
        for cycle in 0..<50 {
            a.nativeRelay.networkChanged(false)
            let ok = await a.sendTextMessage("cycle-\(cycle)")
            if !ok { throw URLError(.cannotWriteToFile) }
            XCTAssertEqual(a.nativeRelay.summary.messages,1)
            let target = try XCTUnwrap(a.messages.last?.msgId)
            a.nativeRelay.networkChanged(true)
            try await waitFor { b.messages.last?.msgId == target && a.messages.last?.deliveryState == "delivered" && !a.nativeRelay.busy }
            XCTAssertEqual(a.nativeRelay.pending,0)
        }
        XCTAssertEqual(b.messages.dropFirst().compactMap(\.text),(0..<50).map { "cycle-\($0)" })
        for n in 0..<1000 {
            let ok = await a.sendTextMessage("series-\(n)")
            if !ok { throw URLError(.cannotWriteToFile) }
        }
        for _ in 0..<12000 {
            if b.messages.count >= 1051 && a.nativeRelay.pending == 0 && a.messages.last?.deliveryState == "delivered" { break }
            try await Task.sleep(nanoseconds:25_000_000)
        }
        XCTAssertEqual(a.nativeRelay.pending,0)
        XCTAssertEqual(a.messages.last?.deliveryState,"delivered")
        let rows = Array(b.messages.dropFirst(51))
        XCTAssertEqual(rows.count,1000)
        XCTAssertEqual(Set(rows.map(\.msgId)).count,1000)
        XCTAssertEqual(rows.compactMap(\.text),(0..<1000).map { "series-\($0)" })
        print("PASS 50 offline/online cycles and 1000 unique ordered messages")
        try await waitFor { b.nativeRelay.pending == 0 }
        b.nativeRelay.configure("",save:false)
        let archive = folder.appendingPathComponent("large.aurumbak")
        try await PortableHistory.export(try XCTUnwrap(b.rustBridge),relay:b.nativeRelay,to:archive,password:seed)
        let migrated = await boot("migrated")
        defer { migrated.shutdown() }
        try await PortableHistory.verify(archive,password:seed,destination:try XCTUnwrap(migrated.rustBridge),relay:migrated.nativeRelay)
        await migrated.refreshSnapshot()
        XCTAssertEqual(migrated.messages.map(\.msgId),b.messages.map(\.msgId))
        XCTAssertFalse(migrated.isBound)
        let (_,recovered) = try await migrated.nativeRelay.openFile(id:fileID)
        XCTAssertEqual(recovered,data)
        print("PASS offline restore 1051 entries + 100 MiB on new device")
        let synced = await boot("synchronized")
        defer { synced.shutdown() }
        let host = b.nativeRelay.mirror, guest = synced.nativeRelay.mirror
        host.host(advertise:false)
        try await waitFor { host.port != nil && !host.invitation.isEmpty }
        guest.join(host.invitation,loopback:try XCTUnwrap(host.port))
        try await waitFor { guest.lastSync != nil && host.lastSync != nil }
        XCTAssertEqual(synced.messages.map(\.msgId),b.messages.map(\.msgId))
        XCTAssertEqual(guest.receivedBlocks,26)
        let (_,mirrored) = try await synced.nativeRelay.openFile(id:fileID)
        XCTAssertEqual(mirrored,data)
        await b.addSharedTodo(title:"sync task",dueDate:nil)
        try await waitFor { synced.collabTodos.count == 1 }
        XCTAssertEqual(guest.receivedBlocks,26)
        await synced.toggleSharedTodo(try XCTUnwrap(synced.collabTodos.first))
        try await waitFor { b.collabTodos.first?.completed == true }
        XCTAssertEqual(host.receivedBlocks,0)
        print("PASS bidirectional 1051-entry mirror, 100 MiB and ciphertext reuse")
    }
}
