import Foundation
import Security
import Network
import SwiftUI
import UniformTypeIdentifiers

/// One foreground connection between two vaults owned by the same user.
/// The Bonjour instance is public. The random pairing secret stays in memory.
@MainActor
final class DeviceSync: ObservableObject {
    private static let service = "_aurum-mirror._tcp"
    private nonisolated static let packetLimit = 128 * 1024 * 1024
    private static let blockLimit = 15 * 1024 * 1024
    private struct Offer: Codable {
        let version: String
        let envelope: String
        let blocks: [String]
    }
    enum Failure: Error { case code, frame, offline, stopped, changed }
    @Published private(set) var status = "未开启"
    @Published private(set) var invitation = ""
    @Published private(set) var active = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var applied = 0
    @Published private(set) var receivedBlocks = 0
    var port: NWEndpoint.Port? { listener?.port }
    var peerAddress: String? {
        guard case let .hostPort(host,_) = link?.currentPath?.remoteEndpoint else { return nil }
        return String(describing:host).components(separatedBy:"%").first
    }
    private var listener: NWListener?
    private var link: NWConnection?
    private var worker: Task<Void,Never>?
    private var timeout: Task<Void,Never>?
    private var reconnect: Task<Void,Never>?
    private var token = UUID()
    private var key = ""
    private var deferred = false
    private var endpoint: NWEndpoint?
    static func directEndpoint(_ address:String) -> NWEndpoint? {
        let parts = address.trimmingCharacters(in:.whitespacesAndNewlines).split(separator:":",omittingEmptySubsequences:false)
        guard parts.count == 2, let ip = IPv4Address(String(parts[0])),
              let port = UInt16(parts[1]),port != 0, let target = NWEndpoint.Port(rawValue:port) else { return nil }
        return .hostPort(host:.ipv4(ip),port:target)
    }

    private(set) weak var relay: AurumZeroPythonRelay?

    private weak var desk: OperaEngine?
    private var deskOnly = false
    private var invitationTimer: DispatchWorkItem?
    var onDeskChange: (() -> Void)?
    init(workspace: Bool) { deskOnly = workspace }
    func bindDesk(_ engine: OperaEngine) {
        guard deskOnly else { return }
        if desk !== engine { stop(); desk = engine }
    }
    private var prefix: String { deskOnly ? "AURUM-DESK1" : "AURUM92" }

    init(_ relay:AurumZeroPythonRelay) { self.relay = relay }

    private static func parameters(_ key:String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = Data(key.utf8).withUnsafeBytes { DispatchData(bytes:$0) }
        let identity = Data("aurum-mirror-v1".utf8).withUnsafeBytes { DispatchData(bytes:$0) }
        sec_protocol_options_add_pre_shared_key(options,secret as __DispatchData,identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(options,tls_ciphersuite_t(rawValue:0x00A8)!)
        let p = NWParameters(tls:tls)
        p.includePeerToPeer = true
        return p
    }

    func stop(_ message:String = "已停止") {
        invitationTimer?.cancel()
        token = UUID()
        worker?.cancel()
        timeout?.cancel()
        reconnect?.cancel()
        listener?.cancel()
        link?.cancel()
        listener = nil
        link = nil
        endpoint = nil
        worker = nil
        timeout = nil
        reconnect = nil
        invitation = ""
        key = ""
        active = false
        status = message
    }

    func host(advertise:Bool = true) {
        stop()
        let name = "Aurum-" + UUID().uuidString.prefix(12)
        var bytes = [UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes) == errSecSuccess else {
            status = "无法生成同步码"
            return
        }
        key = Data(bytes).base64EncodedString()
        let current = token
        do {
            let server = try NWListener(using:Self.parameters(key))
            if advertise { server.service = NWListener.Service(name:String(name),type:Self.service) }
            listener = server
            active = true
            applied = 0
            receivedBlocks = 0
            lastSync = nil
            status = "正在开启本机连接"
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.token == current else { return }
                    switch state {
                    case .ready:
                        self.invitation = self.prefix + "|" + name + "|" + self.key
                        self.status = "等待另一台设备加入"
                    case .failed: self.stop("无法监听，请检查本地网络权限")
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.token == current, self.link == nil else { connection.cancel(); return }
                    self.connect(connection,initiator:false)
                }
            }
            server.start(queue:.main)
            if deskOnly {
                let expiry = DispatchWorkItem { [weak self] in
                    guard let self, self.token == current else { return }
                    self.invitation = ""
                    self.listener?.cancel()
                    self.listener = nil
                    if self.link == nil { self.stop("同步码已过期，请重新生成") }
                }
                invitationTimer = expiry
                DispatchQueue.main.asyncAfter(deadline:.now() + 600, execute:expiry)
            }
        } catch { stop("无法启动设备同步") }
    }

