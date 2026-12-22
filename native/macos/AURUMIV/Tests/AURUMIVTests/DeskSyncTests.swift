import Foundation
import XCTest
@testable import AURUMCore

final class DeskSyncTests:XCTestCase {
    @MainActor func testDeskSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let a = try OperaEngine(root:root.appendingPathComponent("a"),sealPassphrase:UUID().uuidString)
        let b = try OperaEngine(root:root.appendingPathComponent("b"),sealPassphrase:UUID().uuidString)
        let doc = try a.saveLocal(.docs,title:"Mac",body:"Test")
        let task = try a.saveLocal(.tasks,title:"Read")
        let stale = try a.deskPayload()
        let one = DeviceSync(workspace:true), two = DeviceSync(workspace:true)
        defer { one.stop(); two.stop() }
        one.bindDesk(a)
        two.bindDesk(b)
        func wait(_ check: () -> Bool) async throws {
            for _ in 0..<450 {
                if check() { return }
                try await Task.sleep(nanoseconds:200_000_000)
            }
            throw URLError(.timedOut)
        }
        let external = ProcessInfo.processInfo.environment["AURUM_DESK_TEST_DIR"]
        one.host(advertise:external != nil)
        try await wait { !one.invitation.isEmpty }
        if let external {
            let folder = URL(fileURLWithPath:external)
            let ip = try XCTUnwrap(AurumCallMediaBridge.primaryLANAddress())
            let port = try XCTUnwrap(one.port)
            try Data("\(ip):\(port.rawValue)".utf8).write(to:folder.appendingPathComponent("address"),options:.atomic)
            try Data(one.invitation.utf8).write(to:folder.appendingPathComponent("code"),options:.atomic)
        } else {
            two.join(one.invitation.replacingOccurrences(of:"AURUM-DESK1",with:"AURUM92"),loopback:one.port)
            XCTAssertFalse(two.active)
            try b.saveLocal(.meet,body:"iPad minutes")
            two.join(one.invitation,loopback:one.port)
            try await wait { b.state.docs.first?.id == doc && b.state.tasks.first?.id == task }
            try b.saveLocal(.tasks,id:task,title:"Read",status:"confirmed")
        }
        try await wait { a.state.tasks.first?.status == "confirmed" && a.state.works.contains { $0.body == "iPad minutes" } }
        try a.saveLocal(.docs,id:doc,remove:true)
        if external != nil {
            try await wait { a.state.works.contains { $0.body == "delete verified" } }
        } else {
            try await wait { b.state.docs.isEmpty }
            XCTAssertEqual(try b.applyDesk(stale),0)
            XCTAssertTrue(b.state.docs.isEmpty)
        }
        XCTAssertFalse(a.state.bound)
        XCTAssertThrowsError(try a.applyDesk(Data("bad".utf8)))
    }

    func testConcurrentEditsAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let a = try OperaEngine(root:root.appendingPathComponent("a"),sealPassphrase:UUID().uuidString)
        let b = try OperaEngine(root:root.appendingPathComponent("b"),sealPassphrase:UUID().uuidString)
        let id = try a.saveLocal(.work,body:"draft")
        XCTAssertEqual(try b.applyDesk(a.deskPayload()),1)
        try a.saveLocal(.work,id:id,body:"a")
        try b.saveLocal(.work,id:id,body:"b")
        let edits = try (a.deskPayload(),b.deskPayload())
        _ = try b.applyDesk(edits.0)
        _ = try a.applyDesk(edits.1)
        XCTAssertEqual(a.state.works,b.state.works)
        try a.saveLocal(.work,id:id,remove:true)
        try b.saveLocal(.work,id:id,body:"c")
        let conflict = try (a.deskPayload(),b.deskPayload())
        _ = try a.applyDesk(conflict.1)
        _ = try b.applyDesk(conflict.0)
        XCTAssertTrue(a.state.works.isEmpty && b.state.works.isEmpty)
        XCTAssertEqual(try b.applyDesk(edits.0),0)
    }
}
