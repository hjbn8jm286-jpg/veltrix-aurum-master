import XCTest
@testable import AURUMCore

final class LocalDeskTests: XCTestCase {
    func testLocalChangesAcrossReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = UUID().uuidString
        let engine = try OperaEngine(root:dir, sealPassphrase:secret)
        let note = try engine.saveLocal(.work,body:"准备材料")
        let minutes = try engine.saveLocal(.meet,body:"周一汇报")
        let doc = try engine.saveLocal(.docs,title:"计划 | 终稿",body:"a|b\n第二页")
        let task = try engine.saveLocal(.tasks,title:"复查")
        try engine.saveLocal(.tasks,id:task,title:"复查",status:"confirmed")
        try engine.saveLocal(.work,id:note,body:"已准备")
        XCTAssertThrowsError(try engine.saveLocal(.docs,id:doc,title:"",body:"x"))
        XCTAssertThrowsError(try engine.saveLocal(.work,id:minutes,body:"覆盖"))
        XCTAssertThrowsError(try OperaEngine(root:dir,sealPassphrase:UUID().uuidString))
        let reopened = try OperaEngine(root:dir,sealPassphrase:secret)
        XCTAssertEqual(reopened.state.works.map(\.body),["周一汇报","已准备"])
        XCTAssertEqual(reopened.state.docs.first?.body,"a|b\n第二页")
        XCTAssertEqual(reopened.state.docs.first?.title,"计划 | 终稿")
        XCTAssertEqual(reopened.state.tasks.first?.status,"confirmed")
        XCTAssertFalse(reopened.state.bound)
        try reopened.saveLocal(.tasks,id:task,title:"复查",status:"open")
        try reopened.saveLocal(.meet,id:minutes,remove:true)
        let final = try OperaEngine(root:dir,sealPassphrase:secret)
        XCTAssertEqual(final.state.works.count,1)
        XCTAssertEqual(final.state.tasks.first?.status,"open")
        let file = dir.appendingPathComponent("opera_engine/opera_engine.sealed")
        try Data("corrupt".utf8).write(to:file)
        XCTAssertThrowsError(try final.saveLocal(.work,body:"不应覆盖"))
        XCTAssertEqual(try Data(contentsOf:file),Data("corrupt".utf8))
        XCTAssertEqual(final.state.works.count,1)
    }
}
