import PhotosUI
import UniformTypeIdentifiers
import CryptoKit
import SwiftUI
import UIKit

/// Root: mode chooser → VITA 4-tabs or OPERA 5-tabs (Mac parity).
struct RootView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        Group {
            if store.needsModeChooser || store.productMode == nil {
                ModeChooserView()
            } else if store.productMode == .opera {
                OperaWorkspaceView()
            } else {
                vitaTabs
            }
        }
    }

    private var vitaTabs: some View {
        TabView(selection: $store.tab) {
            ForEach(AurumTab.allCases) { tab in
                NavigationStack {
                    tabBody(tab)
                        .navigationTitle(tab.zhTitle)
                        .navigationBarTitleDisplayMode(.large)
                }
                .tabItem {
                    Label(tab.zhTitle, systemImage: tab.systemImage)
                }
                .tag(tab)
            }
        }
        .tint(AurumTheme.gold)
        .background(AurumTheme.obsidian.ignoresSafeArea())
    }

    @ViewBuilder
    private func tabBody(_ tab: AurumTab) -> some View {
        switch tab {
        case .chat: ChatView()
        case .letters: LettersView()
        case .memory: MemoryView()
        case .me: MeView()
        }
    }
}

private struct PrivateExport: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw URLError(.cannotOpenFile) }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:bytes)
    }
}

