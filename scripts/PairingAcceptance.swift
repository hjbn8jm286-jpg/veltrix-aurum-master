// A separate test executable. Never linked into the interactive app.
import SwiftUI
import UIKit
import CryptoKit
@main
struct Trial: App {
    @StateObject private var store=AppStore(dataDirectory:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),passphraseOverride:UUID().uuidString,displayName:"June")
    @State var started=false
    var body:some Scene {
        WindowGroup {
            RootView().environmentObject(store).preferredColorScheme(.dark)
                .task {
                    guard !started else {return}
                    started=true
                    await run()
                }
        }
    }

    @MainActor func run() async {
        guard let batch=ProcessInfo.processInfo.environment["AURUM_PAIRING_BATCH"], UUID(uuidString:batch) != nil else { return }
        let dir=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        func save(_ name:String,_ object:[String:Any]) throws {
            try JSONSerialization.data(withJSONObject:object).write(to:dir.appendingPathComponent(batch + "-" + name),options:.atomic)
        }
        func capture(_ name:String) async throws {
            try await Task.sleep(nanoseconds:850_000_000)
            guard let scene=UIApplication.shared.connectedScenes.first as? UIWindowScene,let window=scene.windows.first(where:{$0.isKeyWindow}) else {throw URLError(.badURL)}
            let data=UIGraphicsImageRenderer(bounds:window.bounds).pngData{ _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
            try data.write(to:dir.appendingPathComponent(batch + "-" + name),options:.atomic)
        }
        var stage="start"
        do {
            if store.productMode != .vita || store.engine == nil {store.enterProductMode(.vita)}
            try await capture("ipad-home.png")
            let relay=store.nativeRelay
            let file=dir.appendingPathComponent(batch + "-input.json")
            stage="waiting for invite"
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath:file.path){ break }
                try await Task.sleep(nanoseconds:400_000_000)
            }
            guard let packet=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:String],
                  let code=packet["code"], let nonce=packet["run"],let engine=store.engine else {throw URLError(.cannotParseResponse)}
            try FileManager.default.removeItem(at:file)
            stage="parse"
            let card=try PairingCard(code,own:relay.authVid)
            guard card.modern,!card.reply,IntroductionStep.receive.accepts(reply:card.reply),!store.bound else { throw URLError(.badURL) }
            stage="pair"
            try relay.pair(card.bundle,bootstrap:true)
            let answer=try PairingCard.encode(relay.pairingCode())
            let number=store.safetyNumber
            relay.rememberIntroduction(.returnCode,matching:number)
            guard store.bound,!number.isEmpty,relay.introduction == .returnCode else {throw URLError(.badServerResponse)}
            stage="outbound"
            guard store.sendText("Hello from iPad") != nil else {throw URLError(.cannotCreateFile)}
            let envelopes=try engine.invoke(op:"delivery.pending",args:[:])["envelopes"] as? [[String:Any]] ?? []
            try save("output.json",["run":nonce,"reply":answer,"envelopes":envelopes,"check":Data(SHA256.hash(data:Data((nonce+number).utf8))).base64EncodedString()])
            stage="return"
            let response=dir.appendingPathComponent(batch + "-return.json")
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath:response.path) {break}
                try await Task.sleep(nanoseconds:400_000_000)
            }
            guard let incoming=try JSONSerialization.jsonObject(with:Data(contentsOf:response)) as? [[String:Any]] else{throw URLError(.cannotParseResponse)}
            try FileManager.default.removeItem(at:response)
            for e in incoming { _=try engine.invoke(op:"delivery.receive",args:e) }
            try store.reloadFromRustCore()
            guard store.messages.contains(where:{$0.text=="Hello from Mac"}) else {throw URLError(.badServerResponse)}
            try save("result.json",["run":nonce,"ipad":true,"macToPad":true,"reply":true])
        } catch { try? save("failure.json",["failed":stage,"code":(error as NSError).code]) }
    }
}
