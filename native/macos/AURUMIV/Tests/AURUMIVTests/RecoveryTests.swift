import XCTest
@testable import AURUMCore

final class RecoveryTests: XCTestCase {
    @MainActor
    func testBidirectionalMediaTrial() async throws {
        let transfer = UUID(), nonce = UUID()
        let source = try ContinuumTrial(transfer:transfer, nonce:nonce, safety:"fixture", initiator:true, host:"127.0.0.1")
        let target = try ContinuumTrial(transfer:transfer, nonce:nonce, safety:"fixture", initiator:false, host:"127.0.0.1")
        defer { source.stop(); target.stop() }
        _ = try await source.listen()
        let port = try await target.listen()
        async let response: Void = target.verify()
        try await source.verify(peerPort: port)
        try await response
        XCTAssertTrue(source.verified && target.verified)
    }

    func testMediaFilteringAndValidation() throws {
        var row: [String:Any] = ["id":"a","name":"Photo.JPG","size":66,"timestamp":12345.0,
                                 "outgoing":false,"favorite":true,"caption":"旅行"]
        let item = try XCTUnwrap(ShelfItem(row))
        XCTAssertEqual(ShelfItem.filtered([item],query:"  PHoto ",kind:.photo,starred:true,outgoing:false), [item])
        XCTAssertTrue(ShelfItem.filtered([item],query:"旅行",kind:nil,starred:true,outgoing:true).isEmpty)
        XCTAssertNil(ShelfItem.thumbnail(Data([1,2,3])))
        row["name"] = "../bad"
        XCTAssertNil(ShelfItem(row))
        row["name"] = "x"
        row["size"] = 0
        XCTAssertNil(ShelfItem(row))
    }

