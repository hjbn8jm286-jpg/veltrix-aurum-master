import Foundation
import XCTest
@testable import AURUMCore

final class AppleMirrorTests:XCTestCase {
    @MainActor
    func testExternalApplePeer() async throws {
        guard let folder = ProcessInfo.processInfo.environment["AURUM_MIRROR_TEST_DIR"] else {
            throw XCTSkip("Run scripts/test_device_sync.py with a dedicated Apple client")
        }
        let root = URL(fileURLWithPath:folder)
        let store = AurumAppStore(ipc:CoreIPCClient(coreRoot:root),dataDirectory:root)
        store.nativeRelay = AurumZeroPythonRelay(credentials:{ _ in UUID().uuidString })
        defer { store.shutdown() }
        await store.boot(passphraseOverride:UUID().uuidString,displayName:"Mac Fixture",relayURL:"",
                         preferZeroPython:true,productModeOverride:.vita)
        let engine = try XCTUnwrap(store.rustBridge)
        let challenge = "mac-" + UUID().uuidString
        let sync = store.nativeRelay.mirror
        _ = try engine.invokeSync(op:"message.local_send",args:["body":challenge])
        _ = try engine.invokeSync(op:"letter.send_local",args:["body":"letter"])
        _ = try engine.invokeSync(op:"memory.publish",args:["body":"memory"])
        await store.saveSharedNote(title:"note",content:"body")
        await store.addSharedEvent(title:"event",date:"2027-01-01",notes:"fixture")
        await store.addSharedTodo(title:"task",dueDate:nil)
        let id = try XCTUnwrap(store.messages.first?.msgId)
        let file = root.appendingPathComponent("from-Mac.bin")
        try Data(repeating:0x31,count:5*1024*1024+7).write(to:file)
        try store.nativeRelay.saveForDevices(text:"",file:file)
        try FileManager.default.removeItem(at:file)
        XCTAssertEqual(store.messages.count,1)
        sync.host()
        func wait(_ predicate:() -> Bool) async throws {
            for _ in 0..<500 {
                if predicate() { return }
                try await Task.sleep(nanoseconds:200_000_000)
            }
            throw NSError(domain:"Sync timeout · " + sync.status,code:1)
        }
        try await wait { !sync.invitation.isEmpty }
        let physical = ProcessInfo.processInfo.environment["AURUM_PHYSICAL_LINK"] == "1"
        if physical {
            let address = try XCTUnwrap(AurumCallMediaBridge.primaryLANAddress())
            let port = try XCTUnwrap(sync.port)
            try Data("\(address):\(port.rawValue)".utf8).write(to:root.appendingPathComponent("address"),options:.atomic)
        }
        try Data(sync.invitation.utf8).write(to:root.appendingPathComponent("code"),options:.atomic)
        try await wait { store.messages.count == 2 && store.messages.last?.text == "tablet-"+challenge &&
            store.messages.first?.favorited == true && store.collabTodos.first?.completed == true }
        if physical {
            let transfer = UUID(), nonce = UUID()
            let trial = try ContinuumTrial(transfer:transfer,nonce:nonce,safety:sync.invitation,initiator:false,
                                            host:try XCTUnwrap(sync.peerAddress))
            defer { trial.stop() }
            let port = try await trial.listen()
            let request = "av|\(transfer.uuidString)|\(nonce.uuidString)|\(port)"
            _ = try engine.invokeSync(op:"message.local_send",args:["body":request])
            try await trial.verify()
            XCTAssertTrue(trial.verified)
            print("PASS physical peer returned encrypted synthetic PCM and decoded H264")
        } else {
            _ = try engine.invokeSync(op:"message.local_send",args:["body":"ack-"+challenge])
        }
        try await wait { store.messages.count == 4 && store.messages.last?.text == "done-"+challenge }
        let inbox = try store.nativeRelay.ownItems()
        XCTAssertEqual(inbox.count,3)
        XCTAssertTrue(inbox.contains(where:{ $0.body == "return-"+challenge }))
        let response = try XCTUnwrap(inbox.first(where:{ $0.body == "from-tablet.bin" }))
        let (_,bytes) = try await store.nativeRelay.openFile(id:response.id)
        XCTAssertEqual(bytes,Data(repeating:0x76,count:4*1024*1024+17))
        XCTAssertEqual(store.messages.first?.msgId,id)
        XCTAssertFalse(store.isBound)
        XCTAssertEqual(store.nativeRelay.pending,0)
        XCTAssertEqual(store.collabTodos.count,1)
        print("PASS separate Apple peer: bidirectional sync, two multipart files, isolated identities and acknowledgement")
    }
}
