import AppKit
import AURUMCore
import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// Native SwiftUI + AppKit Chat view (Chapter 5.1).
/// Supports real E2EE messaging, replies, edits, recalls, favorites, reactions, search,
/// native file drag-and-drop & NSOpenPanel, attachment download/preview, native A/V call launch,
/// shared collaboration tools, and Stage-1 simulated red packets.
struct ChatView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow

    @State private var sending = false
    @State private var draftText: String = ""
    @State private var onlyFavorites = false
    @State private var searchText: String = ""
    @State private var isDropTargeted: Bool = false
    @State private var showCollabSheet: Bool = false
    @State private var showPaymentSheet: Bool = false
    @State private var previewMediaURL: URL?

    private var filteredMessages: [AurumMessage] {
        // Hide legacy chat-embedded call offers from the transcript UI.
        let visible = store.messages.filter { m in
            if onlyFavorites && m.favorited != true { return false }
            guard let t = m.text else { return true }
            return !t.hasPrefix(AurumCallMediaBridge.callSignalPrefix)
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return visible }
        return visible.filter { m in
            let hay = [m.text, m.caption, m.attachment?.filename].compactMap { $0 }.joined(separator: " ").lowercased()
            return hay.contains(q)
        }
    }

    var body: some View {
        Group {
            if store.isBound || !store.messages.isEmpty {
                boundChatBody
            } else {
                unboundWelcomeCard
            }
        }
        .safeAreaInset(edge:.top) {
            if store.zeroPythonMode { DeliveryBar(relay:store.nativeRelay) }
        }
        .background(AurumColors.canvas(for: scheme))
        .navigationTitle(store.isBound ? store.peerDisplayName : "Chat · 聊天")
        .navigationSubtitle(store.aurumDomain?.vosPrivateUri ?? (store.isBound ? "端到端加密 · 1:1 唯一连接" : "尚未建立唯一连接"))
        .toolbar {
            ToolbarItem {
                Button { onlyFavorites.toggle() } label: {
                    Label(onlyFavorites ? "显示全部" : "只看收藏",systemImage:onlyFavorites ? "star.fill" : "star")
                }.help(onlyFavorites ? "显示全部" : "只看收藏")
            }
            if store.isBound {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { openWindow(id:"relay-settings") } label: {
                        Label("互联网通话",systemImage:"globe")
                    }
                    Button {
                        Task {
                            await store.startPrivateCall(video: false)
                            openWindow(id: "call-window")
                        }
                    } label: {
                        Label("语音通话", systemImage: "phone")
                    }
                    .help("发起 1:1 私人语音通话")

                    Button {
                        Task {
                            await store.startPrivateCall(video: true)
                            openWindow(id: "call-window")
                        }
                    } label: {
                        Label("视频通话", systemImage: "video")
                    }
                    .help("发起 1:1 私人视频通话（原生 AVFoundation 窗口）")

                    Button {
                        showCollabSheet = true
                    } label: {
                        Label("双人协作", systemImage: "checklist")
                    }
                    .help("共同笔记 · 共同日历 · 共同待办")

                    Button {
                        showPaymentSheet = true
                    } label: {
                        Label("红包 / 账本（模拟）", systemImage: "gift")
                    }
                    .help("Stage-1 模拟测试模式（未启用真实资金交易）")

                    Button {
                        Task { await store.syncNow() }
                    } label: {
                        Label("同步", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索本地聊天记录")
        .sheet(isPresented: $showCollabSheet) {
            CollabWorkspaceSheet().environmentObject(store)
        }
        .sheet(isPresented: $showPaymentSheet) {
            SimulatedPaymentSheet().environmentObject(store)
        }
        .sheet(item: Binding(
            get: { previewMediaURL.map { IdentifiableURL(url: $0) } },
            set: { previewMediaURL = $0?.url }
        )) { item in
            NativeMediaPreviewSheet(url: item.url)
        }
    }

    private var unboundWelcomeCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "link.circle")
                .font(.system(size: 48))
                .foregroundStyle(AurumColors.accent(for: scheme))
            Text("建立你的唯一连接")
                .font(.title2.weight(.semibold))
            Text("AURUM IV 同一时间只允许绑定一位对象——朋友、家人、伴侣或长期伙伴。双方主动确认后，系统将自动建立专属私人域与端到端加密通道。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button("前往「我的」生成或接受邀请") {
                    store.selectedTab = .me
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumColors.accent(for: scheme))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var boundChatBody: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if filteredMessages.isEmpty {
                            Image(systemName:onlyFavorites ? "star" : "bubble.left.and.bubble.right").font(.largeTitle)
                                .foregroundStyle(.secondary).padding(.top,40)
                            Text(!searchText.isEmpty ? "没有匹配的本地消息。" : onlyFavorites ? "还没有收藏。右键点击消息即可收藏。" : "发送第一句话，或将文件拖到这里。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                        }
                        ForEach(filteredMessages) { msg in
                            messageRow(msg)
                                .id(msg.id)
                        }
                    }
                    .animation(.easeInOut(duration:0.18),value:onlyFavorites)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }
                .onChange(of: store.messages.count) { _ in
                    if let last = filteredMessages.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(AurumColors.accent(for: scheme), style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(8)
                    .opacity(isDropTargeted ? 0.85 : 0)
            )
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                store.isBound && handleDroppedFiles(providers)
            }

            Divider()

            if !store.isBound {
                Text("历史记录 · 只读。请在配对页建立新连接。").font(.callout).padding()
            } else { composer }
        }
    }

    @ViewBuilder private var composer: some View {
            if let reply = store.replyingTo {
                HStack {
                    Text("回复：\(reply.text ?? reply.attachment?.filename ?? "消息")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("取消") { store.replyingTo = nil }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(AurumColors.card(for: scheme))
            } else if store.editingMessage != nil {
                HStack {
                    Text("正在编辑消息…")
                        .font(.caption)
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Spacer()
                    Button("取消编辑") {
                        store.editingMessage = nil
                        draftText = ""
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(AurumColors.card(for: scheme))
            }

            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    pickAndSendFile()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.title3)
                }
                .buttonStyle(.bordered)
                .help("选择原始文件发送")
                if store.zeroPythonMode {
                    ClipComposerButton(relay:store.nativeRelay)
                        .disabled(store.rtcSession?.active == true)
                }

                TextField("输入端到端加密消息…（⌘↩ 发送）", text: $draftText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .onSubmit { sendDraft() }
                    .accessibilityIdentifier("chat-input")

                Button("发送") {
                    sendDraft()
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumColors.accent(for: scheme))
                .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(14)
            .background(AurumColors.card(for: scheme))
    }

    @ViewBuilder
    private func messageRow(_ msg: AurumMessage) -> some View {
        let isOut = msg.direction == "out"
        HStack {
            if isOut { Spacer(minLength: 80) }

            VStack(alignment: isOut ? .trailing : .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 6) {
                    if let q = msg.quotePreview, !q.isEmpty {
                        Text("回复：\(q)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)
                            .overlay(Rectangle().fill(AurumColors.accent(for: scheme)).frame(width: 2), alignment: .leading)
                    }

                    if msg.recalled == true {
                        Text("消息已撤回（无法删除对方此前已保存或截图的内容）")
                            .italic()
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if let att = msg.attachment {
                        HStack(spacing: 8) {
                            Image(systemName: attachmentIcon(att.mimeType))
                                .foregroundStyle(AurumColors.accent(for: scheme))
                            VStack(alignment: .leading, spacing: 2) {
                                if store.zeroPythonMode && ["audio/mp4","video/mp4"].contains(att.mimeType ?? "") {
                                    Text(msg.text ?? "加密媒体").font(.callout.weight(.medium))
                                } else {
                                    Text(att.filename ?? "加密附件").font(.callout.weight(.medium))
                                }
                                if let sz = att.sizeBytes {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(sz), countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            if store.zeroPythonMode && ["audio/mp4","video/mp4"].contains(att.mimeType ?? "") {
                                ClipMessageButton(relay:store.nativeRelay,id:msg.msgId,mime:att.mimeType)
                                    .buttonStyle(.bordered)
                            } else {
                                Button("预览") {
                                    Task {
                                        if let url = await store.downloadAttachment(msgId: msg.msgId) {
                                            previewMediaURL = url
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        if let cap = msg.caption, !cap.isEmpty {
                            Text(cap).font(.body)
                        }
                    } else {
                        if let text = msg.text, text.hasPrefix("> "), let split = text.range(of:"\n\n") {
                            Text(String(text[..<split.lowerBound].dropFirst(2)))
                                .lineLimit(3).font(.callout).foregroundStyle(.secondary)
                                .padding(.leading,9).overlay(alignment:.leading) { Capsule().fill(Color.accentColor).frame(width:3) }
                            Text(String(text[split.upperBound...])).textSelection(.enabled)
                        } else {
                            Text(msg.text ?? "").font(.body).textSelection(.enabled)
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(isOut ? AurumColors.bubbleOut(for: scheme) : AurumColors.bubbleIn(for: scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(
                            store.highContrast ? AurumColors.accent(for: scheme).opacity(0.6) : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
                .shadow(color:Color.black.opacity(scheme == .dark ? 0.16 : 0.05),radius:3,y:1)
                .contextMenu {
                    Button("引用回复") { store.replyingTo = msg }.disabled(!store.isBound || msg.recalled == true)
                    if let t = msg.text, !t.isEmpty {
                        Button("复制文本") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(t, forType: .string)
                        }
                        Button("珍藏至 Memory") {
                            Task {
                                await store.publishMemory(
                                    title: "精选聊天片段",
                                    body: t,
                                    kind: "chat_excerpt",
                                    date: Self.todayISO(),
                                    star: true
                                )
                            }
                        }
                    }
                    Button(msg.favorited == true ? "取消收藏" : "收藏") {
                        Task { await store.toggleFavoriteMessage(msg) }
                    }
                    Menu("回应") {
                        ForEach(["❤️", "✨", "👍", "🌙"], id: \.self) { em in
                            Button(em) { Task { await store.reactToMessage(msg.msgId, emoji: em) } }
                        }
                    }
                    if isOut && msg.recalled != true && msg.attachment == nil {
                        Button("编辑消息") {
                            store.editingMessage = msg
                            draftText = msg.text ?? ""
                        }
                        Button("撤回消息") {
                            Task { await store.recallMessage(msg.msgId) }
                        }
                    }
                    Divider()
                    Button("仅本地删除", role: .destructive) {
                        Task { await store.deleteLocalMessage(msg.msgId) }
                    }
                }

                HStack(spacing: 6) {
                    if msg.favorited == true {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(AurumColors.accent(for: scheme))
                    }
                    if msg.edited == true {
                        Text("已编辑").font(.caption2).foregroundStyle(.secondary)
                    }
                    if let reactions = msg.reactions, !reactions.isEmpty {
                        Text(reactions.values.joined(separator: " ")).font(.caption2)
                    }
                    Text(shortTime(msg.createdAt)).font(.caption2).foregroundStyle(.secondary)
                    if !isOut, store.zeroPythonMode, store.quietPrefs.readReceiptsEnabled, !store.readSent.contains(msg.msgId) {
                        Button("发送已读回执") { store.nativeRelay.read(msg.msgId) }.font(.caption2)
                    }
                    if isOut, let ds = msg.deliveryState {
                        Text(deliveryLabel(ds)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            if !isOut { Spacer(minLength: 80) }
        }
    }

    private func sendDraft() {
        let text = draftText
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            if await store.sendTextMessage(text), draftText == text { draftText = "" }
        }
    }

    private func pickAndSendFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "选择要端到端加密发送的文件"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.sendFileAttachment(url: url) }
        }
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                Task { @MainActor in
                    await store.sendFileAttachment(url: url)
                }
            }
            return true
        }
        return false
    }

    private func attachmentIcon(_ mime: String?) -> String {
        guard let m = mime else { return "doc" }
        if m.hasPrefix("image/") { return "photo" }
        if m.hasPrefix("video/") { return "film" }
        if m.hasPrefix("audio/") { return "waveform" }
        return "doc.fill"
    }

    private func deliveryLabel(_ raw: String) -> String {
        switch raw {
        case "local": return "仅本机"
        case "queued": return "等待发送"
        case "cancelled": return "已停止投递"
        case "sent": return "已发送"
        case "relay_accepted": return "服务器已接收"
        case "delivered": return "对方设备已收到"
        case "read": return "对方已阅读"
        default: return raw
        }
    }

    private func shortTime(_ iso: String?) -> String {
        guard let iso, iso.count >= 16 else { return "" }
        return String(iso.dropFirst(5).prefix(11)).replacingOccurrences(of: "T", with: " ")
    }

    private static func todayISO() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct NativeMediaPreviewSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(url.lastPathComponent).font(.headline)
                Spacer()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                Button("关闭") { dismiss() }
            }
            .padding()

            if let img = NSImage(contentsOf: url) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding()
            } else if ["mp4", "mov", "m4v", "m4a", "mp3", "wav"].contains(url.pathExtension.lowercased()) {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(minHeight: 320)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text").font(.system(size: 40))
                    Text("已解密到临时本地路径：\(url.path)").font(.caption).textSelection(.enabled)
                }
                .padding(32)
            }
        }
        .frame(minWidth: 560, minHeight: 420)
    }
}

// MARK: - Dual Collaboration Sheet (Notes · Calendar · Todos)

private struct CollabWorkspaceSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var section: Int = 0
    @State private var noteTitle = ""
    @State private var noteContent = ""
    @State private var eventTitle = ""
    @State private var eventDate = "2026-12-25"
    @State private var eventNotes = ""
    @State private var todoTitle = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("双人协作空间").font(.title3.weight(.semibold))
                Spacer()
                Picker("", selection: $section) {
                    Text("共同笔记").tag(0)
                    Text("共同日历").tag(1)
                    Text("共同待办").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding()

            Divider()

            if section == 0 {
                HSplitView {
                    List(store.collabNotes) { n in
                        VStack(alignment: .leading) {
                            Text(n.title).font(.headline)
                            Text(n.content).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minWidth: 200)

                    VStack(alignment: .leading, spacing: 10) {
                        TextField("笔记标题", text: $noteTitle).textFieldStyle(.roundedBorder)
                        TextEditor(text: $noteContent)
                            .font(.body)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                        HStack {
                            Spacer()
                            Button("保存共同笔记") {
                                Task {
                                    await store.saveSharedNote(title: noteTitle.isEmpty ? "共同笔记" : noteTitle, content: noteContent)
                                    noteTitle = ""
                                    noteContent = ""
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding()
                }
            } else if section == 1 {
                VStack(alignment: .leading, spacing: 10) {
                    Text("仅包含双方主动创建的共同约定，绝不读取私人系统日历。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("约定标题", text: $eventTitle)
                        TextField("日期 (YYYY-MM-DD)", text: $eventDate).frame(width: 140)
                        Button("添加") {
                            Task {
                                await store.addSharedEvent(title: eventTitle, date: eventDate, notes: eventNotes)
                                eventTitle = ""
                            }
                        }
                        .disabled(eventTitle.isEmpty)
                    }
                    List(store.collabEvents) { ev in
                        HStack {
                            Text(ev.eventDate).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(ev.title).font(.body.weight(.medium))
                        }
                    }
                }
                .padding()
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField("新增共同待办（无关系评分、无强制任务）", text: $todoTitle)
                        Button("添加") {
                            Task {
                                await store.addSharedTodo(title: todoTitle, dueDate: nil)
                                todoTitle = ""
                            }
                        }
                        .disabled(todoTitle.isEmpty)
                    }
                    List(store.collabTodos) { todo in
                        Toggle(isOn: Binding(
                            get: { todo.completed },
                            set: { _ in Task { await store.toggleSharedTodo(todo) } }
                        )) {
                            Text(todo.title).strikethrough(todo.completed)
                        }
                    }
                }
                .padding()
            }
        }
        .frame(width: 680, height: 460)
    }
}

// MARK: - Stage-1 Simulated Payment Sheet (Hard-blocked from real money)

private struct SimulatedPaymentSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var amountText = "52.00"
    @State private var blessing = "冬日安好"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(aurumText(store.language, "私人红包与共同账本（模拟测试）", "Private gift and shared ledger (simulation)"), systemImage: "gift")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("关闭") { dismiss() }
            }

            Text(store.paymentBannerText)
                .font(.caption)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))

            Form {
                TextField("模拟金额（CNY，非真实扣款）", text: $amountText)
                TextField("私人祝福语", text: $blessing)
            }
            .formStyle(.grouped)

            HStack {
                Text("模拟账本条目数：\(store.paymentEntryCount)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(aurumText(store.language, "持牌收银台", "Licensed checkout")) {
                    let v = Double(amountText) ?? 1.0
                    Task { await store.createLicensedCheckout(amountYuan: v) }
                }
                Button("发送测试模拟红包（无真实资金流动）") {
                    let v = Double(amountText) ?? 1.0
                    Task { await store.createSimulatedRedPacket(amountYuan: v, blessing: blessing) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520, height: 340)
    }
}
