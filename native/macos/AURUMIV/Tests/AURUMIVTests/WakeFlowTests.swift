import Foundation
import ImageIO
import XCTest
@testable import AURUMCore

final class WakeFlowTests: XCTestCase {
    @MainActor
    func testNotificationAndSessionPolicy() async throws {
        typealias Relay = AurumZeroPythonRelay
        let t = ContinuousClock.now
        XCTAssertTrue(Relay.noticeDue(last:nil,now:t))
        XCTAssertFalse(Relay.noticeDue(last:t,now:t + .seconds(11)))
        XCTAssertTrue(Relay.noticeDue(last:t,now:t + .seconds(12)))
        for kind in ["session_ready","read_receipt","delivery_receipt"] {
            XCTAssertFalse(Relay.isNewContent(["received":true, "kind":kind]))
        }
        XCTAssertFalse(Relay.isNewContent(["received":true,"kind":"chat","duplicate":true]))
        XCTAssertTrue(Relay.isNewContent(["received":true,"kind":"chat"]))
    }

    @MainActor
    func testInvitationFormat() async throws {
        let raw = #"{"protocol":"aurum-iv/2","display_name":"测试","v_id":"vid:A","one_time_key":{}}"#
        let now = Date(timeIntervalSince1970:1800000000)
        let code = try PairingCard.encode(raw,endpoint:"https://relay.example",now:now)
        let card = try PairingCard(code,own:"vid:B",now:now)
        XCTAssertEqual(card.endpoint, "https://relay.example")
        XCTAssertEqual(card.name, "测试")
        XCTAssertFalse(try PairingCard(raw,own:"vid:B").modern)
        XCTAssertThrowsError(try PairingCard(code,own:"vid:A",now:now))
        XCTAssertThrowsError(try PairingCard(code,own:"vid:B",now:now.addingTimeInterval(900)))
        XCTAssertThrowsError(try PairingCard(code,own:"vid:B",now:now.addingTimeInterval(-120)))
        for bad in ["http://invalid.example","https://example.org/?x=1","https://a@b.example"] {
            let wrapped = try PairingCard.encode(raw,endpoint:bad,now:now)
            XCTAssertThrowsError(try PairingCard(wrapped,own:"vid:B",now:now))
        }
        let wrong = #"{"protocol":"aurum-iv/2","v_id":"vid:B","domain_id":"a","intended_peer":"other"}"#
        XCTAssertThrowsError(try PairingCard(wrong,own:"vid:A"))
        XCTAssertThrowsError(try PairingCard.readImage(Data([1,2,3])))
    }

    @MainActor
    func testInvitationWakeAndDelivery() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["AURUM_TEST_RELAY"], endpoint.hasPrefix("http://127.0.0.1:") else {
            throw XCTSkip("Use scripts/test_wake_delivery.py")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let seed = UUID().uuidString
        func make(_ name:String) async -> AurumAppStore {
            let root = dir.appendingPathComponent(name)
            let store = AurumAppStore(ipc:CoreIPCClient(coreRoot:root),dataDirectory:root)
            let credential = UUID().uuidString + UUID().uuidString
            store.nativeRelay = AurumZeroPythonRelay(credentials:{ _ in credential })
            await store.boot(passphraseOverride:seed+name,displayName:name,relayURL:"",
                             preferZeroPython:true,productModeOverride:.vita)
            return store
        }
        let a = await make("邀请方"), b = await make("回复方")
        defer { a.shutdown(); b.shutdown() }
        func share(_ source:AurumZeroPythonRelay, to recipient:AurumZeroPythonRelay) throws {
            let code = try PairingCard.encode(source.pairingCode(),endpoint:"https://relay.example")
            let pixels = try XCTUnwrap(PairingCard.qr(code))
            let png = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png,"public.png" as CFString,1,nil))
            CGImageDestinationAddImage(destination,pixels,nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let scanned = try PairingCard.readImage(png as Data)
            XCTAssertEqual(scanned,code)
            let card = try PairingCard(scanned,own:recipient.authVid)
            XCTAssertTrue(recipient.baseURL.isEmpty)
            try recipient.pair(card.bundle,bootstrap:card.modern && !card.reply)
            XCTAssertTrue(recipient.baseURL.isEmpty)
        }
        try share(a.nativeRelay,to:b.nativeRelay)
        try share(b.nativeRelay,to:a.nativeRelay)
        XCTAssertEqual(a.safetyNumber,b.safetyNumber)
        XCTAssertTrue(a.nativeRelay.awaitingHandshake)
        a.nativeRelay.configure(endpoint,save:false)
        b.nativeRelay.configure(endpoint,save:false)
        func until(_ check:()->Bool) async throws {
            let end = ContinuousClock.now + .seconds(14)
            while !check() {
                if ContinuousClock.now > end {
                    XCTFail("Delivery timeout: \(a.nativeRelay.status) / \(b.nativeRelay.status)")
                    throw URLError(.timedOut)
                }
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        try await until { !a.nativeRelay.awaitingHandshake && b.nativeRelay.pending == 0 }
        XCTAssertTrue(a.messages.isEmpty && b.messages.isEmpty)
        var samples = [Int]()
        for n in 0..<30 {
            let sender = n.isMultiple(of:2) ? a : b
            let receiver = n.isMultiple(of:2) ? b : a
            let text = "AURUM-wake-\(n)"
            let start = DispatchTime.now().uptimeNanoseconds
            let sent = await sender.sendTextMessage(text)
            XCTAssertTrue(sent)
            try await until { receiver.messages.last?.text == text }
            samples.append(Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000))
            try await until { sender.messages.last?.deliveryState == "delivered" }
        }
        XCTAssertTrue(a.nativeRelay.fastDelivery || b.nativeRelay.fastDelivery)
        XCTAssertEqual(a.messages.count,30)
        XCTAssertEqual(b.messages.map(\.msgId),a.messages.map(\.msgId))
        let p95 = samples.sorted()[28]
        print("WAKE_METRICS n=30 p95_ms=\(p95) max_ms=\(samples.max()!)")
        XCTAssertLessThan(p95,1000)
        b.nativeRelay.networkChanged(false)
        let offline = await a.sendTextMessage("AURUM-wake-offline")
        XCTAssertTrue(offline)
        try await until { a.nativeRelay.pending == 0 }
        b.nativeRelay.networkChanged(true)
        try await until { b.messages.count == 31 && a.messages.last?.deliveryState == "delivered" }
        XCTAssertEqual(b.messages.last?.text,"AURUM-wake-offline")
    }
}
