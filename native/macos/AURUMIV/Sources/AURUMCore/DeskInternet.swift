import Foundation
import SwiftUI
import CryptoKit
import Compression

@MainActor final class PublicDesk: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published private(set) var invitation = ""
    @Published private(set) var synced = false
    private var socket: URLSessionWebSocketTask?
    private var worker: Task<Void,Never>?
    private var expiry: Task<Void,Never>?
    private let bound = 16 * 1024 * 1024
    nonisolated static let endpoint = URL(string:"wss://rtc.aurumiv.com:8443/workspace")!
    enum Issue: Error { case frame, scope, limit }

    // Authenticate the encoding flag and exact uncompressed size with the payload.
    nonisolated static func pack(_ data:Data) -> Data {
        if data.isEmpty { return data }
        var result = Data([0])
        if data.count > 512 {
            var packed = Data(count:data.count)
            let written = packed.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    compression_encode_buffer(dst.bindMemory(to:UInt8.self).baseAddress!,dst.count,
                        src.bindMemory(to:UInt8.self).baseAddress!,src.count,nil,COMPRESSION_LZFSE)
                }
            }
            if written > 0 && written+4 < data.count {
                result[0] = 1
                var length = UInt32(data.count).bigEndian
                withUnsafeBytes(of:&length) { result.append(contentsOf:$0) }
                result.append(packed.prefix(written))
                return result
            }
        }
        result.append(data)
        return result
    }

    nonisolated static func unpack(_ bytes:Data) throws -> Data {
        guard let flag=bytes.first else {return Data()}
        if flag == 0 { return Data(bytes.dropFirst()) }
        guard flag == 1,bytes.count > 5 else {throw Issue.frame}
        let length=bytes.dropFirst().prefix(4).reduce(0) { $0*256+Int($1) }
        guard length > 0,length <= 16*1024*1024 else {throw Issue.limit}
        var plain=Data(count:length+1)
        let written = plain.withUnsafeMutableBytes { dst in
            bytes.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to:UInt8.self).baseAddress!,dst.count,
                    src.bindMemory(to:UInt8.self).baseAddress!.advanced(by:5),src.count-5,nil,COMPRESSION_LZFSE)
            }
        }
        guard written == length else {throw Issue.frame}
        plain.removeLast()
        return plain
    }

    func stop(_ message:String = "") {
        expiry?.cancel()
        worker?.cancel()
        socket?.cancel(with:.goingAway,reason:nil)
        expiry = nil
        worker = nil
        socket = nil
        active = false
        synced = false
        invitation = ""
        status = message
    }

    func start(engine:OperaEngine,credential:String,document:String?,joining:String?,
               url:URL = PublicDesk.endpoint, session:URLSession = .shared,refresh:@escaping () -> Void) {
        stop()
        let token = credential.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (32...128).contains(token.utf8.count),token.allSatisfy({ $0.isASCII && !$0.isWhitespace }),
              url.scheme == "wss" || (url.scheme == "ws" && url.host == "127.0.0.1") else {
            status = "请输入本设备的通话凭据"; return
        }
        let scope = document ?? "own"
        let label = "AV10|" + scope + "|"
        let host = joining == nil
        let secret:Data
        if let joining {
            let parts = joining.trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"|")
            guard parts.count == 3, parts[0] == "AV10", parts[1] == scope,
                  let bytes = Data(base64Encoded:parts[2]), bytes.count == 32 else {
                status = "邀请码与所选范围不符，请检查后重试"; return
            }
            secret = bytes
        } else {
            secret = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
            invitation = label + secret.base64EncodedString()
        }
        let room = SHA256.hash(data:Data(label.utf8)+secret).map { String(format:"%02x",$0) }.joined()
        let ws = session.webSocketTask(with:url)
        socket = ws
        ws.maximumMessageSize = 131072
        ws.resume()
        active = true
        status = "正在连接公网服务"
        expiry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:600_000_000_000) } catch { return }
            guard let self, self.socket === ws else {return}
            self.stop("等待超时，请重新邀请")
        }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if self.socket === ws { self.stop("连接已结束，请重新邀请") } }
            do {
                try await ws.send(.string("desk1 "+room+" "+token))
                while self.socket === ws {
                    guard case .string(let state) = try await ws.receive(), self.socket === ws else {return}
                    if state == "ready" { break }
                    guard state == "waiting" else { return }
                    self.status = "等待另一台设备加入"
                }
                guard self.socket === ws else { return }
                self.invitation = ""
                let key = SymmetricKey(data:secret)
                var previous:Data?
                var round:UInt64 = 0
                func context(_ sending:Bool) -> Data {
                    Data((label + (sending == host ? "host" : "guest") + String(round)).utf8)
                }
                @MainActor func publish() async throws {
                    let data = try engine.deskPayload(only:document)
                    guard data.count <= self.bound else { throw Issue.limit }
                    let plain = data == previous ? Data() : Self.pack(data)
                    guard let bytes = try AES.GCM.seal(plain,using:key,authenticating:context(true)).combined else {throw Issue.frame}
                    var offset = 0
                    while offset < bytes.count {
                        let end = min(offset+32768,bytes.count)
                        var frame = Data([end == bytes.count ? 1 : 0])
                        frame.append(bytes[offset..<end])
                        try await ws.send(.data(frame))
                        offset = end
                    }
                    previous = data
                }
                @MainActor func consume() async throws {
                    var bytes = Data()
                    while true {
                        guard case .data(let frame) = try await ws.receive(), frame.count > 1,
                              let last = frame.first, last <= 1, bytes.count+frame.count <= self.bound+64 else {throw Issue.frame}
                        bytes.append(frame.dropFirst())
                        if last == 1 {break}
                    }
                    guard self.socket === ws else {throw CancellationError()}
                    let data = try Self.unpack(AES.GCM.open(AES.GCM.SealedBox(combined:bytes),using:key,authenticating:context(false)))
                    if !data.isEmpty {
                        if try engine.applyDesk(data,only:document) > 0 {refresh()}
                        // The sender already has this exact snapshot.
                        previous = data
                    }
                }
                while self.socket === ws {
                    try Task.checkCancellation()
                    if host { try await publish(); try await consume() }
                    else { try await consume(); try await publish() }
                    guard self.socket === ws else {return}
                    self.expiry?.cancel()
                    self.synced = true
                    self.status = document == nil ? "公网同步中" : "正在共同编辑文档"
                    round += 1
                    if host { try await Task.sleep(nanoseconds:2_000_000_000) }
                }
            } catch {
                if self.socket === ws {
                    self.stop(error is Issue ? "传输包过大或格式无效" : "未能同步，请检查网络、凭据和剩余空间后重新邀请")
                }
            }
        }
    }
}

