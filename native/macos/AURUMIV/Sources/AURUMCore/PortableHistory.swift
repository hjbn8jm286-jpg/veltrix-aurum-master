import Foundation

/// An encrypted history envelope followed by length-prefixed ciphertext blobs.
/// No file names or paths from the input container are used for disk writes.
@MainActor
enum PortableHistory {
    static let magic = Data("AURUM-HISTORY-1\n".utf8)
    enum Failure: LocalizedError {
        case invalid, pending, changed, notEmpty, missing
        var errorDescription:String? {
            switch self {
            case .invalid: return "口令错误、备份不完整或格式不支持。未导入资料。"
            case .pending: return "请先完成待发项目，再导出迁移备份。"
            case .changed: return "备份期间资料发生变化，请重试。"
            case .notEmpty: return "仅允许在未配对的空资料库中导入，现有资料将保留。"
            case .missing: return "附件不可用。请连接原中继下载完整附件后重试。"
            }
        }
    }

    static func media(_ bridge:AurumRustBridge) throws -> [String] {
        let snap = try bridge.invokeSync(op:"core.snapshot")
        let states = snap["delivery"] as? [String:String] ?? [:]
        return (snap["messages"] as? [[String:Any]] ?? []).compactMap { row in
            guard row["attachment"] is [String:Any], row["recalled"] as? Bool != true,
                  let id = row["msg_id"] as? String, states[id] != "cancelled" else { return nil }
            return id
        }
    }

    static func write(_ bytes:Data, to file:FileHandle) throws {
        var length = UInt64(bytes.count).bigEndian
        try file.write(contentsOf:withUnsafeBytes(of:&length) { Data($0) })
        try file.write(contentsOf:bytes)
    }

    static func read(_ file:FileHandle, limit:Int) throws -> Data? {
        guard let prefix = try file.read(upToCount:8), !prefix.isEmpty else { return nil }
        guard prefix.count == 8 else { throw Failure.invalid }
        let length = prefix.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length > 0, length <= UInt64(limit), let bytes = try file.read(upToCount:Int(length)),
              bytes.count == Int(length) else { throw Failure.invalid }
        return bytes
    }

    static func export(_ bridge:AurumRustBridge, relay:AurumZeroPythonRelay, to url:URL, password:String) async throws {
        guard relay.pending == 0, relay.collected == nil else { throw Failure.pending }
        let ids = try media(bridge)
        relay.collected = []
        defer { relay.collected = nil }
        for id in ids {
            do { _ = try await relay.openFile(id:id) } catch { throw Failure.missing }
        }
        guard let digests = relay.collected, relay.pending == 0, try media(bridge) == ids else { throw Failure.changed }
        let envelope = try bridge.invokeSync(op:"history.export",args:["backup_passphrase":password])
        guard let encoded = envelope["backup_b64"] as? String, let header = Data(base64Encoded:encoded)
        else { throw Failure.invalid }
        let staging = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try magic.write(to:staging,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:staging) }
        let file = try FileHandle(forWritingTo:staging)
        defer { try? file.close() }
        try file.seekToEnd()
        try write(header,to:file)
        for digest in digests.sorted() { try write(relay.cached(digest),to:file) }
        try file.synchronize()
        try await verify(staging,password:password)
        if FileManager.default.fileExists(atPath:url.path) {
            _ = try FileManager.default.replaceItemAt(url,withItemAt:staging)
        } else { try FileManager.default.moveItem(at:staging,to:url) }
    }

    static func verify(_ url:URL, password:String, destination:AurumRustBridge? = nil,
                       relay:AurumZeroPythonRelay? = nil) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        let encoded:String
        if try file.read(upToCount:magic.count) == magic {
            guard let header = try read(file,limit:256*1024*1024) else { throw Failure.invalid }
            encoded = header.base64EncodedString()
        } else {
            // Older Mac exports contain the vault only. Reject incomplete history when referenced media are absent.
            try file.seek(toOffset:0)
            guard let raw = try file.read(upToCount:256*1024*1024), try file.read(upToCount:1) == nil,
                  let envelope = try? JSONSerialization.jsonObject(with:raw) as? [String:Any],
                  let legacy = envelope["backup_b64"] as? String else { throw Failure.invalid }
            encoded = legacy
        }
        let args = ["backup_b64":encoded,"backup_passphrase":password]
        let probe = try AurumRustBridge(stateFile:dir.appendingPathComponent("probe.enc"),passphrase:UUID().uuidString)
        defer { probe.close() }
        let check = AurumZeroPythonRelay(credentials:{ _ in throw Failure.invalid })
        defer { check.stop() }
        var digests = Set<String>()
        do {
            _ = try probe.invokeSync(op:"history.import",args:args)
            try check.attach(root:dir,endpoint:"",engine:{ try probe.invokeSync(op:$0,args:$1) },refresh:{})
            while let data = try read(file,limit:15*1024*1024) {
                let key = AurumZeroPythonRelay.checksum(data)
                guard digests.insert(key).inserted else { throw Failure.invalid }
                try check.saveCipher(data,digest:key)
            }
            check.collected = []
            for id in try media(probe) { _ = try await check.openFile(id:id) }
            guard check.collected == digests else { throw Failure.invalid }
        } catch { throw Failure.invalid }
        if let destination, let relay {
            guard try media(destination).isEmpty, relay.pending == 0, relay.mediaScope == nil else { throw Failure.notEmpty }
            for digest in digests { try relay.saveCipher(check.cached(digest),digest:digest) }
            do { _ = try destination.invokeSync(op:"history.import",args:args) }
            catch { throw Failure.notEmpty }
        }
    }
}