struct ChatView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = ""

    @State private var query = ""
    @State private var starredOnly = false
    @State private var replyID:String?
    private var rows:[ChatLine] {
        store.messages.filter { line in
            (!starredOnly || store.favorites.contains(line.id)) &&
            (query.isEmpty || line.text.localizedCaseInsensitiveContains(query) ||
                (store.files[line.id] ?? "").localizedCaseInsensitiveContains(query))
        }
    }

    @State private var picking = false
    @State private var selection: PhotosPickerItem?
    @State private var photo: PrivatePhoto?
    @State private var pairedCode: String?
    @State private var loadingPhoto = false
    @State private var exporting = false
    @State private var file: PrivateExport?
    @State private var filename = ""
    @State private var downloading = false

    var body: some View {
        VStack(spacing: 0) {
            DeliveryBar(relay:store.nativeRelay)
            HStack {
                TextField("搜索消息和文件",text:$query).textFieldStyle(.roundedBorder)
                Button { starredOnly.toggle() } label: { Image(systemName:starredOnly ? "star.fill":"star") }
                    .accessibilityLabel("只看收藏")
            }.padding(.horizontal)
            if let error = store.lastError { Text(error).font(.caption).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if rows.isEmpty {
                        Text(store.messages.isEmpty ? "端到端加密私人对话。发送第一条消息开始聊天。" : "没有符合条件的消息。")
                            .font(.subheadline)
                            .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                            .padding(.top, 24)
                    }
                    ForEach(rows) { line in
                        HStack {
                            if line.direction == .out { Spacer(minLength: 40) }
                            VStack(alignment:.trailing,spacing:3) {
                            Text(line.text)
                                .padding(12)
                                .foregroundStyle(line.direction == .out ? AurumTheme.obsidian : AurumTheme.ivory)
                                .background(line.direction == .out ? AurumTheme.gold : AurumTheme.ink)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contextMenu {
                                    Button("引用回复") { replyID = line.id }
                                    Button(store.favorites.contains(line.id) ? "取消收藏" : "收藏") { store.toggleFavorite(line.id) }
                                }
                            if store.favorites.contains(line.id) { Image(systemName:"star.fill").font(.caption) }
                            if let name = store.files[line.id] {
                                ClipMessageButton(relay:store.nativeRelay,id:line.id,mime:store.mediaTypes[line.id])
                                Button(ClipType(mime:store.mediaTypes[line.id]) == nil ? "保存附件 · " + name : "保存到文件") {
                                    downloading = true
                                    Task {
                                        defer { downloading = false }
                                        do {
                                            let (name,data) = try await store.nativeRelay.openFile(id:line.id)
                                            filename = name
                                            file = PrivateExport(bytes:data)
                                            exporting = true
                                            store.lastError = nil
                                        } catch { store.lastError = "未能下载或验证附件，请检查连接后重试" }
                                    }
                                }.disabled(downloading)
                            }
                            if line.direction == .out {
                                let states = ["queued":"等待发送","relay_accepted":"中继已接收","delivered":"对方设备已收到","read":"对方已读","cancelled":"已停止投递"]
                                Text(states[store.delivery[line.id] ?? ""] ?? "仅本机").font(.caption2).foregroundStyle(.secondary)
                            } else if store.readReceiptsEnabled && !store.readSent.contains(line.id) {
                                Button("发送已读回执") { store.nativeRelay.read(line.id) }.font(.caption2)
                            }
                            }
                            if line.direction == .in { Spacer(minLength: 40) }
                        }
                    }
                }
                .padding()
            }
            if let reply = store.messages.first(where:{ $0.id == replyID }) {
                HStack {
                    Text(reply.text).lineLimit(1)
                    Spacer()
                    Button("取消引用") { replyID = nil }
                }.font(.caption).padding(.horizontal)
            }
            HStack(spacing: 10) {
                PhotosPicker(selection:$selection,matching:.images) {
                    Image(systemName:"photo")
                }.accessibilityLabel("选择照片").disabled(loadingPhoto)
                ClipComposerButton(relay:store.nativeRelay)
                Button { picking = true } label: { Image(systemName:"paperclip") }
                    .accessibilityLabel("从文件发送图片或附件")
                TextField("输入消息…", text: $draft)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(AurumTheme.ink)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Button("发送") {
                    guard !draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
                    var text = draft
                    if let line = store.messages.first(where:{ $0.id == replyID }) {
                        let excerpt = line.text.split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ").prefix(120)
                        text = "> \(excerpt)\n\n\(draft)"
                    }
                    if store.sendText(text) != nil { draft = ""; replyID = nil }
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
                .foregroundStyle(AurumTheme.obsidian)
            }
            .padding()
        }
        .background(AurumTheme.obsidian)
        .task(id:selection) {
            guard let selection else { return }
            let safety = store.nativeRelay.safety
            loadingPhoto = true
            defer { loadingPhoto = false }
            do {
                guard let safety, let image = try await selection.loadTransferable(type:PrivatePhoto.self)
                else { throw URLError(.cannotDecodeContentData) }
                guard !Task.isCancelled, safety == store.nativeRelay.safety else { return }
                pairedCode = safety
                photo = image
                store.lastError = nil
            } catch {
                if !Task.isCancelled { store.lastError = "请确认已配对并选择可读取的照片" }
            }
        }
        .sheet(isPresented:Binding(get:{ photo != nil },set:{ if !$0 { photo = nil; selection = nil } })) {
            VStack(spacing:18) {
                if let photo, let image = UIImage(data:photo.jpeg) {
                    Image(uiImage:image).resizable().scaledToFit()
                    Text("将发送压缩的静态照片，长边最多 2048 像素，不附带原始定位信息。").font(.caption)
                    Button("发送照片") {
                        do {
                            guard pairedCode != nil, pairedCode == store.nativeRelay.safety else { throw URLError(.cancelled) }
                            _ = try store.nativeRelay.queueFile(data:photo.jpeg,filename:"Photo-" + UUID().uuidString + ".jpg")
                            store.lastError = nil
                        } catch { store.lastError = "照片未加入发件箱，请确认连接对象后重试" }
                        self.photo = nil
                        selection = nil
                    }.buttonStyle(.borderedProminent)
                }
                Button("取消") { photo = nil; selection = nil }
            }.padding()
        }
        .fileImporter(isPresented:$picking,allowedContentTypes:[.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                _ = try store.nativeRelay.queueFile(at:url)
                store.lastError = nil
            } catch { store.lastError = "未加入发件箱，请确认已配对并选择不超过 100 MiB 的非空文件" }
        }
        .fileExporter(isPresented:$exporting,document:file,contentType:.data,defaultFilename:filename) { result in
            file = nil
            if case .failure = result { store.lastError = "未能保存附件" }
        }
        .onDisappear { file = nil; photo = nil; selection = nil }

    }
}

