import Foundation
import AVFoundation
import XCTest
import CryptoKit
#if os(macOS)
@testable import AURUMCore
#else
import UIKit
import ImageIO
@testable import AURUMIV
#endif

/// Only public pairing codes, sealed test signals, fixture hashes and completion flags use the local rendezvous.
/// All message traffic goes through the same native mailbox as the application.
final class ApplePeerTests: XCTestCase {
    // Synthesize known audio and video locally. The test never requests a microphone or camera.
    private func makeVoice() throws -> ClipFile {
        let target = try ClipFile(suffix:"m4a")
        let out = try AVAudioFile(forWriting:target.url,settings:PrivateClip.audioSettings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:out.processingFormat,frameCapacity:48000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(buffer.frameLength) {
            samples[i] = 0.15 * sin(Float(i) * 0.11519)
        }
        try out.write(from:buffer)
        return target
    }

    #if os(macOS)
    private func makeMovie() async throws -> ClipFile {
        let target = try ClipFile(suffix:"mov")
        let writer = try AVAssetWriter(outputURL:target.url,fileType:.mov)
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:320,AVVideoHeightKey:180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:320,kCVPixelBufferHeightKey as String:180])
        writer.add(input)
        guard writer.startWriting() else { throw ClipError.export }
        writer.startSession(atSourceTime:.zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let deadline = Date(timeIntervalSinceNow:10)
        for n in 0..<36 {
            while !input.isReadyForMoreMediaData {
                guard Date() < deadline else { throw ClipError.export }
                try await Task.sleep(nanoseconds:5_000_000)
            }
            var raw:CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil,pool,&raw)
            let frame = try XCTUnwrap(raw)
            CVPixelBufferLockBaseAddress(frame,[])
            let dst = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
            memset(dst,Int32(32+n*5),CVPixelBufferGetBytesPerRow(frame)*180)
            CVPixelBufferUnlockBaseAddress(frame,[])
            guard adaptor.append(frame,withPresentationTime:CMTime(value:Int64(n),timescale:18)) else {
                throw ClipError.export
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status,.completed)
        return target
    }
    #endif

