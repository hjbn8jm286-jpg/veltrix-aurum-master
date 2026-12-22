import Foundation
import CryptoKit
import XCTest
@testable import AURUMCore

final class IntroductionTests:XCTestCase {
    @MainActor
    private func open(_ folder:URL,_ label:String,_ seed:String) async throws -> AurumAppStore {
        let path=folder.appendingPathComponent(label)
        let store=AurumAppStore(ipc:CoreIPCClient(coreRoot:path),dataDirectory:path)
        store.nativeRelay=AurumZeroPythonRelay(credentials:{_ in seed+"-"+label})
        await store.boot(passphraseOverride:seed,displayName:label,relayURL:"",preferZeroPython:true,productModeOverride:.vita)
        XCTAssertNil(store.errorMessage)
        return store
    }

    @MainActor
    func testInvitationAndReply() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let seed=UUID().uuidString
        let a=try await open(dir,"A",seed)
        var b=try await open(dir,"B",seed)
        defer { a.shutdown(); b.shutdown() }
        let start=Date()
        let code=try PairingCard.encode(a.nativeRelay.pairingCode(),now:start)
        XCTAssertThrowsError(try PairingCard(code,own:a.nativeRelay.authVid))
        XCTAssertThrowsError(try PairingCard(code,own:b.nativeRelay.authVid,now:start.addingTimeInterval(901)))
        XCTAssertThrowsError(try PairingCard("AURUMIV1:invalid",own:b.nativeRelay.authVid))
        XCTAssertThrowsError(try PairingCard(String(repeating:"!",count:16385),own:b.nativeRelay.authVid))
        let invite=try PairingCard(code,own:b.nativeRelay.authVid)
        XCTAssertFalse(invite.reply)
        XCTAssertFalse(IntroductionStep.reply.accepts(reply:invite.reply))
        XCTAssertNotNil(PairingCard.qr(code))
        XCTAssertFalse(a.isBound || b.isBound)
        try b.nativeRelay.pair(invite.bundle,bootstrap:true)
        XCTAssertTrue(b.isBound)
        b.nativeRelay.rememberIntroduction(.returnCode,matching:b.safetyNumber)
        XCTAssertEqual(b.nativeRelay.introduction,.returnCode)
        b.shutdown()
        b=try await open(dir,"B",seed)
        XCTAssertEqual(b.nativeRelay.introduction,.returnCode)
        let reply=try PairingCard.encode(b.nativeRelay.pairingCode())
        XCTAssertThrowsError(try PairingCard(reply,own:"unrelated"))
        let parsed=try PairingCard(reply,own:a.nativeRelay.authVid)
        XCTAssertTrue(parsed.reply && IntroductionStep.receive.accepts(reply:true))
        try a.nativeRelay.pair(parsed.bundle)
        XCTAssertFalse(a.safetyNumber.isEmpty)
        XCTAssertEqual(a.safetyNumber,b.safetyNumber)
        a.nativeRelay.rememberIntroduction(.finished,matching:"old")
        XCTAssertEqual(a.nativeRelay.introduction,.compare)
        a.nativeRelay.rememberIntroduction(.finished,matching:a.safetyNumber)
        XCTAssertEqual(a.nativeRelay.introduction,.finished)
        XCTAssertEqual(b.nativeRelay.introduction,.returnCode)
        a.nativeRelay.rememberIntroduction(.compare,matching:a.safetyNumber)
        XCTAssertEqual(a.nativeRelay.introduction,.compare)
    }

    @MainActor
    func testDeviceExchange() async throws {
        guard let path=ProcessInfo.processInfo.environment["AURUM_PAIRING_TEST_FOLDER"] else {
            throw XCTSkip("Requires a connected iPad and temporary test directory.")
        }
        let exchange=URL(fileURLWithPath:path)
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        func write(_ value:Any, _ name:String) throws {
            try JSONSerialization.data(withJSONObject:value).write(to:exchange.appendingPathComponent(name),options:.atomic)
        }
        func read(_ name:String) async throws -> [String:Any] {
            let file=exchange.appendingPathComponent(name)
            for _ in 0..<300 {
                if let data=try? Data(contentsOf:file), let body=try? JSONSerialization.jsonObject(with:data) as? [String:Any] {return body}
                try await Task.sleep(nanoseconds:400_000_000)
            }
            throw URLError(.timedOut)
        }
        let mac=try await open(dir,"Alex",UUID().uuidString)
        defer { mac.shutdown() }
        let nonce=UUID().uuidString
        let relay=mac.nativeRelay
        let invitation=try PairingCard.encode(relay.pairingCode())
        try write(["run":nonce,"code":invitation],"input.json")
        let output=try await read("output.json")
        guard output["run"] as? String == nonce else {return XCTFail("stale response")}
        let card=try PairingCard(try XCTUnwrap(output["reply"] as? String),own:relay.authVid)
        guard card.reply && card.modern else {return XCTFail("wrong response")}
        try relay.pair(card.bundle)
        guard mac.isBound,!mac.safetyNumber.isEmpty,Data(SHA256.hash(data:Data((nonce+mac.safetyNumber).utf8))).base64EncodedString()==output["check"] as? String else {return XCTFail("numbers did not match")}
        let core=try XCTUnwrap(mac.rustBridge)
        let incoming=try XCTUnwrap(output["envelopes"] as? [[String:Any]])
        for item in incoming { _=try core.invokeSync(op:"delivery.receive",args:item) }
        let snap=try core.invokeSync(op:"core.snapshot")
        mac.applyRustSnapshot(snap,fallbackDeviceLabel:"Mac")
        XCTAssertTrue(mac.messages.contains(where:{$0.text=="Hello from iPad"}))
        let sent=await mac.sendTextMessage("Hello from Mac")
        XCTAssertTrue(sent)
        let outgoing=try XCTUnwrap(try core.invokeSync(op:"delivery.pending")["envelopes"] as? [[String:Any]])
        try write(outgoing,"return.json")
        let result=try await read("result.json")
        XCTAssertEqual(result["run"] as? String,nonce)
        XCTAssertEqual(result["macToPad"] as? Bool,true)
    }
}
