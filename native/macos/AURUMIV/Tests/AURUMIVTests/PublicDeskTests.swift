import XCTest
@testable import AURUMCore

final class PublicDeskTests:XCTestCase {
    func testEncoding() throws {
        for data in [Data(),Data("hi".utf8),Data(repeating:42,count:350000),
                     Data((0..<75000).map { _ in UInt8.random(in:0...255) })] {
            XCTAssertEqual(try PublicDesk.unpack(PublicDesk.pack(data)),data)
        }
        XCTAssertThrowsError(try PublicDesk.unpack(Data([1,255,255,255,255,0])))
    }

    func testScopeAndFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let a = try OperaEngine(root:root,sealPassphrase:"fixture")
        let b = try OperaEngine(root:root.appendingPathComponent("b"),sealPassphrase:"peer")
        let file = try OperaEngine.Attachment(name:"笔记.pdf",data:Data(repeating:9,count:256001))
        let doc = try a.saveLocal(.docs,title:"project",body:"one",attachment:file)
        try a.saveLocal(.work,body:"private")
        try a.saveLocal(.docs,title:"hidden",body:"secret",attachment:file)
        XCTAssertThrowsError(try b.applyDesk(a.deskPayload(),only:doc))
        XCTAssertEqual(try b.applyDesk(a.deskPayload(only:doc),only:doc),1)
        XCTAssertEqual(b.state.deskFiles,[doc:file])
        XCTAssertEqual(b.state.docs.count,1)
        XCTAssertTrue(b.state.works.isEmpty)
        XCTAssertEqual(try OperaEngine(root:root,sealPassphrase:"fixture").state.deskFiles[doc],file)
        try a.saveLocal(.docs,id:doc,title:"project",body:"two",replaceFile:true)
        _ = try b.applyDesk(a.deskPayload(only:doc),only:doc)
        XCTAssertNil(b.state.deskFiles[doc])
        try a.saveLocal(.docs,id:doc,remove:true)
        XCTAssertEqual(try b.applyDesk(a.deskPayload(only:doc),only:doc),0)
        XCTAssertEqual(b.state.docs.count,1)
        XCTAssertThrowsError(try OperaEngine.Attachment(name:"../x",data:Data()))
        XCTAssertThrowsError(try OperaEngine.Attachment(name:"x",data:Data(count:4194305)))
    }

    @MainActor func testRelay() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let raw=env["DESK_URL"],let url=URL(string:raw),let ta=env["DESK_A"],let tb=env["DESK_B"] else { throw XCTSkip("Needs disposable relay") }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let a=try OperaEngine(root:root,sealPassphrase:"fixture")
        let b=try OperaEngine(root:root.appendingPathComponent("b"),sealPassphrase:"peer")
        let file=try OperaEngine.Attachment(name:"review.dat",data:Data(repeating:42,count:350000))
        let doc=try a.saveLocal(.docs,title:"review",body:"draft",attachment:file)
        try a.saveLocal(.work,body:"never share")
        let x=PublicDesk(),y=PublicDesk()
        defer {x.stop();y.stop()}
        func wait(_ test:()->Bool) async throws {
            for _ in 0..<600 {
                if test(){return}
                if !x.active || !y.active {break}
                try await Task.sleep(nanoseconds:100_000_000)
            }
            throw NSError(domain:x.status+" / "+y.status,code:1)
        }
        x.start(engine:a,credential:ta,document:doc,joining:nil,url:url){}
        y.start(engine:b,credential:tb,document:doc,joining:x.invitation,url:url){}
        try await wait { x.synced && y.synced && b.state.docs.count == 1 }
        XCTAssertEqual(b.state.deskFiles[doc],file)
        XCTAssertTrue(b.state.works.isEmpty)
        try b.saveLocal(.docs,id:doc,title:"review",body:"revised")
        try await wait {a.state.docs.first?.body == "revised"}
        x.stop();y.stop()
        try await Task.sleep(nanoseconds:800_000_000)
        x.start(engine:a,credential:ta,document:nil,joining:nil,url:url){}
        y.start(engine:b,credential:tb,document:nil,joining:x.invitation,url:url){}
        try await wait { x.synced && y.synced && b.state.works.count == 1 }
        try b.saveLocal(.tasks,title:"reviewed")
        try await wait {a.state.tasks.first?.title == "reviewed"}
    }
}