    @MainActor
    func testShelfAfterRebinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let seed = UUID().uuidString
        func boot(_ label:String) async -> AurumAppStore {
            let dir = root.appendingPathComponent(label)
            let store = AurumAppStore(ipc:CoreIPCClient(coreRoot:dir), dataDirectory:dir)
            store.nativeRelay = AurumZeroPythonRelay(credentials:{ _ in seed + label })
            await store.boot(passphraseOverride:seed+label,displayName:label,relayURL:"",
                             preferZeroPython:true,productModeOverride:.vita)
            return store
        }
        let a = await boot("one")
        let b = await boot("two")
        let c = await boot("three")
        defer { a.shutdown(); b.shutdown(); c.shutdown() }
        try a.nativeRelay.pair(b.nativeRelay.pairingCode())
        let id = try a.nativeRelay.queueFile(data:Data("first".utf8),filename:"file.txt")
        let old = try a.nativeRelay.mediaIndex()
        let item = try XCTUnwrap(old.items.first)
        try a.nativeRelay.mark(item,scope:old.scope)
        XCTAssertTrue(try XCTUnwrap(a.nativeRelay.mediaIndex().items.first).favorite)
        await a.unbindRelationship()
        XCTAssertThrowsError(try a.nativeRelay.mediaIndex())
        try a.nativeRelay.pair(c.nativeRelay.pairingCode())
        XCTAssertTrue(try a.nativeRelay.mediaIndex().items.isEmpty)
        XCTAssertThrowsError(try a.nativeRelay.mark(item,scope:old.scope))
        do {
            _ = try await a.nativeRelay.openFile(id:id)
            XCTFail("Retired file was readable through a different binding")
        } catch {}
        let newID = try a.nativeRelay.queueFile(data:Data("second".utf8),filename:"file.txt")
        XCTAssertEqual(try a.nativeRelay.mediaIndex().items.map(\.id),[newID])
    }

    func testCameraDraftLimitsAndCleanup() throws {
        XCTAssertTrue(ClipCamera.permitsPreview(error: nil, duration: 120, size: ClipCamera.bytes))
        XCTAssertFalse(ClipCamera.permitsPreview(error: nil, duration: 0.8, size: 100))
        XCTAssertFalse(ClipCamera.permitsPreview(error: nil, duration: .nan, size: 100))
        XCTAssertFalse(ClipCamera.permitsPreview(error: nil, duration: 121, size: 100))
        XCTAssertFalse(ClipCamera.permitsPreview(error: nil, duration: 20, size: ClipCamera.bytes + 1))
        XCTAssertFalse(ClipCamera.permitsPreview(error: CancellationError(), duration: 20, size: 100))
        var draft: ClipFile? = try ClipFile(suffix: "mov")
        let url = try XCTUnwrap(draft?.url)
        try Data([1]).write(to: url)
        draft = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTransferBindingAndReplay() throws {
        let request = AurumContinuum.Handoff(transferID: UUID(), callId: "c", relationshipId: "r",
            fromDeviceId: "a", toDeviceId: "b", host: "127.0.0.1", mediaPort: 1001, epoch: 1, productMode: "vita")
        func ack(call: String = "c", to: String = "b", epoch: UInt32 = 2, stale: Bool = false) -> AurumContinuum.Accept {
            .init(transferID: stale ? UUID() : request.transferID, callId: call, relationshipId: "r",
                  deviceId: to, host: "127.0.0.1", mediaPort: 1002, epoch: epoch)
        }
        var receiver = AurumContinuum.Receiver()
        XCTAssertFalse(receiver.begin(request, call: "other", epoch: 0))
        XCTAssertFalse(receiver.begin(request, call: "c", epoch: 2))
        XCTAssertTrue(receiver.begin(request, call: "c", epoch: 0))
        XCTAssertFalse(receiver.begin(request, call: "c", epoch: 0))
        XCTAssertFalse(receiver.finish(ack(call: "other")))
        XCTAssertFalse(receiver.finish(ack(to: "x")))
        XCTAssertFalse(receiver.finish(ack(epoch: 1)))
        XCTAssertFalse(receiver.finish(ack(stale: true)))
        XCTAssertNil(receiver.cached(request))
        XCTAssertTrue(receiver.finish(ack()))
        XCTAssertEqual(receiver.cached(request), ack())
        XCTAssertFalse(receiver.begin(request, call: "c", epoch: 2))
        var invalid = request.asJSON()
        invalid["epoch"] = Int.max
        XCTAssertNil(AurumContinuum.Handoff.parse(invalid))
        XCTAssertEqual(AurumContinuum.evaluateHandoff(request, localDeviceId: "b", localProductMode: "vita",
            authorizedDeviceIds: [], expectedRelationshipId: "r"), .reject(reason: "source_not_authorized"))
    }

    @MainActor
    func testTimeoutAndCancellationKeepSource() async throws {
        setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1)
        defer { unsetenv("AURUM_CONTINUUM_LOOPBACK") }
        let bridge = AurumCallMediaBridge()
        bridge.configureContinuum(callId: "c", localDeviceId: "a", productMode: "vita", authorizedDeviceIds: ["a","b"])
        try await withTaskCancellationHandler {
            await bridge.start(relationshipId: UUID().uuidString, safetyNumber: UUID().uuidString)
            let port = bridge.listeningPort
            XCTAssertFalse(bridge.announceContinuumHandoff(toDeviceId: "stranger"))
            XCTAssertTrue(bridge.announceContinuumHandoff(toDeviceId: "b"))
            XCTAssertFalse(bridge.announceContinuumHandoff(toDeviceId: "b"))
            try await Task.sleep(for: .milliseconds(5300))
            XCTAssertFalse(bridge.awaitingHandoff)
            XCTAssertTrue(bridge.active)
            XCTAssertEqual(bridge.listeningPort, port)
            XCTAssertTrue(bridge.announceContinuumHandoff(toDeviceId: "b"))
            bridge.cancelHandoff()
            XCTAssertFalse(bridge.awaitingHandoff)
            XCTAssertTrue(bridge.active)
            XCTAssertTrue(bridge.announceContinuumHandoff(toDeviceId: "b"))
            bridge.removeHandoffDevice("b")
            XCTAssertFalse(bridge.awaitingHandoff)
            XCTAssertFalse(bridge.announceContinuumHandoff(toDeviceId: "b"))
            XCTAssertTrue(bridge.active)
            await bridge.stop()
        } onCancel: { Task { @MainActor in await bridge.stop() } }
    }

    @MainActor
    func testLostFirstRequestThenProbeRetainsSource() async throws {
        setenv("AURUM_CONTINUUM_LOOPBACK", "1", 1)
        defer { unsetenv("AURUM_CONTINUUM_LOOPBACK") }
        let call = UUID().uuidString
        let rel = UUID().uuidString
        let secret = UUID().uuidString
        let bridge = AurumCallMediaBridge()
        let peer = AurumCallSignalChannel()
        bridge.configureContinuum(callId: call, localDeviceId: "mac", productMode: "vita", authorizedDeviceIds: ["pad"])
        await bridge.start(relationshipId: rel, safetyNumber: secret)
        try await peer.start(relationshipId: rel, safetyNumber: secret)
        defer { Task { await peer.stop(); await bridge.stop() } }
        var first: AurumContinuum.Handoff?
        peer.onControl = { [weak peer] signal in
            guard case .continuumHandoff(let request) = signal else { return }
            Task { @MainActor in
                guard let first else { first = request; return }
                XCTAssertEqual(request, first)
                let response = AurumContinuum.Accept(probeOnly: true, transferID: request.transferID,
                    callId: call, relationshipId: rel, deviceId: "pad", host: "127.0.0.1", mediaPort: 4002, epoch: 2)
                peer?.announceControl(.continuumAccept(response))
            }
        }
        peer.announceControl(.continuumRoster(.init(callId: call, relationshipId: rel, productMode: "vita",
            devices: ["mac","pad","unknown"], activeDeviceId: "pad", epoch: 0)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(bridge.continuumRosterDevices.contains("unknown"))
        XCTAssertFalse(bridge.announceContinuumHandoff(toDeviceId: "unknown"))
        XCTAssertTrue(bridge.announceContinuumHandoff(toDeviceId: "pad"))
        for _ in 0..<60 where bridge.awaitingHandoff { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(first)
        XCTAssertGreaterThanOrEqual(bridge.continuumRoundtripLatencyMs, 300)
        XCTAssertFalse(bridge.awaitingHandoff)
        XCTAssertTrue(bridge.active)
        XCTAssertEqual(bridge.continuumEpoch, 0)
    }

    func testEncryptedUDPRecoveryAndStop() async throws {
        let master = Data(repeating: 88, count: 32)
        let tx = AurumLiveMediaTransport(cipher: .init(masterSecret: master, initialKid: 1))
        let rx = AurumLiveMediaTransport(cipher: .init(masterSecret: master, initialKid: 1))
        defer { tx.stop(); rx.stop() }
        let first = expectation(description: "first")
        let second = expectation(description: "second")
        rx.onDecryptedFrame = { _, payload, _, counter in
            if payload == Data([1]) { first.fulfill() }
            if payload == Data([2]), counter > 0 { second.fulfill() }
        }
        let port = try await rx.startListening(port: 0)
        try await tx.connect(host: "127.0.0.1", port: port)
        _ = try await tx.sendEncryptedFrame(payload: Data([1]), kind: .audioPCM16)
        await fulfillment(of: [first], timeout: 2)
        let previous = try XCTUnwrap(tx.path.current)
        tx.path.sendFailed(previous, error: URLError(.networkConnectionLost))
        tx.path.sendFailed(previous, error: URLError(.networkConnectionLost))
        for _ in 0..<50 where tx.path.current == nil { try await Task.sleep(for: .milliseconds(40)) }
        let next = try XCTUnwrap(tx.path.current)
        XCTAssertFalse(previous === next)
        tx.path.sendFailed(previous, error: URLError(.networkConnectionLost))
        _ = try await tx.sendEncryptedFrame(payload: Data([2]), kind: .audioPCM16)
        await fulfillment(of: [second], timeout: 2)
        tx.path.sendFailed(next, error: URLError(.networkConnectionLost))
        tx.stop()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(tx.path.current)
    }
}
