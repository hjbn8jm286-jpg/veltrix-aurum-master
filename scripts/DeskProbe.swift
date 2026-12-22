import SwiftUI
@main struct DeskProbe: App {
    @State private var progress = "等待工作空间同步"
    var body: some Scene {
        WindowGroup {
            Text(progress).task {
                do { try await run() }
                catch { progress = "同步未完成，请检查本地网络权限。" }
            }
        }
    }
    @MainActor func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let code = env["AURUM_DESK_CODE"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let engine = try OperaEngine(root:root,sealPassphrase:UUID().uuidString)
        try engine.saveLocal(.meet,body:"iPad minutes")
        let sync = DeviceSync(workspace:true)
        sync.bindDesk(engine)
        sync.join(code)
        defer { sync.stop() }
        var sent = false
        for tick in 0..<450 {
            if tick == 100, sync.lastSync == nil, let address = env["AURUM_DESK_ADDRESS"],
               let endpoint = DeviceSync.directEndpoint(address) {
                sync.join(code,direct:endpoint)
            }
            if let item = engine.state.tasks.first, !sent, engine.state.docs.first?.title == "Mac" {
                try engine.saveLocal(.tasks,id:item.id,title:item.title,status:"confirmed")
                sent = true
            }
            if sent && engine.state.docs.isEmpty {
                try engine.saveLocal(.work,body:"delete verified")
                progress = "已核对文档、任务、会议纪要和删除同步"
                try await Task.sleep(nanoseconds:5_000_000_000)
                return
            }
            try await Task.sleep(nanoseconds:200_000_000)
        }
        throw URLError(.timedOut)
    }
}