    func join(_ raw:String, loopback:NWEndpoint.Port? = nil, direct:NWEndpoint? = nil) {
        stop()
        let parts = raw.trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"|")
        guard parts.count == 3, parts[0] == prefix, parts[1].hasPrefix("Aurum-"),
              parts[1].utf8.count == 18, Data(base64Encoded:parts[2])?.count == 32 else {
            status = "同步码格式不正确"
            return
        }
        key = parts[2]
        endpoint = direct ?? loopback.map { .hostPort(host:"127.0.0.1",port:$0) } ??
            .service(name:parts[1],type:Self.service,domain:"local.",interface:nil)
        active = true
        applied = 0
        receivedBlocks = 0
        lastSync = nil
        dial()
    }

    private func dial() {
        guard let endpoint, active, link == nil else { return }
        connect(NWConnection(to:endpoint,using:Self.parameters(key)),initiator:true)
    }

    private func connect(_ connection:NWConnection, initiator:Bool) {
        link = connection
        status = "正在验证设备"
        armTimeout(connection,seconds:15)
        connection.stateUpdateHandler = { [weak self,weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.link === connection else { return }
                switch state {
                case .ready:
                    self.worker = Task { [weak self] in
                        guard let self else { return }
                        do { try await self.run(connection,initiator:initiator) }
                        catch { self.lost(connection) }
                    }
                case .failed, .cancelled: self.lost(connection)
                default: break
                }
            }
        }
        connection.start(queue:.main)
    }

    private func armTimeout(_ connection:NWConnection,seconds:UInt64 = 90) {
        timeout?.cancel()
        timeout = Task { [weak self,weak connection] in
            do { try await Task.sleep(nanoseconds:seconds*1_000_000_000) } catch { return }
            if let connection { self?.lost(connection) }
        }
    }

    private func lost(_ connection:NWConnection) {
        guard link === connection else { return }
        timeout?.cancel()
        worker?.cancel()
        link = nil
        connection.cancel()
        if deskOnly && listener == nil && endpoint == nil { stop("连接已结束，请重新生成同步码"); return }
        status = deskOnly ? "工作同步中断，请检查网络和同步码。" : "同步中断，请检查网络、同步码及附件。等待重新连接"
        if endpoint != nil {
            reconnect = Task { [weak self] in
                do { try await Task.sleep(nanoseconds:3_000_000_000) } catch { return }
                self?.dial()
            }
        }
    }

    private func send(_ data:Data, _ c:NWConnection) async throws {
        guard link === c, data.count <= Self.packetLimit else { throw Failure.frame }
        armTimeout(c)
        var n = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of:&n) { Data($0) }
        frame.append(data)
        try await withCheckedThrowingContinuation { (next:CheckedContinuation<Void,Error>) in
            c.send(content:frame,completion:.contentProcessed { error in
                if let error { next.resume(throwing:error) } else { next.resume() }
            })
        }
        guard link === c else { throw Failure.stopped }
    }

    private func exact(_ count:Int,_ c:NWConnection) async throws -> Data {
        var result = Data()
        while result.count < count {
            guard link === c else { throw Failure.stopped }
            let request = min(512*1024,count-result.count)
            let part:Data = try await withCheckedThrowingContinuation { next in
                c.receive(minimumIncompleteLength:1,maximumLength:request) { bytes,_,_,error in
                    if let data = bytes, !data.isEmpty { next.resume(returning:data) }
                    else { next.resume(throwing:error.map { $0 as Error } ?? Failure.offline) }
                }
            }
            result.append(part)
        }
        guard link === c else { throw Failure.stopped }
        return result
    }

    private func receive(_ c:NWConnection,limit:Int = packetLimit) async throws -> Data {
        armTimeout(c)
        let count = try await exact(4,c).reduce(0) { $0*256 + Int($1) }
        guard count <= limit else { throw Failure.frame }
        return try await exact(count,c)
    }

    private func push(_ c:NWConnection,previous:String?) async throws -> String? {
        guard let relay else { throw Failure.stopped }
        if relay.pending != 0 || relay.collected != nil {
            deferred = true
            try await send(Data([0]),c)
            return previous
        }
        let version = try relay.syncVersion()
        if version == previous {
            try await send(Data(),c)
            return previous
        }
        let capture = try await relay.captureSync(password:key)
        let offer = Offer(version:capture.version,envelope:capture.envelope,blocks:capture.digests.sorted())
        try await send(JSONEncoder().encode(offer),c)
        let wanted = try JSONDecoder().decode([String].self,from:try await receive(c,limit:8*1024*1024))
        guard wanted.count == Set(wanted).count, Set(wanted).isSubset(of:capture.digests) else { throw Failure.frame }
        for (n,digest) in wanted.enumerated() {
            status = "发送附件 · \(n+1)/\(wanted.count)"
            try await send(relay.cached(digest),c)
        }
        let result = try await receive(c,limit:1)
        guard result == Data([1]) else {
            deferred = true
            return previous
        }
        return capture.version
    }

    private func pull(_ c:NWConnection) async throws {
        guard let relay else { throw Failure.stopped }
        let packet = try await receive(c)
        if packet.isEmpty { return }
        if packet == Data([0]) { deferred = true; return }
        let offer = try JSONDecoder().decode(Offer.self,from:packet)
        guard offer.blocks.count <= 100000, Set(offer.blocks).count == offer.blocks.count,
              offer.blocks.allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } })
        else { throw Failure.frame }
        let wanted = offer.blocks.filter { (try? relay.cached($0)) == nil }
        try await send(JSONEncoder().encode(wanted),c)
        for (n,digest) in wanted.enumerated() {
            status = "接收附件 · \(n+1)/\(wanted.count)"
            let data = try await receive(c,limit:Self.blockLimit)
            try relay.saveCipher(data,digest:digest)
            receivedBlocks += 1
        }
        guard relay.pending == 0 else { deferred = true; try await send(Data([0]),c); return }
        applied += try relay.applySync(offer.envelope,password:key)
        try await send(Data([1]),c)
    }

    private func runDesk(_ c:NWConnection,initiator:Bool) async throws {
        var previous:Data?
        let limit = 16 * 1024 * 1024
        func publish() async throws {
            guard let desk else { throw Failure.stopped }
            let data = try desk.deskPayload()
            guard data.count <= limit else { throw Failure.frame }
            try await send(previous == data ? Data([0]) : data,c)
            previous = data
        }
        func consume() async throws {
            let packet = try await receive(c,limit:limit)
            guard link === c,let desk else { throw Failure.stopped }
            if packet == Data([0]) { return }
            let count = try desk.applyDesk(packet)
            if count > 0 { applied += count; onDeskChange?() }
        }
        while link === c {
            try Task.checkCancellation()
            if initiator { try await publish(); try await consume() }
            else { try await consume(); try await publish() }
            lastSync = Date()
            status = "工作空间已连接 · 自动同步中"
            if initiator { try await Task.sleep(nanoseconds:2_000_000_000) }
        }
    }

    private func run(_ connection:NWConnection,initiator:Bool) async throws {
        if deskOnly {
            try await runDesk(connection,initiator:initiator)
            return
        }
        var previous:String?
        status = "设备已连接，正在同步"
        while link === connection {
            try Task.checkCancellation()
            deferred = false
            if initiator {
                previous = try await push(connection,previous:previous)
                try await pull(connection)
            } else {
                try await pull(connection)
                previous = try await push(connection,previous:previous)
            }
            if relay?.pending == 0 && !deferred {
                lastSync = Date()
                status = "已连接 · 自动同步中"
            } else { status = "等待两端完成待发项目或备份" }
            if initiator { try await Task.sleep(nanoseconds:2_000_000_000) }
        }
    }
}