    private func checkClip(_ clip:PrivateClip) async throws -> String {
        let url = clip.file.url
        if clip.kind == .voice {
            let audio = try AVAudioFile(forReading:url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:audio.processingFormat,frameCapacity:8192))
            try audio.read(into:buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData)[0]
            XCTAssertGreaterThan(buffer.frameLength,2048)
            XCTAssertTrue((0..<Int(buffer.frameLength)).contains { abs(channel[$0]) > 0.05 })
        } else {
            let generator = AVAssetImageGenerator(asset:ClipFile.asset(url))
            let (image,_) = try await generator.image(at:CMTime(value:1,timescale:2))
            XCTAssertGreaterThan(image.width,0)
            XCTAssertGreaterThan(image.height,0)
        }
        return Data(SHA256.hash(data:try Data(contentsOf:url))).base64EncodedString()
    }

    @MainActor
    func testClipBoundaries() async throws {
        XCTAssertTrue(VoiceDraft.shouldDiscard(background:true,inactive:false,recording:true))
        XCTAssertTrue(VoiceDraft.shouldDiscard(background:false,inactive:true,recording:true))
        XCTAssertFalse(VoiceDraft.shouldDiscard(background:false,inactive:true,recording:false))
        XCTAssertFalse(VoiceDraft.shouldDiscard(background:false,inactive:false,recording:true))
        var scratch: ClipFile? = try ClipFile(suffix:"m4a")
        let scratchURL = try XCTUnwrap(scratch?.url)
        try Data([1,2,3]).write(to:scratchURL)
        scratch = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath:scratchURL.path))
        XCTAssertNil(ClipType(mime:"application/octet-stream"))
        let file = try ClipFile(suffix:"mp4")
        try Data("#EXTM3U\\ninvalid".utf8).write(to:file.url)
        do {
            _ = try await PrivateClip.inspect(file,kind:.video)
            XCTFail("A text playlist is not an MP4")
        } catch ClipError.invalid {}
        XCTAssertThrowsError(try ClipFile.size(file.url,limit:1))
        XCTAssertThrowsError(try ClipFile(suffix:"../escape"))
        let target = try makeVoice()
        let voice = try await PrivateClip.inspect(target,kind:.voice)
        _ = try await checkClip(voice)
        do {
            _ = try await PrivateClip.inspect(target,kind:.video)
            XCTFail("Audio-only container accepted as video")
        } catch ClipError.invalid {}
        #if os(macOS)
        let recorded = try await makeMovie()
        try await ClipCamera.validateRecording(recorded, error: nil)
        let movie = try await PrivateClip.movie(recorded)
        _ = try await checkClip(movie)
        #endif
    }

    @MainActor
    func testMacAndPad() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["AURUM_TEST_RELAY"], endpoint.hasPrefix("http://127.0.0.1:"),
              let control = env["AURUM_TEST_EXCHANGE"],control.hasPrefix("http://127.0.0.1:") else {
            throw XCTSkip("Start scripts/test_apple_delivery.py")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let token = UUID().uuidString + UUID().uuidString
        defer { try? FileManager.default.removeItem(at:root) }
        func exchange(_ action:String,_ value:String? = nil) async throws -> String {
            var req = URLRequest(url:URL(string:control+"/"+action)!)
            if let value { req.httpMethod = "POST"; req.httpBody = Data(value.utf8) }
            let (data,_) = try await URLSession.shared.data(for:req)
            return String(decoding:data,as:UTF8.self)
        }
        func waitFor(_ key:String) async throws -> String {
            for _ in 0..<180 {
                let code = try await exchange(key)
                if !code.isEmpty { return code }
                try await Task.sleep(nanoseconds:500_000_000)
            }
            throw URLError(.timedOut)
        }
        // Warm the synthetic encoder before negotiating the five-second network trial.
        _ = try await ContinuumTrial.prepare()
        let relay = AurumZeroPythonRelay(credentials:{ _ in token })
        #if os(macOS)
        let store = AurumAppStore(ipc:CoreIPCClient(coreRoot:root),dataDirectory:root)
        store.nativeRelay = relay
        await store.boot(passphraseOverride:token,displayName:"Mac",relayURL:"",preferZeroPython:true,productModeOverride:.vita)
        defer { store.shutdown() }
        let invitation = try PairingCard(try await waitFor("invite"),own:relay.authVid)
        XCTAssertTrue(invitation.modern && !invitation.reply)
        try relay.pair(invitation.bundle,bootstrap:true)
        _ = try await exchange("reply",PairingCard.encode(relay.pairingCode()))
        let rel = try XCTUnwrap(store.bindingStatus.binding?.relationshipId)
        _ = try await exchange("relationship",Data(SHA256.hash(data:Data(rel.utf8))).base64EncodedString())
        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: rel, safetyNumber: "synthetic-test")
        let request = AurumContinuum.Handoff(transferID: UUID(), callId: "fixture", relationshipId: rel,
            fromDeviceId: "mac", toDeviceId: "pad", host: "127.0.0.1", mediaPort: 4001, epoch: 1, productMode: "vita")
        let packet = try AurumCallSignalChannel.seal(message: .continuumHandoff(request), key: key)
        _ = try await exchange("transfer", packet.base64EncodedString())
        let encoded = try await waitFor("ack")
        let reply = try XCTUnwrap(Data(base64Encoded: encoded))
        guard case .continuumAccept(let ack) = try AurumCallSignalChannel.openControl(
            packet: reply, key: key, expectedRelationshipId: rel) else { return XCTFail("Missing probe ACK") }
        XCTAssertTrue(ack.probeOnly)
        let trial = try ContinuumTrial(transfer:XCTUnwrap(request.transferID), nonce:XCTUnwrap(ack.trialNonce),
                                       safety:"synthetic-test", initiator:true, host:ack.host)
        _ = try await trial.listen()
        do { try await trial.verify(peerPort:ack.mediaPort) }
        catch { XCTFail("Mac trial \(trial.progress) · \(error)"); throw error }
        XCTAssertTrue(trial.verified)
        _ = try await exchange("sourceMedia","verified")
        XCTAssertTrue(AurumContinuum.Transfer(request: request).matches(ack))
        XCTAssertNil(try AurumCallSignalChannel.openControl(packet: reply, key: key, expectedRelationshipId: "other"))
        var damaged = reply
        damaged[damaged.count - 1] ^= 1
        XCTAssertThrowsError(try AurumCallSignalChannel.openControl(packet: damaged, key: key, expectedRelationshipId: rel))
        let sent = await store.sendTextMessage("Mac-to-iPad-测试")
        XCTAssertTrue(sent)
        XCTAssertThrowsError(try relay.queueFile(data:Data([1]),filename:"../bad"))
        _ = try relay.queueFile(data:Data("private-attachment".utf8),filename:"proof.txt")
        let voice = try await PrivateClip.inspect(makeVoice(),kind:.voice)
        let recorded = try await makeMovie()
        try await ClipCamera.validateRecording(recorded, error: nil)
        let movie = try await PrivateClip.movie(recorded)
        let audioDigest = try await checkClip(voice)
        let videoDigest = try await checkClip(movie)
        _ = try await exchange("audio",audioDigest)
        _ = try await exchange("video",videoDigest)
        XCTAssertThrowsError(try relay.queueClip(voice,recipient:"stale"))
        let voiceID = try relay.queueClip(voice,recipient:rel)
        let movieID = try relay.queueClip(movie,recipient:rel)
        let shelf = try relay.mediaIndex()
        XCTAssertEqual(shelf.scope, rel)
        XCTAssertEqual(shelf.items.map(\.kind), [.video,.voice,.file])
        let voiceRow = try XCTUnwrap(shelf.items.first { $0.id == voiceID })
        XCTAssertThrowsError(try relay.mark(voiceRow,scope:"previous"))
        try relay.mark(voiceRow,scope:rel)
        let favorites = try relay.mediaIndex().items.filter(\.favorite)
        XCTAssertEqual(favorites.map(\.id), [voiceID])
        let pendingVoice = try await PrivateClip.received(voiceID,kind:.voice,relay:relay)
        let pendingVideo = try await PrivateClip.received(movieID,kind:.video,relay:relay)
        let localAudio = try await checkClip(pendingVoice)
        let localVideo = try await checkClip(pendingVideo)
        XCTAssertEqual(localAudio,audioDigest)
        XCTAssertEqual(localVideo,videoDigest)
        relay.configure(endpoint,save:false)
        for _ in 0..<150 {
            await relay.sync()
            if store.messages.count == 8, store.messages.prefix(4).allSatisfy({ $0.deliveryState == "delivered" }) {
                XCTAssertEqual(store.messages[4].text,"iPad-to-Mac-回信")
                let (name,bytes) = try await relay.openFile(id:store.messages[5].msgId)
                XCTAssertEqual(name,"Photo.jpg")
                XCTAssertNotNil(ShelfItem.thumbnail(bytes))
                let receivedItems = try relay.mediaIndex().items.filter { !$0.outgoing }
                XCTAssertEqual(receivedItems.count, 3)
                XCTAssertEqual(receivedItems.filter { $0.kind == .photo }.count, 1)
                XCTAssertTrue(receivedItems.allSatisfy { !$0.favorite })
                let expected = try await waitFor("digest")
                XCTAssertEqual(Data(SHA256.hash(data:bytes)).base64EncodedString(),expected)
                for (offset,kind) in [ClipType.voice,.video].enumerated() {
                    let msg = store.messages[6+offset]
                    XCTAssertEqual(ClipType(mime:msg.attachment?.mimeType),kind)
                    let opened = try await PrivateClip.received(msg.msgId,kind:kind,relay:relay)
                    let received = try await checkClip(opened)
                    XCTAssertEqual(received,offset == 0 ? audioDigest : videoDigest)
                }
                _ = try await exchange("done","yes")
                _ = try await waitFor("confirmed")
                return
            }
            try await Task.sleep(nanoseconds:300_000_000)
        }
        #else
        let store = AppStore(dataDirectory:root,passphraseOverride:token,displayName:"iPad")
        store.nativeRelay = relay
        store.enterProductMode(.vita)
        defer { store.returnToModeChooser() }
        XCTAssertNil(store.sendText("not paired"))
        XCTAssertTrue(store.messages.isEmpty)
        _ = try await exchange("invite",PairingCard.encode(relay.pairingCode()))
        let confirmation = try PairingCard(try await waitFor("reply"),own:relay.authVid)
        XCTAssertTrue(confirmation.modern && confirmation.reply)
        try relay.pair(confirmation.bundle)
        XCTAssertTrue(relay.awaitingHandshake)
        let expectedRelationship = try await waitFor("relationship")
        XCTAssertFalse(store.relationshipId.isEmpty)
        XCTAssertEqual(Data(SHA256.hash(data:Data(store.relationshipId.utf8))).base64EncodedString(),expectedRelationship)
        let key = AurumCallSignalChannel.deriveSignalKey(relationshipId: store.relationshipId, safetyNumber: "synthetic-test")
        let encoded = try await waitFor("transfer")
        let packet = try XCTUnwrap(Data(base64Encoded: encoded))
        guard case .continuumHandoff(let request) = try AurumCallSignalChannel.openControl(
            packet: packet, key: key, expectedRelationshipId: store.relationshipId) else { return XCTFail("Missing request") }
        var receiver = AurumContinuum.Receiver()
        XCTAssertTrue(receiver.begin(request, call: "fixture", epoch: 0))
        let nonce = UUID()
        let trial = try ContinuumTrial(transfer:XCTUnwrap(request.transferID), nonce:nonce,
                                      safety:"synthetic-test", initiator:false, host:request.host)
        let port = try await trial.listen()
        let ack = AurumContinuum.Accept(trialNonce:nonce, probeOnly: true, transferID: request.transferID, callId: request.callId,
            relationshipId: store.relationshipId, deviceId: "pad", host: "127.0.0.1", mediaPort: port, epoch: 2)
        XCTAssertTrue(receiver.finish(ack))
        XCTAssertEqual(receiver.cached(request), ack)
        let reply = try AurumCallSignalChannel.seal(message: .continuumAccept(ack), key: key)
        _ = try await exchange("ack", reply.base64EncodedString())
        do { try await trial.verify() }
        catch { XCTFail("iPad trial \(trial.progress) · \(error)"); throw error }
        XCTAssertTrue(trial.verified)
        _ = try await exchange("targetMedia","verified")
        relay.configure(endpoint,save:false)
        relay.enteredBackground()
        for _ in 0..<80 {
            await relay.runRefreshWindow()
            if store.messages.count == 4 { break }
            try await Task.sleep(for:.milliseconds(180))
        }
        XCTAssertFalse(relay.awaitingHandshake)
        XCTAssertEqual(store.messages.count,4)
        XCTAssertTrue(relay.refreshResult.contains("刷新完成"),relay.refreshResult)
        let gallery = try relay.mediaIndex()
        XCTAssertEqual(gallery.items.count,3)
        XCTAssertEqual(ShelfItem.filtered(gallery.items,query:"PROOF",kind:.file,starred:false,outgoing:false).count,1)
        XCTAssertTrue(gallery.items.allSatisfy { !$0.favorite && !$0.outgoing })
        _ = try await exchange("window","verified")
        relay.becameActive()
        var id: String?
        var photoId: String?
        var replies = [String]()
        for _ in 0..<150 {
            await relay.sync()
            if let id {
                if let photoId, replies.count == 2, replies.allSatisfy({store.delivery[$0] == "delivered"}), store.delivery[id] == "delivered", store.delivery[photoId] == "delivered",
                   let file = store.files.first(where: { $0.value == "proof.txt" })?.key {
                    XCTAssertEqual(store.messages.count,8)
                    let (name,data) = try await relay.openFile(id:file)
                    XCTAssertEqual(name,"proof.txt")
                    XCTAssertEqual(data,Data("private-attachment".utf8))
                    _ = try await waitFor("done")
                    _ = try await exchange("confirmed","yes")
                    return
                }
            } else if store.messages.count == 4, let first = store.messages.first {
                XCTAssertEqual(first.text,"Mac-to-iPad-测试")
                id = try XCTUnwrap(store.sendText("iPad-to-Mac-回信")?["msg_id"] as? String)
                let original = root.appendingPathComponent("input.jpg")
                let image = UIGraphicsImageRenderer(size:CGSize(width:2200,height:50)).image { ctx in
                    UIColor.systemBlue.setFill()
                    ctx.fill(CGRect(x:0,y:0,width:2200,height:50))
                }
                let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL,"public.jpeg" as CFString,1,nil))
                let gps: [CFString:Any] = [kCGImagePropertyGPSLatitude:10.0,kCGImagePropertyGPSLatitudeRef:"N"]
                CGImageDestinationAddImage(dest,try XCTUnwrap(image.cgImage),[kCGImagePropertyGPSDictionary:gps] as CFDictionary)
                XCTAssertTrue(CGImageDestinationFinalize(dest))
                func properties(_ file:URL) throws -> [CFString:Any] {
                    let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL,nil))
                    return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
                }
                XCTAssertNotNil(try properties(original)[kCGImagePropertyGPSDictionary])
                let copy = try PrivatePhoto(source:original)
                try copy.jpeg.write(to:original)
                XCTAssertNil(try properties(original)[kCGImagePropertyGPSDictionary])
                XCTAssertEqual(try properties(original)[kCGImagePropertyPixelWidth] as? Int,2048)
                _ = try await exchange("digest",Data(SHA256.hash(data:copy.jpeg)).base64EncodedString())
                photoId = try relay.queueFile(data:copy.jpeg,filename:"Photo.jpg")
                for (offset,kind) in [ClipType.voice,.video].enumerated() {
                    let msg = store.messages[2+offset]
                    XCTAssertEqual(ClipType(mime:store.mediaTypes[msg.id]),kind)
                    let clip = try await PrivateClip.received(msg.id,kind:kind,relay:relay)
                    let received = try await checkClip(clip)
                    let expected = try await waitFor(offset == 0 ? "audio" : "video")
                    XCTAssertEqual(received,expected)
                    replies.append(try relay.queueClip(clip,recipient:store.relationshipId))
                }
            }
            try await Task.sleep(nanoseconds:300_000_000)
        }
        #endif
        XCTFail("no verified receipt: \(relay.status)")
    }
}
