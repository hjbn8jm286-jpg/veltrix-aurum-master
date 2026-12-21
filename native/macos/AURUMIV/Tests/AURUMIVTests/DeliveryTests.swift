import Foundation
import XCTest
@testable import AURUMCore

final class DeliveryTests: XCTestCase {
    func testQueueSummaryFallback() {
        let old = DeliverySummary(["pending_count":3])
        XCTAssertEqual(old.total,3)
        XCTAssertFalse(old.hasBreakdown)
        XCTAssertFalse(DeliverySummary(["pending_count":1,"pending_summary":["messages":1]]).hasBreakdown)
        XCTAssertFalse(DeliverySummary(["pending_count":1,"pending_summary":["messages":Int.max,"updates":0,"attachments":1]]).hasBreakdown)
        XCTAssertFalse(DeliverySummary(["pending_count":3,"pending_summary":["messages":1,"updates":0,"attachments":1]]).hasBreakdown)
    }

    @MainActor
    func testPortableBackupCompatibility() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let seed = UUID().uuidString
        let bridge = try AurumRustBridge(stateFile:folder.appendingPathComponent("state.enc"),passphrase:seed)
        defer { bridge.close() }
        let legacy = try bridge.invokeSync(op:"backup.export",args:["backup_passphrase":seed])
        let file = folder.appendingPathComponent("legacy.aurumbak")
        try JSONSerialization.data(withJSONObject:legacy).write(to:file)
        try await PortableHistory.verify(file,password:seed)
        try Data("AURUM-HISTORY-1\n".utf8).write(to:file)
        do {
            try await PortableHistory.verify(file,password:seed)
            XCTFail("empty archive accepted")
        } catch PortableHistory.Failure.invalid {}
    }

    @MainActor
    func testDeliveryEndpoints() async throws {
        for bad in ["http://192.0.2.1","http://localhost.example.org","https://a:b@relay.test","https://relay.test/?token=test","https://relay.test/other","file:///tmp/file"] {
            XCTAssertNil(AurumZeroPythonRelay.normalized(bad))
        }
        XCTAssertEqual(AurumZeroPythonRelay.normalized("https://example.org/"), "https://example.org")
    }

    @MainActor
    func testMailboxPrivacyPolicy() throws {
        typealias Relay = AurumZeroPythonRelay
        let incoming: [String:Any] = ["kind":"chat","received":true]
        XCTAssertTrue(Relay.isNewContent(incoming))
        XCTAssertFalse(Relay.isNewContent(["kind":"file","received":true,"duplicate":true]))
        XCTAssertFalse(Relay.isNewContent(["kind":"delivery_receipt","received":true]))
        XCTAssertFalse(Relay.isNewContent(["kind":"read_receipt","received":true]))
        let midnight = Date(timeIntervalSince1970:0)
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = TimeZone(secondsFromGMT:0)!
        var prefs: [String:Any] = ["quiet_mode":false,"quiet_hours":["enabled":true,"start":"22:00","end":"08:00"]]
        XCTAssertFalse(Relay.allowsNotice(prefs,at:midnight,calendar:cal))
        let morning = midnight.addingTimeInterval(8*3600)
        XCTAssertTrue(Relay.allowsNotice(prefs,at:morning,calendar:cal))
        prefs["quiet_mode"] = true
        XCTAssertFalse(Relay.allowsNotice(prefs,at:morning,calendar:cal))
        prefs["quiet_mode"] = false
        prefs["quiet_hours"] = ["enabled":true,"start":"10:00","end":"10:00"]
        XCTAssertFalse(Relay.allowsNotice(prefs,at:morning,calendar:cal))
        XCTAssertFalse(Relay.allowsNotice([:],at:morning))
        XCTAssertEqual((0...6).map { Relay.delay($0) },[3,6,12,24,48,60,60])
    }

    @MainActor
    func testOrdinaryChat() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["AURUM_TEST_RELAY"], endpoint.hasPrefix("http://127.0.0.1:") else {
            throw XCTSkip("Run scripts/test_delivery.py to create a loopback relay.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let seed = UUID().uuidString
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
        let unpaired = await a.sendTextMessage("unpaired")
        XCTAssertFalse(unpaired)
        XCTAssertTrue(a.messages.isEmpty)
        let invitation = await b.exportOwnIdentityBundleJSON()
        await a.bindWithPeerIdentityBundleJSON(try XCTUnwrap(invitation))
        let response = await a.exportOwnIdentityBundleJSON()
        await b.bindWithPeerIdentityBundleJSON(try XCTUnwrap(response))
        XCTAssertTrue(a.isBound && b.isBound)
        XCTAssertEqual(a.safetyNumber,b.safetyNumber)
        let text = "AURUM-test-你好-🔒"
        let sent = await a.sendTextMessage(text)
        XCTAssertTrue(sent)
        let id = try XCTUnwrap(a.messages.last?.msgId)
        XCTAssertEqual(a.messages.last?.deliveryState,"queued")
        a.shutdown()
        a = await boot("a")
        XCTAssertEqual(a.messages.last?.msgId,id)
        a.nativeRelay.configure(endpoint,save:false)
        b.nativeRelay.configure(endpoint,save:false)
        func exchange(_ predicate: () -> Bool) async throws {
            for _ in 0..<90 {
                await a.nativeRelay.sync()
                await b.nativeRelay.sync()
                if predicate() { return }
                try await Task.sleep(nanoseconds:100_000_000)
            }
            XCTFail("delivery timeout: \(a.nativeRelay.status) / \(b.nativeRelay.status)")
        }
        try await exchange { a.messages.last?.deliveryState == "delivered" }
        XCTAssertEqual(b.messages.count,1)
        XCTAssertEqual(b.messages.first?.text,text)
        XCTAssertFalse(b.diagnosticsJSON.contains("AURUM-test-"))
        XCTAssertNotNil(b.nativeRelay.lastSuccess)
        XCTAssertEqual(b.messages.first?.msgId,id)
        XCTAssertTrue(b.readSent.isEmpty)
        b.nativeRelay.read(id)
        XCTAssertFalse(b.readSent.contains(id))
        await b.updatePrefs(readReceipts:true)
        b.nativeRelay.networkChanged(false)
        let beforeRead = b.nativeRelay.pending
        b.nativeRelay.read(id)
        b.nativeRelay.read(id)
        XCTAssertEqual(b.nativeRelay.pending, beforeRead + 1, "Duplicate read must not add a phantom delivery")
        b.nativeRelay.networkChanged(true)
        try await exchange { a.messages.last?.deliveryState == "read" }
        b.nativeRelay.networkChanged(false)
        b.replyingTo = b.messages.first
        let reply = await b.sendTextMessage("AURUM-return")
        XCTAssertTrue(reply)
        await b.nativeRelay.sync()
        XCTAssertEqual(b.messages.last?.deliveryState,"queued")
        b.nativeRelay.networkChanged(true)
        b.nativeRelay.retryPending(try XCTUnwrap(b.messages.last?.msgId))
        // Automatic drain after connectivity is restored, without manual sync on the sender.
        for _ in 0..<60 {
            if b.messages.last?.deliveryState != "queued" { break }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        XCTAssertNotEqual(b.messages.last?.deliveryState,"queued")
        try await exchange { b.messages.last?.deliveryState == "delivered" }
        XCTAssertEqual(a.messages.last?.text,"> \(text)\n\nAURUM-return")
        await a.toggleFavoriteMessage(try XCTUnwrap(a.messages.last))
        XCTAssertTrue(a.messages.last?.favorited == true)
        await a.sendLetter(title:"note",body:"AURUM-private-letter")
        try await exchange { b.letters.count == 1 }
        XCTAssertEqual(a.messages.count,2)
        XCTAssertEqual(b.messages.count,2)
        XCTAssertTrue(a.nativeRelay.registered && b.nativeRelay.registered)

        // The original file becomes unavailable before a retry. Only sealed bytes may be reused.
        a.nativeRelay.configure("",save:false)
        let file = folder.appendingPathComponent("AURUM-private-fixture.bin")
        let payload = Data("AURUM-test-secret-attachment".utf8) + Data((0...255).map { UInt8($0) })
        try payload.write(to:file)
        await a.sendFileAttachment(url:file)
        let fileId = try XCTUnwrap(a.messages.last?.msgId)
        XCTAssertEqual(a.messages.last?.deliveryState,"queued")
        try FileManager.default.removeItem(at:file)
        a.shutdown()
        a = await boot("a")
        XCTAssertEqual(a.messages.last?.msgId,fileId)
        let updates = a.nativeRelay.summary.updates
        for number in 0..<34 {
            let accepted = await a.sendTextMessage("AURUM-test-backlog-\(number)")
            XCTAssertTrue(accepted)
        }
        let batch = Set(a.messages.suffix(34).map(\.msgId)).union([fileId])
        XCTAssertEqual(batch.count,35)
        let queued = a.nativeRelay.summary
        XCTAssertTrue(queued.hasBreakdown)
        XCTAssertEqual(queued.messages,34)
        XCTAssertEqual(queued.attachments,1)
        XCTAssertEqual(queued.total,35+updates)
        a.shutdown()
        XCTAssertEqual(a.nativeRelay.pending,0)
        a = await boot("a")
        XCTAssertEqual(a.nativeRelay.summary,queued)
        XCTAssertFalse(a.nativeRelay.canRetry)
        a.nativeRelay.configure(endpoint,save:false)
        try await exchange {
            a.nativeRelay.pending == 0 &&
            a.messages.filter { batch.contains($0.msgId) && $0.deliveryState == "delivered" }.count == batch.count
        }
        let received = b.messages.map(\.msgId).filter { batch.contains($0) }
        XCTAssertEqual(Set(received),batch)
        XCTAssertEqual(received.count,batch.count)
        XCTAssertEqual(b.messages.filter { $0.msgId == fileId }.count,1)
        let saved = await b.downloadAttachment(msgId:fileId,outputDir:folder)
        XCTAssertEqual(saved,file)
        XCTAssertFalse(b.diagnosticsJSON.contains("file_key_b64"))
        XCTAssertFalse(b.diagnosticsJSON.contains("AURUM-private-fixture"))
        XCTAssertEqual(try Data(contentsOf:file),payload)
        let existing = Data("do not overwrite".utf8)
        try existing.write(to:file)
        let again = await b.downloadAttachment(msgId:fileId,outputDir:folder)
        XCTAssertNil(again)
        XCTAssertEqual(try Data(contentsOf:file),existing)
        a.nativeRelay.configure("",save:false)
        let backup = folder.appendingPathComponent("offline.aurumbak")
        try await PortableHistory.export(try XCTUnwrap(a.rustBridge),relay:a.nativeRelay,to:backup,password:seed)
        let fresh = await boot("new")
        defer { fresh.shutdown() }
        let target = try XCTUnwrap(fresh.rustBridge)
        do {
            try await PortableHistory.verify(backup,password:seed+"wrong",destination:target,relay:fresh.nativeRelay)
            XCTFail("wrong password accepted")
        } catch PortableHistory.Failure.invalid {}
        var damage = try Data(contentsOf:backup)
        damage[damage.count-1] ^= 1
        let corrupt = folder.appendingPathComponent("corrupt.aurumbak")
        try damage.write(to:corrupt)
        do {
            try await PortableHistory.verify(corrupt,password:seed,destination:target,relay:fresh.nativeRelay)
            XCTFail("corrupt file accepted")
        } catch PortableHistory.Failure.invalid {}
        await fresh.refreshSnapshot()
        XCTAssertTrue(fresh.messages.isEmpty)
        try await PortableHistory.verify(backup,password:seed,destination:target,relay:fresh.nativeRelay)
        await fresh.refreshSnapshot()
        XCTAssertEqual(fresh.messages.map(\.msgId),a.messages.map(\.msgId))
        XCTAssertEqual(fresh.messages.dropFirst().first?.favorited,true)
        XCTAssertEqual(fresh.letters.count,1)
        let (_,bytes) = try await fresh.nativeRelay.openFile(id:fileId)
        XCTAssertEqual(bytes,payload)
        do {
            try await PortableHistory.verify(backup,password:seed,destination:target,relay:fresh.nativeRelay)
            XCTFail("non-empty vault overwritten")
        } catch PortableHistory.Failure.notEmpty {}
    }
}