struct DeviceSyncPanel:View {
    @ObservedObject var sync:DeviceSync
    @State private var code = ""
    @State private var address = ""
    @State private var show = false
    @State private var confirm = false
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Label("我的设备同步",systemImage:"ipad.and.macbook").font(.headline)
            Text("仅限自己的 Mac、iPad 和 iPhone。连接后会双向合并两台设备的聊天、附件、书信、回忆、笔记和日程。不会复制登录凭据或聊天会话。")
                .font(.callout)
            if let relay = sync.relay { DeviceInbox(relay:relay) }
            if sync.active {
                Text(sync.status).font(.callout).foregroundStyle(.secondary)
                if let date = sync.lastSync {
                    Text("上次同步 " + date.formatted() + " · 已合并 \(sync.applied) 项更新").font(.caption)
                }
                if !sync.invitation.isEmpty {
                    DisclosureGroup("显示私密同步码",isExpanded:$show) {
                        if let qr = PairingCard.qr(sync.invitation) {
                            Image(decorative:qr,scale:1).interpolation(.none).resizable().scaledToFit()
                                .frame(maxWidth:220).frame(maxWidth:.infinity)
                        }
                        Text(sync.invitation).font(.caption.monospaced()).textSelection(.enabled).privacySensitive()
                        if let host = AurumCallMediaBridge.primaryLANAddress(), let port = sync.port {
                            Text("备用直连地址 \(host):\(port.rawValue)").font(.caption.monospaced())
                                .textSelection(.enabled).privacySensitive()
                        }
                        Text("请勿发给聊天对象。停止后此码失效。").font(.caption).foregroundStyle(.orange)
                    }
                }
                Button("停止同步并使本次连接失效",role:.destructive) { sync.stop(); show = false }
            } else {
                Text("两台设备接入同一局域网，在其中一台生成同步码，另一台粘贴后加入。请保持应用在前台。").font(.caption)
                Button("生成私密同步码") { sync.host(); show = true }
                HStack {
                    SecureField("在此粘贴另一台设备的同步码",text:$code).textFieldStyle(.roundedBorder)
                    Button("加入同步") { confirm = true }.disabled(code.isEmpty || (!address.isEmpty && DeviceSync.directEndpoint(address) == nil))
                }
                TextField("自动发现失败时填写备用直连地址（可选）",text:$address).textFieldStyle(.roundedBorder)
                if !address.isEmpty && DeviceSync.directEndpoint(address) == nil {
                    Text("请填写另一台设备显示的 IPv4 地址和端口。").font(.caption).foregroundStyle(.orange)
                }
                Text(sync.status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert("合并两台设备的私人资料？",isPresented:$confirm) {
            Button("取消",role:.cancel) { code = "" }
            Button("确认都是我的设备") { sync.join(code,direct:DeviceSync.directEndpoint(address)); code = ""; address = "" }
        } message: {
            Text("已合并的记录会留在两台设备上。仅接受从自己设备上直接取得的同步码。")
        }
        .onChange(of:sync.lastSync != nil) { synced in if synced { show = false } }
        .onDisappear { code = ""; address = ""; show = false }
    }
}

private struct SyncExport:FileDocument {
    static var readableContentTypes:[UTType] { [.data] }
    let bytes:Data
    init(_ bytes:Data) { self.bytes = bytes }
    init(configuration:ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw DeviceSync.Failure.frame }
        bytes = data
    }
    func fileWrapper(configuration:WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:bytes)
    }
}

