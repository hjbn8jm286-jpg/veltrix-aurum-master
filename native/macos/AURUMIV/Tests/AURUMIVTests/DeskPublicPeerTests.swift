import XCTest
@testable import AURUMCore

final class DeskPublicPeerTests: XCTestCase {
    @MainActor func testPair() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let token=env["QA_DEVICE"],let folder=env["QA_FOLDER"] else { throw XCTSkip("Requires real iPad") }
        let root=URL(fileURLWithPath:folder)
        let engine=try OperaEngine(root:root,sealPassphrase:UUID().uuidString)
        let doc=try engine.saveLocal(.docs,title:"Review",body:"Mac draft",
            attachment:OperaEngine.Attachment(name:"document.bin",data:Data(repeating:56,count:350000)))
        try engine.saveLocal(.work,body:"private")
        try engine.saveLocal(.docs,title:"private",body:"do not share")
        let peer=PublicDesk()
        defer {peer.stop()}
        peer.start(engine:engine,credential:token,document:doc,joining:nil){}
        try Data(peer.invitation.utf8).write(to:root.appendingPathComponent("invite"),options:.atomic)
        func wait(_ body:String) async throws {
            for _ in 0..<600 {
                if engine.state.docs.first(where:{$0.id==doc})?.body==body {return}
                if !peer.active {break}
                try await Task.sleep(nanoseconds:150_000_000)
            }
            throw NSError(domain:peer.status,code:1)
        }
        try await wait("iPad changed")
        XCTAssertEqual(engine.state.deskFiles[doc]?.data,Data(repeating:97,count:42000))
        try engine.saveLocal(.docs,id:doc,title:"Review",body:"Acknowledged")
        try await wait("Confirmed")
        XCTAssertEqual(engine.state.docs.count,2)
        XCTAssertEqual(engine.state.works.count,1)
    }
}
