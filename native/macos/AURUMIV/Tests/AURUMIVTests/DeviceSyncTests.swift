import Foundation
import XCTest
@testable import AURUMCore

final class DeviceSyncTests:XCTestCase {
    @MainActor
    func testHistorySync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        func make(_ name:String) throws -> (AurumRustBridge,AurumZeroPythonRelay) {
            let dir = root.appendingPathComponent(name)
            let bridge = try AurumRustBridge(stateFile:dir.appendingPathComponent("vault"),passphrase:UUID().uuidString)
            let relay = AurumZeroPythonRelay(credentials:{ _ in UUID().uuidString })
            try relay.attach(root:dir,endpoint:"",engine:{ try bridge.invokeSync(op:$0,args:$1) },refresh:{})
            return (bridge,relay)
        }
        let (a,ar) = try make("a")
        let (b,br) = try make("b")
        defer { ar.stop(); br.stop(); a.close(); b.close() }
        let one = ar.mirror, two = br.mirror
        func until(_ test:() throws -> Bool) async throws {
            for _ in 0..<180 {
                if try test() { return }
                try await Task.sleep(nanoseconds:100_000_000)
            }
            throw NSError(domain:"Timeout: \(one.status) / \(two.status)",code:1)
        }
        func messages(_ engine:AurumRustBridge) throws -> [[String:Any]] {
            try XCTUnwrap(engine.invokeSync(op:"core.snapshot")["messages"] as? [[String:Any]])
        }
        let original = try XCTUnwrap((b.invokeSync(op:"core.snapshot")["identity"] as? [String:Any])?["v_id"] as? String)
        for n in 0..<12 {
            _ = try a.invokeSync(op:"message.local_send",args:["body":"first-\(n)"])
        }
        let id = try XCTUnwrap(messages(a).first?["msg_id"] as? String)
        _ = try b.invokeSync(op:"collab.note_upsert",args:["note_id":"n1","title":"shared","content":"on tablet"])
        one.host(advertise:false)
        try await until { one.port != nil && !one.invitation.isEmpty }
        let port = try XCTUnwrap(one.port)
        let code = one.invitation
        let wrong = String(code.prefix(through:code.lastIndex(of:"|")!)) + Data(repeating:0,count:32).base64EncodedString()
        two.join(wrong,loopback:port)
        try await until { two.status.contains("中断") }
        two.stop()
        XCTAssertTrue(try messages(b).isEmpty)
        two.join(code,loopback:port)
        try await until { try messages(b).count == 12 && one.lastSync != nil && two.lastSync != nil }
        XCTAssertEqual(try messages(b).compactMap { $0["body"] as? String },(0..<12).map { "first-\($0)" })
        XCTAssertEqual((try a.invokeSync(op:"core.snapshot")["notes"] as? [[String:Any]])?.first?["title"] as? String,"shared")
        two.stop()
        _ = try a.invokeSync(op:"message.edit",args:["msg_id":id,"new_text":"updated"])
        _ = try b.invokeSync(op:"message.favorite",args:["msg_id":id,"favorited":true])
        _ = try b.invokeSync(op:"message.local_send",args:["body":"on tablet"])
        two.join(code,loopback:port)
        try await until { try messages(b).first?["body"] as? String == "updated" && messages(a).first?["starred"] as? Bool == true && messages(a).count == 13 }
        try await until { try ar.syncVersion() == br.syncVersion() }
        let stale = try await ar.captureSync(password:code)
        XCTAssertEqual(try br.applySync(stale.envelope,password:code),0)
        XCTAssertThrowsError(try br.applySync(stale.envelope,password:wrong))
        _ = try a.invokeSync(op:"message.recall",args:["msg_id":id])
        try await until { try messages(b).first?["recalled"] as? Bool == true }
        _ = try br.applySync(stale.envelope,password:code)
        XCTAssertEqual(try messages(b).first?["recalled"] as? Bool,true)
        _ = try b.invokeSync(op:"message.delete_local",args:["msg_id":id])
        _ = try br.applySync(stale.envelope,password:code)
        XCTAssertEqual(try messages(b).count,12)
        XCTAssertEqual((try b.invokeSync(op:"core.snapshot")["identity"] as? [String:Any])?["v_id"] as? String,original)
        XCTAssertEqual(ar.pending+br.pending,0)
    }
    @MainActor
    func testBonjourDiscovery() async throws {
        guard ProcessInfo.processInfo.environment["AURUM_TEST_BONJOUR"] == "1" else {
            throw XCTSkip("Use AURUM_TEST_BONJOUR=1 on a network-enabled Mac")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let a = try AurumRustBridge(stateFile:root.appendingPathComponent("a"),passphrase:UUID().uuidString)
        let b = try AurumRustBridge(stateFile:root.appendingPathComponent("b"),passphrase:UUID().uuidString)
        let ar = AurumZeroPythonRelay(credentials:{ _ in "unused" })
        let br = AurumZeroPythonRelay(credentials:{ _ in "unused" })
        defer { ar.stop(); br.stop(); a.close(); b.close() }
        try ar.attach(root:root,endpoint:"",engine:{ try a.invokeSync(op:$0,args:$1) },refresh:{})
        try br.attach(root:root,endpoint:"",engine:{ try b.invokeSync(op:$0,args:$1) },refresh:{})
        _ = try a.invokeSync(op:"message.local_send",args:["body":"Bonjour"])
        ar.mirror.host()
        for _ in 0..<50 {
            if !ar.mirror.invitation.isEmpty { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        br.mirror.join(ar.mirror.invitation)
        for _ in 0..<200 {
            if br.mirror.lastSync != nil && ar.mirror.lastSync != nil { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        XCTAssertNotNil(ar.mirror.lastSync,ar.mirror.status)
        XCTAssertNotNil(br.mirror.lastSync,br.mirror.status)
        let messages = try b.invokeSync(op:"core.snapshot")["messages"] as? [[String:Any]]
        XCTAssertEqual(messages?.first?["body"] as? String,"Bonjour")
    }
}