struct PublicDeskPanel: View {
    @ObservedObject var client: PublicDesk
    let engine: OperaEngine
    let refresh: () -> Void
    @State private var credential = ""
    @State private var invitation = ""
    @State private var selected = ""
    @State private var own = false
    @State private var joining = false
    private var docs: [AurumOperaDocItem] {
        engine.state.docs.filter { $0.id.hasPrefix("local-") && !$0.revoked }
    }
    private var document:String? {
        if own {return nil}
        if !joining {return selected}
        let parts = invitation.components(separatedBy:"|")
        guard parts.count == 3,parts[1].hasPrefix("local-"),
              UUID(uuidString:String(parts[1].dropFirst(6))) != nil else {return ""}
        return parts[1]
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            if !client.active {
                Picker("范围",selection:$own) {
                    Text("双人文档").tag(false)
                    Text("我的全部工作资料").tag(true)
                }.pickerStyle(.segmented)
                Text(own ? "仅限自己的设备。双方的工作内容和删除记录都会合并。" : "仅交换选定文档及附件。对方可保存副本，停止后不会撤回。")
                    .font(.callout)
                Picker("方式",selection:$joining) {
                    Text("发起").tag(false)
                    Text("加入").tag(true)
                }.pickerStyle(.segmented)
                if joining {
                    TextField("粘贴同范围邀请码",text:$invitation).textFieldStyle(.roundedBorder)
                } else if !own {
                    Picker("共享文档",selection:$selected) {
                        Text("请选择本机文档").tag("")
                        ForEach(docs) { Text($0.title).tag($0.id) }
                    }
                }
                SecureField("本设备通话凭据",text:$credential).textFieldStyle(.roundedBorder)
                Text("两台设备须分别获授权。保存后自动交换，避免同时修改同一条记录。").font(.caption).foregroundStyle(.secondary)
                Button(joining ? "确认加入" : "发起邀请") {
                    client.start(engine:engine,credential:credential,document:document,joining:joining ? invitation:nil,refresh:refresh)
                    credential = ""; invitation = ""
                }.buttonStyle(AurumPrimary()).disabled(credential.isEmpty || document == "" || (joining && invitation.isEmpty))
            } else {
                if !client.invitation.isEmpty {
                    Text("邀请有效期 10 分钟，请通过可信渠道交给对方。")
                    Text(client.invitation).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item:client.invitation) {Label("分享邀请",systemImage:"square.and.arrow.up")}
                }
                Button("停止公网连接",role:.destructive) { client.stop() }
            }
            Text(client.status).foregroundStyle(.secondary)
        }
    }
}