struct LettersView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showCapsule = false
    @State private var capsuleTitle = ""
    @State private var capsuleBody = ""
    @State private var unlockDate = Date().addingTimeInterval(86400 * 30)

    var body: some View {
        List {
            Section {
                Text("Powered by V-Mail Private · 独立私人邮件域")
                    .font(.caption)
                    .foregroundStyle(AurumTheme.gold)
                Button {
                    showCapsule = true
                } label: {
                    Label("创建时间胶囊", systemImage: "lock.rectangle.on.rectangle")
                }
                .foregroundStyle(AurumTheme.gold)
                .disabled(!store.bound)
            }
            if store.letters.isEmpty {
                Text("还没有私人书信。绑定完成后可通过专属私人邮件域寄信或设定时间胶囊。")
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
            }
            ForEach(store.letters) { letter in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(letter.title).font(.headline).foregroundStyle(AurumTheme.gold)
                        Spacer()
                        if letter.isCapsule {
                            Label(
                                letter.stationery == "time_capsule" ? "时间胶囊" : "未来书信",
                                systemImage: letter.stationery == "time_capsule" ? "lock.rectangle.on.rectangle" : "clock"
                            )
                            .font(.caption2)
                            .foregroundStyle(AurumTheme.gold)
                        }
                    }
                    if letter.locked {
                        Text("尚未解锁 · \(letter.deliverAt.map { ISO8601DateFormatter().string(from: $0) } ?? "")")
                            .font(.caption)
                            .foregroundStyle(AurumTheme.ivory.opacity(0.55))
                        Text(AurumTimeCapsule.defaultHonestyNote)
                            .font(.caption2)
                            .foregroundStyle(AurumTheme.ivory.opacity(0.45))
                    } else {
                        Text(letter.body).foregroundStyle(AurumTheme.ivory)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
        .sheet(isPresented: $showCapsule) {
            NavigationStack {
                Form {
                    TextField("标题", text: $capsuleTitle)
                    TextField("正文", text: $capsuleBody, axis: .vertical)
                        .lineLimit(4...10)
                    DatePicker("解锁时刻", selection: $unlockDate, in: Date()...)
                    Text(AurumTimeCapsule.defaultHonestyNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("时间胶囊")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showCapsule = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("密封") {
                            if store.createTimeCapsule(
                                title: capsuleTitle,
                                message: capsuleBody,
                                unlockAt: unlockDate
                            ) {
                                capsuleTitle = ""
                                capsuleBody = ""
                                showCapsule = false
                            }
                        }
                        .disabled(capsuleBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .onAppear {
            store.reloadTimeCapsules()
            store.mergeCapsulesIntoLetters()
        }
    }
}

struct MemoryView: View {
    @EnvironmentObject private var store: AppStore
    @State private var newTitle = ""
    @State private var newBody = ""
    @State private var showConstellation = false

    var body: some View {
        let map = store.currentConstellation()
        List {
            Section {
                Button {
                    showConstellation = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("CONSTELLATION · 双星星座")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AurumTheme.gold)
                            if map.bound {
                                Text(map.catalogCode)
                                    .font(.headline.monospaced())
                                    .foregroundStyle(AurumTheme.ivory)
                                Text("轨道 \(map.orbitAngleDeg)° · 珍藏星 \(map.memoryStars.count)")
                                    .font(.caption)
                                    .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                            } else {
                                Text("建立唯一连接后生成专属双星标识")
                                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
                            }
                        }
                        Spacer()
                        Image(systemName: "sparkles")
                            .foregroundStyle(AurumTheme.gold)
                    }
                }
                .disabled(!map.bound)
            }
            Section("发布纯文字回忆") {
                TextField("标题（可选）", text: $newTitle)
                TextField("写下文字、日记或故事…", text: $newBody)
                Button("发布至 Memory") {
                    store.publishTextMemory(title: newTitle, body: newBody)
                    newTitle = ""
                    newBody = ""
                }
                .foregroundStyle(AurumTheme.gold)
            }
            Section("LIBER MEMORIAE · 一周年实体纪念书") {
                Text("连续保持同一有效绑定关系满一个自然年后解锁一键纪念书生成。普通个人数据导出永不受限。")
                    .font(.caption)
                    .foregroundStyle(AurumTheme.ivory.opacity(0.75))
            }
            Section("共同回忆") {
                if store.memories.isEmpty {
                    Text("还没有回忆记录。")
                        .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                }
                ForEach(store.memories) { mem in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mem.title).font(.headline).foregroundStyle(AurumTheme.gold)
                            Text(mem.story).font(.body)
                        }
                        Spacer()
                        Button {
                            store.toggleMemoryStar(mem)
                        } label: {
                            Image(systemName: mem.starred ? "star.fill" : "star")
                                .foregroundStyle(AurumTheme.gold)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
        .sheet(isPresented: $showConstellation) {
            IOSConstellationSheet().environmentObject(store)
        }
    }
}

private struct IOSConstellationSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let map = store.currentConstellation()
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if map.bound {
                    Text(map.catalogCode)
                        .font(.title2.monospaced().weight(.semibold))
                        .foregroundStyle(AurumTheme.gold)
                    Text("orbit \(map.orbitAngleDeg)° · separation \(map.binarySeparation) · 珍藏 \(map.memoryStars.count)")
                        .font(.caption)
                        .foregroundStyle(AurumTheme.ivory.opacity(0.7))
                    IOSConstellationCanvas(map: map)
                        .frame(maxWidth: .infinity)
                        .frame(height: 280)
                        .background(AurumTheme.ink, in: RoundedRectangle(cornerRadius: 14))
                    if map.memoryStars.isEmpty {
                        Text("将回忆点亮为星标后，星点会落在双方专属轨道上。")
                            .font(.callout)
                            .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                    } else {
                        ForEach(map.memoryStars) { star in
                            HStack {
                                Text(star.title).foregroundStyle(AurumTheme.ivory)
                                Spacer()
                                Text(String(format: "m%.1f", star.magnitude))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(AurumTheme.gold)
                            }
                        }
                    }
                } else {
                    Text("未绑定")
                        .foregroundStyle(AurumTheme.ivory)
                }
                Spacer()
            }
            .padding()
            .background(AurumTheme.obsidian.ignoresSafeArea())
            .navigationTitle("双星星座")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct IOSConstellationCanvas: View {
    let map: AurumConstellation.Map

    var body: some View {
        Canvas { ctx, size in
            guard map.bound else { return }
            let sx = size.width / 440.0
            let sy = size.height / 280.0
            let gold = Color(red: 0.79, green: 0.66, blue: 0.42)

            if map.primaryStars.count >= 2 {
                let a = CGPoint(x: map.primaryStars[0].x * sx, y: map.primaryStars[0].y * sy)
                let b = CGPoint(x: map.primaryStars[1].x * sx, y: map.primaryStars[1].y * sy)
                var line = Path()
                line.move(to: a)
                line.addQuadCurve(to: b, control: CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - 10))
                ctx.stroke(line, with: .color(gold.opacity(0.55)), lineWidth: 1.2)
                for p in [a, b] {
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(gold))
                }
            }
            for star in map.memoryStars {
                let p = CGPoint(x: star.x * sx, y: star.y * sy)
                let r = max(1.5, star.magnitude * 0.9)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                    with: .color(gold.opacity(0.9))
                )
            }
        }
    }
}

struct MeView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var screenCapture = AurumScreenCapture.shared
    @ObservedObject private var screenUplink = AurumScreenShareUplink.shared
    @State private var peerHostDraft = ""
    @State private var peerPortDraft = "49000"

    var body: some View {
        List {
            Section("产品模式") {
                LabeledContent("发行版", value: AurumIOSProductInfo.releaseName)
                LabeledContent("当前空间", value: store.productMode?.enTitle ?? "未选择")
                LabeledContent("核心 ABI", value: store.coreVersion)
                Button("返回 VITA / OPERA 选择") {
                    store.returnToModeChooser()
                }
                .foregroundStyle(AurumTheme.gold)
            }
            Section("我的设备") {
                DeviceSyncPanel(sync:store.nativeRelay.mirror)
                NavigationLink("笔记、约定与待办") { DeviceWorkspaceView() }
            }
            Section("唯一连接与专属域名") {
                LabeledContent("设备", value: store.identity.label)
                LabeledContent("连接状态", value: store.bound ? "已绑定" : "未绑定")
                if !store.aurumDomainUri.isEmpty {
                    LabeledContent("专属域", value: store.aurumDomainUri)
                }
                if store.bound {
                    LabeledContent("星座目录", value: store.currentConstellation().catalogCode)
                    LabeledContent("时间胶囊", value: "\(store.timeCapsules.count)")
                }
            }
            Section("屏幕共享 · ReplayKit → SFrame") {
                Text(screenCapture.statusLine)
                    .font(.caption)
                    .foregroundStyle(AurumTheme.ivory.opacity(0.75))
                LabeledContent("ReplayKit", value: screenCapture.recorderAvailable ? "available" : "unavailable")
                LabeledContent("帧", value: "cap=\(screenCapture.framesCaptured) enc=\(screenCapture.framesSent) up=\(screenUplink.framesSent)")
                TextField("媒体对端 host", text: $peerHostDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("UDP port", text: $peerPortDraft)
                    .keyboardType(.numberPad)
                Button(screenUplink.configured ? "更新 SFrame 对端" : "配置 SFrame 对端") {
                    let port = UInt16(peerPortDraft) ?? 0
                    let keyMaterial = Data((store.safetyNumber + "|screen-share-v1").utf8)
                    let key = Data(SHA256.hash(data: keyMaterial))
                    screenUplink.configure(host: peerHostDraft, port: port, baseKey: key)
                }
                .foregroundStyle(AurumTheme.gold)
                .disabled(!store.bound || peerHostDraft.isEmpty)
                Button(screenCapture.active ? "停止屏幕共享" : "开始屏幕共享") {
                    if screenCapture.active {
                        screenCapture.stop()
                    } else {
                        screenCapture.start()
                    }
                }
                .foregroundStyle(AurumTheme.gold)
                if let preview = screenCapture.previewImage {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                Text(store.language == .en
                    ? "One-to-one private call media. No group calls. Without a paired peer, video is encoded and previewed on this device only. Call encryption is not independently verified."
                    : "一对一私人通话。不做多方会议。未配对时只在本机编码和预览。通话加密尚未独立核验。")
                    .font(.caption2)
                    .foregroundStyle(AurumTheme.ivory.opacity(0.55))
            }
            Section(store.language == .en ? "Quiet and privacy" : "免打扰与隐私") {
                Picker(store.language == .en ? "Language" : "界面语言", selection: Binding(
                    get: { store.language },
                    set: { store.setLanguage($0) }
                )) {
                    ForEach(AurumIOSLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                Toggle("静谧免打扰模式", isOn: Binding(
                    get: { store.quietMode },
                    set: { store.persistQuiet(quietMode: $0) }
                ))
                Toggle("发送已读回执", isOn: Binding(
                    get: { store.readReceiptsEnabled },
                    set: { store.persistQuiet(readReceipts: $0) }
                ))
                IOSQuietHoursControls()
            }
            Section("安全说明") {
                Text(store.language == .en
                    ? "End-to-end encryption is on by default, and silent downgrade is refused. An independent cryptographic audit is not finished."
                    : "端到端加密默认开启，并拒绝静默降级。独立密码审计尚未完成。")
                    .font(.caption)
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}

private struct IOSQuietHoursControls: View {
    @EnvironmentObject private var store: AppStore
    @State private var start = "22:00"
    @State private var end = "08:00"

    var body: some View {
        Toggle("安静时段", isOn: Binding(
            get: { store.quietHours.enabled },
            set: { enabled in
                store.persistQuiet(quietHoursEnabled: enabled, quietHoursStart: start, quietHoursEnd: end)
            }
        ))
        .onAppear {
            start = store.quietHours.start
            end = store.quietHours.end
        }
        if store.quietHours.enabled {
            TextField("开始 HH:mm", text: $start)
                .textInputAutocapitalization(.never)
                .onSubmit { saveClocks() }
            TextField("结束 HH:mm", text: $end)
                .textInputAutocapitalization(.never)
                .onSubmit { saveClocks() }
            Text("跨午夜有效，例如 22:00–08:00。写入本机保险库。")
                .font(.caption2)
                .foregroundStyle(AurumTheme.ivory.opacity(0.55))
        }
    }

    private func saveClocks() {
        store.persistQuiet(quietHoursEnabled: true, quietHoursStart: start, quietHoursEnd: end)
    }
}

private struct DeviceWorkspaceView:View {
    @EnvironmentObject private var store:AppStore
    @State private var title = ""
    @State private var detail = ""
    @State private var kind = 0
    @State private var day = Date()
    var body:some View {
        Form {
            Section("新建") {
                Picker("类型",selection:$kind) {
                    Text("笔记").tag(0)
                    Text("约定").tag(1)
                    Text("待办").tag(2)
                }.pickerStyle(.segmented)
                TextField("标题",text:$title)
                if kind != 2 { TextField("内容",text:$detail,axis:.vertical) }
                if kind == 1 { DatePicker("日期",selection:$day,displayedComponents:.date) }
                Button("保存") {
                    let date = DateFormatter()
                    date.locale = Locale(identifier:"en_US_POSIX")
                    date.dateFormat = "yyyy-MM-dd"
                    let ops = ["collab.note_upsert","collab.event_upsert","collab.todo_upsert"]
                    store.changeShared(ops[kind],args:["title":title,"content":detail,"notes":detail,"date_iso":date.string(from:day)])
                    title = ""
                    detail = ""
                }.disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            Section("本机记录") {
                ForEach(store.sharedRows) { row in
                    if let done = row.done {
                        Button { store.changeShared("collab.todo_toggle",args:["todo_id":row.id]) } label: {
                            Label(row.title,systemImage:done ? "checkmark.circle.fill" : "circle")
                        }
                    } else {
                        VStack(alignment:.leading) {
                            Text(row.title).font(.headline)
                            Text(row.detail).font(.callout)
                        }
                    }
                }
            }
        }.navigationTitle("同步资料")
    }
}
