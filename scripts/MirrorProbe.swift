// Compiled into the independent Apple acceptance target only.
import Foundation
import SwiftUI

@main
struct MirrorAcceptanceApp:App {
    var body:some Scene {
        WindowGroup {
            if let invitation = ProcessInfo.processInfo.environment["AURUM_MIRROR_PROBE"] {
                ProbeView(invitation:invitation)
            } else {
                Text("AURUM IV · 请由 Mac 启动设备验证")
            }
        }
    }
}

private struct ProbeView:View {
    let invitation:String
    @State private var progress = "正在检查本地网络…"
    var body:some View {
        VStack(spacing:18) {
            Image(systemName:"ipad.and.macbook").font(.largeTitle)
            Text("AURUM IV · 设备同步验证").font(.title2.bold())
            Text(progress).multilineTextAlignment(.center)
            Text("使用独立临时资料库，不读取已有聊天。").font(.caption).foregroundStyle(.secondary)
        }.padding(32).task {
            do { try await run() }
            catch { progress = "未完成，请检查本地网络权限和连接。" }
        }
    }

    @MainActor
    private func run() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = AppStore(dataDirectory:dir,passphraseOverride:UUID().uuidString,displayName:"Tablet Fixture")
        store.enterProductMode(.vita)
        guard let engine = store.engine else { throw DeviceSync.Failure.stopped }
        defer { store.nativeRelay.stop(); engine.close() }
        let sync = store.nativeRelay.mirror
        let owner = store.localVid
        sync.join(invitation)
        func until(_ predicate:() -> Bool) async throws {
            for _ in 0..<450 {
                if predicate() { return }
                progress = sync.status
                try await Task.sleep(nanoseconds:200_000_000)
            }
            throw DeviceSync.Failure.offline
        }
        try await until { store.messages.count == 1 && store.letters.count == 1 && store.memories.count == 1 && store.sharedRows.count == 3 }
        guard let first = store.messages.first, first.text.hasPrefix("mac-"),
              let todo = store.sharedRows.first(where: { $0.done == false }),
              store.localVid == owner, !store.bound else { throw DeviceSync.Failure.frame }
        let inbox = try store.nativeRelay.ownItems()
        guard inbox.count == 1, let transfer = inbox.first, transfer.body == "from-Mac.bin" else { throw DeviceSync.Failure.frame }
        let (_,bytes) = try await store.nativeRelay.openFile(id:transfer.id)
        guard bytes == Data(repeating:0x31,count:5*1024*1024+7) else { throw DeviceSync.Failure.frame }
        let file = dir.appendingPathComponent("from-tablet.bin")
        try Data(repeating:0x76,count:4*1024*1024+17).write(to:file)
        try store.nativeRelay.saveForDevices(text:"",file:file)
        try store.nativeRelay.saveForDevices(text:"return-"+first.text)
        try FileManager.default.removeItem(at:file)
        store.toggleFavorite(first.id)
        store.changeShared("collab.todo_toggle",args:["todo_id":todo.id])
        _ = try engine.invoke(op:"message.local_send",args:["body":"tablet-"+first.text])
        try store.reloadFromRustCore()
        try await until { store.messages.count == 3 && store.messages.last?.text == "ack-"+first.text }
        guard store.localVid == owner, !store.bound else { throw DeviceSync.Failure.frame }
        _ = try engine.invoke(op:"message.local_send",args:["body":"done-"+first.text])
        try store.reloadFromRustCore()
        try await Task.sleep(nanoseconds:6_000_000_000)
        progress = "收到 Mac 确认，已发送最终回执。"
    }
}