private struct DeviceInbox:View {
    @ObservedObject var relay:AurumZeroPythonRelay
    @State private var items:[AurumZeroPythonRelay.OwnItem] = []
    @State private var draft = ""
    @State private var choose = false
    @State private var exporting = false
    @State private var output:SyncExport?
    @State private var name = ""
    @State private var hint = ""
    var body:some View {
        DisclosureGroup("设备传输 · \(items.count)") {
            VStack(alignment:.leading,spacing:10) {
                Text("先保存到本机，开启设备同步后自动互传。不会发给聊天对象。").font(.caption)
                HStack {
                    TextField("给自己的留言",text:$draft).textFieldStyle(.roundedBorder)
                    Button("保存") {
                        do { try relay.saveForDevices(text:draft); draft = ""; hint = "" }
                        catch { hint = "留言保存失败" }
                    }.disabled(draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    Button { choose = true } label: { Image(systemName:"paperclip") }.accessibilityLabel("添加文件")
                }
                if !hint.isEmpty { Text(hint).font(.caption).foregroundStyle(.orange) }
                LazyVStack(alignment:.leading,spacing:8) {
                    ForEach(items) { item in
                        if item.file {
                            Button {
                                Task {
                                    do {
                                        let result = try await relay.openFile(id:item.id)
                                        name = result.0
                                        output = SyncExport(result.1)
                                        exporting = true
                                    } catch { hint = "文件读取失败，请重新连接并同步" }
                                }
                            } label: { Label(item.body,systemImage:"arrow.down.doc") }
                        } else { Text(item.body).textSelection(.enabled) }
                        Divider()
                    }
                }
            }.padding(.top,6)
        }
        .task(id:relay.libraryRevision) { items = (try? relay.ownItems()) ?? [] }
        .fileImporter(isPresented:$choose,allowedContentTypes:[.data]) { result in
            do {
                let file = try result.get()
                let scope = file.startAccessingSecurityScopedResource()
                defer { if scope { file.stopAccessingSecurityScopedResource() } }
                try relay.saveForDevices(text:"",file:file)
                hint = ""
            } catch { hint = "请选择不超过 100 MiB 的非空文件" }
        }
        .fileExporter(isPresented:$exporting,document:output,contentType:.data,defaultFilename:name) { result in
            output = nil
            if case .failure = result { hint = "没有导出文件" }
        }
    }
}

public struct DeskSyncButton: View {
    let engine: OperaEngine?
    let refresh: () -> Void
    @StateObject private var sync = DeviceSync(workspace:true)
    @StateObject private var remote = PublicDesk()
    @State private var useInternet = false
    @State private var showing = false
    @State private var address = ""
    @State private var code = ""
    @Environment(\.scenePhase) private var phase
    public init(engine:OperaEngine?, refresh:@escaping () -> Void) {
        self.engine = engine
        self.refresh = refresh
    }
    public var body: some View {
        Button { showing = true } label: {
            Label(remote.active ? remote.status : (sync.active ? sync.status : "同步工作空间"),systemImage:"arrow.triangle.2.circlepath")
        }.disabled(engine == nil)
        .accessibilityIdentifier("desk.sync")
        .onDisappear { sync.stop(); remote.stop(); code = "" }
        .onChange(of:phase) { if $0 == .background { sync.stop(); remote.stop(); code = "" } }
        .sheet(isPresented:$showing) {
            VStack(alignment:.leading,spacing:16) {
                HStack {
                    Text("同步工作空间").font(.title2.bold())
                    Spacer()
                    Button("关闭") { showing = false }
                }
                Picker("网络",selection:$useInternet) {
                    Text("局域网").tag(false)
                    Text("公网与协作").tag(true)
                }.pickerStyle(.segmented).disabled(sync.active || remote.active)
                if useInternet, let engine {
                    PublicDeskPanel(client:remote,engine:engine,refresh:refresh)
                } else {
                Text("仅与自己的设备配对。两端在同一局域网时，自动合并本机笔记、文档、任务和纪要，包括删除操作。不同步私人资料。")
                Text("同一记录同时编辑时只保留一个版本，请避免同时修改。关闭此面板后继续同步，退出工作空间或转入后台即停止。").font(.callout).foregroundStyle(.secondary)
                if let engine {
                    if sync.active {
                        if !sync.invitation.isEmpty {
                            Text("同步码 10 分钟内有效，仅限自己的另一台设备").font(.headline)
                            Text(sync.invitation).font(.callout.monospaced()).textSelection(.enabled)
                            ShareLink(item:sync.invitation) { Label("分享同步码",systemImage:"square.and.arrow.up") }
                            if let ip = AurumCallMediaBridge.primaryLANAddress(), let port = sync.port {
                                Text("手动连接地址  \(ip):\(port.rawValue)").font(.caption).textSelection(.enabled)
                            }
                        }
                        Button("停止同步",role:.destructive) { sync.stop() }
                    } else {
                        Button("生成同步码") {
                            sync.bindDesk(engine)
                            sync.onDeskChange = refresh
                            sync.host()
                        }.buttonStyle(AurumPrimary())
                        Divider()
                        TextField("粘贴另一台设备的同步码",text:$code).textFieldStyle(.roundedBorder)
                        TextField("手动连接地址（自动发现失败时填写）",text:$address).textFieldStyle(.roundedBorder)
                        Button("加入同步") {
                            sync.bindDesk(engine)
                            sync.onDeskChange = refresh
                            sync.join(code,direct:DeviceSync.directEndpoint(address))
                            code = ""
                        }.disabled(code.isEmpty || (!address.isEmpty && DeviceSync.directEndpoint(address) == nil))
                    }
                }
                Text(sync.status).foregroundStyle(.secondary)
                }
            }.padding(24)
            #if os(macOS)
            .frame(width:470)
            #endif
            .onDisappear { code = ""; address = "" }
        }
    }
}
