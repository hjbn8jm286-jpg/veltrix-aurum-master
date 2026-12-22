import SwiftUI

@main struct WorkspaceProbe: App {
    @State var result = "正在检查公网协作…"
    var body:some Scene {
        WindowGroup {
            Text(result).task {
                do { try await verify() }
                catch { result = "测试没有完成，请检查网络。" }
            }
        }
    }

    @MainActor func verify() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let invite=env["QA_INVITE"],let token=env["QA_DEVICE"],
              let id=invite.split(separator:"|").dropFirst().first.map(String.init) else {return}
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let engine=try OperaEngine(root:root,sealPassphrase:UUID().uuidString)
        let peer=PublicDesk()
        defer {peer.stop()}
        peer.start(engine:engine,credential:token,document:id,joining:invite){}
        var answered=false
        for _ in 0..<900 {
            if peer.synced && !answered {
                guard engine.state.docs.count == 1,engine.state.works.isEmpty,
                      engine.state.docs.first?.id==id, let file=engine.state.deskFiles[id],
                      file.data == Data(repeating:56,count:350000) else {throw URLError(.badServerResponse)}
                try engine.saveLocal(.docs,id:id,title:"Review",body:"iPad changed",
                    attachment:OperaEngine.Attachment(name:"return.bin",data:Data(repeating:97,count:42000)))
                answered=true
            }
            if answered && engine.state.docs.first?.body=="Acknowledged" {
                try engine.saveLocal(.docs,id:id,title:"Review",body:"Confirmed")
                result="双向协作和附件校验通过"
                try await Task.sleep(nanoseconds:6_000_000_000)
                return
            }
            try await Task.sleep(nanoseconds:150_000_000)
        }
        throw URLError(.timedOut)
    }
}
