import UniformTypeIdentifiers
import AURUMCore
import SwiftUI

/// OPERA professional shell — full host command surface (identity/rel/doc/task/meet/prisma/vhub/vtx/…).
struct OperaWorkspaceView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("AURUM IV")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .tracking(1.5)
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Text(aurumText(store.language, "工作空间", "Workspace"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

                List(AurumOperaTab.allCases, selection: Binding<AurumOperaTab?>(
                    get: { store.selectedOperaTab },
                    set: { if let v = $0 { store.selectedOperaTab = v } }
                )) { tab in
                    Label {
                        Text(aurumText(store.language, tab.zhTitle, tab.enTitle)).font(.body.weight(.medium))
                    } icon: {
                        Image(systemName: tab.systemImage)
                    }
                    .tag(tab)
                }
                .listStyle(.sidebar)

                Divider()
                DeskSyncButton(engine:store.operaEngine) { store.reloadOperaWorkspace() }.padding(8)
                Button(aurumText(store.language, "切换空间", "Switch space")) {
                    store.returnToModeChooser()
                }
                .buttonStyle(.borderless)
                .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 280)
        } detail: {
            switch store.selectedOperaTab {
            case .work: Desk(tab: .work).id(AurumOperaTab.work)
            case .docs: Desk(tab: .docs).id(AurumOperaTab.docs)
            case .tasks: Desk(tab: .tasks).id(AurumOperaTab.tasks)
            case .meet: OperaMeetingWorkspaceView(engine: store.operaMeetingEngine).id(AurumOperaTab.meet)
            case .me: OperaMePane()
            }
        }
        .tint(AurumColors.accent(for: scheme))
    }
}

private struct OperaWorkPane: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var draft = ""
    @State private var asLetter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("工作消息", "与工作伙伴沟通，或写一封工作信。")
            relationToolbar
            HStack {
                TextField(asLetter ? "工作书信…" : "工作消息…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                Toggle(aurumText(store.language, "书信", "Letters"), isOn: $asLetter).toggleStyle(.checkbox)
                Button(aurumText(store.language, "发送", "Send")) {
                    let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { return }
                    store.addOperaWork(body: body, kind: asLetter ? "work-letter" : "work")
                    draft = ""
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)

            List(store.operaWorks) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.kind.uppercased()).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Text(item.body)
                    Text(item.createdAt).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var relationToolbar: some View {
        HStack {
            Button(aurumText(store.language, "建立协作", "Start collaboration")) { _ = store.invokeOpera("rel establish peer-opera-counterpart") }
            Button(aurumText(store.language, "邀请", "Invite")) { _ = store.invokeOpera("rel invite") }
            Button(aurumText(store.language, "暂停", "Pause")) { _ = store.invokeOpera("rel pause") }
            Button(aurumText(store.language, "继续", "Resume")) { _ = store.invokeOpera("rel resume") }
            Button(aurumText(store.language, "结束协作", "End collaboration"), role: .destructive) { _ = store.invokeOpera("rel dissolve") }
            Text(store.operaMeta["rel_phase"] ?? "-")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }
}

private struct OperaDocsPane: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var title = ""
    @State private var bodyText = ""
    @State private var appendText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("文档", "管理文档内容和访问权限。")
            HStack {
                TextField(aurumText(store.language, "标题", "Title"), text: $title).textFieldStyle(.roundedBorder)
                TextField(aurumText(store.language, "正文", "Body"), text: $bodyText).textFieldStyle(.roundedBorder)
                Button(aurumText(store.language, "导入", "Import")) {
                    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let b = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, !b.isEmpty else { return }
                    store.addOperaDoc(title: t, body: b)
                    title = ""; bodyText = ""
                }
            }
            .padding(.horizontal)

            List(store.operaDocs) { doc in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(doc.title).font(.headline)
                        if doc.revoked {
                            Text(aurumText(store.language, "已撤销", "Revoked")).font(.caption2.monospaced()).foregroundStyle(.red)
                        }
                        Spacer()
                        Button(aurumText(store.language, "读", "Read")) { _ = store.invokeOpera("doc read \(doc.id)") }
                        Button(aurumText(store.language, "授权", "Grant")) { _ = store.invokeOpera("doc grant \(doc.id)") }
                        if !doc.revoked {
                            Button(aurumText(store.language, "撤权", "Revoke"), role: .destructive) { store.revokeOperaDoc(id: doc.id) }
                        } else {
                            Button(aurumText(store.language, "恢复", "Restore")) { _ = store.invokeOpera("doc restore \(doc.id)") }
                        }
                    }
                    Text(doc.body).font(.body)
                    HStack {
                        TextField(aurumText(store.language, "追加…", "Append…"), text: $appendText).textFieldStyle(.roundedBorder)
                        Button("Append") {
                            let a = appendText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !a.isEmpty else { return }
                            _ = store.invokeOpera("doc append \(doc.id)|\(a)")
                            appendText = ""
                        }
                    }
                }
            }
        }
    }
}

private struct OperaTasksPane: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var title = ""
    @State private var vhubTitle = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("任务", "共同跟进约定、进度与交付。")
            HStack {
                TextField(aurumText(store.language, "任务标题", "Task title"), text: $title).textFieldStyle(.roundedBorder)
                Button(aurumText(store.language, "创建", "Create")) {
                    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    store.addOperaTask(title: t)
                    title = ""
                }
            }
            .padding(.horizontal)
            HStack {
                TextField("VHub 任务", text: $vhubTitle).textFieldStyle(.roundedBorder)
                Button("VHub Create") {
                    let t = vhubTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    store.ensureOperaRelationActive()
                    _ = store.invokeOpera("vhub native-create \(t)")
                    vhubTitle = ""
                }
                Button("VHub Attest") { _ = store.invokeOpera("vhub attest") }
            }
            .padding(.horizontal)

            List(store.operaTasks) { task in
                HStack {
                    VStack(alignment: .leading) {
                        Text(task.title)
                        Text(task.status).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(aurumText(store.language, "接受", "Accept")) { store.setOperaTaskStatus(id: task.id, status: "accepted") }
                    Button(aurumText(store.language, "运行", "Run")) { store.setOperaTaskStatus(id: task.id, status: "running") }
                    Button(aurumText(store.language, "交付", "Deliver")) { store.setOperaTaskStatus(id: task.id, status: "delivered") }
                    Button(aurumText(store.language, "确认", "Confirm")) { store.setOperaTaskStatus(id: task.id, status: "confirmed") }
                    Button("VHub Assign") { _ = store.invokeOpera("vhub assign \(task.id) counterpart") }
                    Button(aurumText(store.language, "提交结果", "Submit result")) { _ = store.invokeOpera("vhub result \(task.id) done") }
                }
            }
        }
    }
}

private struct OperaMeetPane: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var meetingId = ""
    @State private var vtxAmount = "1"
    @State private var contractBody = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header("会议与约定", "结算功能仅供模拟，不涉及真实资金。")
                GroupBox(aurumText(store.language, "会议", "Meet")) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(aurumText(store.language, "会议 ID / 邀请名", "Meeting ID / invite"), text: $meetingId)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button(aurumText(store.language, "邀请", "Invite")) {
                                store.ensureOperaRelationActive()
                                let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                                _ = store.invokeOpera(id.isEmpty ? "meet invite" : "meet invite \(id)")
                            }
                            Button(aurumText(store.language, "加入", "Join")) {
                                store.ensureOperaRelationActive()
                                let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                                _ = store.invokeOpera(id.isEmpty ? "meet join" : "meet join \(id)")
                            }
                            Button(aurumText(store.language, "离开", "Leave")) { _ = store.invokeOpera("meet leave") }
                            Button(aurumText(store.language, "检查参会资格", "Check eligibility")) { _ = store.invokeOpera("meet congress-check") }
                        }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

                GroupBox("模拟结算 · 不涉及真实资金") {
                    HStack {
                        TextField("额度", text: $vtxAmount).frame(width: 80).textFieldStyle(.roundedBorder)
                        Button("模拟预留") {
                            store.ensureOperaRelationActive()
                            _ = store.invokeOpera("vtx reserve \(vtxAmount)")
                        }
                        Button("模拟执行") { _ = store.invokeOpera("vtx execute") }
                        Button("模拟结算") { _ = store.invokeOpera("vtx settle") }
                        Button("查看流程") { _ = store.invokeOpera("vtx lifecycle") }
                        Button("检查会话限制") { _ = store.invokeOpera("vtx probe-chat") }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

                GroupBox(aurumText(store.language, "约定", "Agreements")) {
                    HStack {
                        TextField(aurumText(store.language, "合同草案", "Contract draft"), text: $contractBody).textFieldStyle(.roundedBorder)
                        Button(aurumText(store.language, "创建草案", "Create draft")) {
                            store.ensureOperaRelationActive()
                            _ = store.invokeOpera("contract draft \(contractBody)")
                        }
                        Button("模拟签署") { _ = store.invokeOpera("contract sign") }
                        Button("标记") { _ = store.invokeOpera("contract mark marked") }
                        Button("关联结算") { _ = store.invokeOpera("contract bind-settle") }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

            }
        }
    }
}

private struct OperaMePane: View {
    @EnvironmentObject private var store: AurumAppStore

    var body: some View {
        Form {
            Section(aurumText(store.language, "工作空间", "Workspace")) {
                Text(aurumText(store.language, "工作资料与私人资料分开保存。", "Work data is stored separately from private data."))
            }
            #if DEBUG
            Section {
                DisclosureGroup("高级诊断与工具") {
                HStack {
                    Button("Prisma backend=host") { _ = store.invokeOpera("prisma backend host") }
                    Button("Attest") { _ = store.invokeOpera("prisma attest") }
                    Button("Verify") { _ = store.invokeOpera("prisma verify") }
                    Button("Persona-file-meet") { _ = store.invokeOpera("prisma persona-file-meet run") }
                    Text("prisma=\(store.operaMeta["prisma"] ?? "0") · \(store.operaMeta["prisma_backend"] ?? "-")")
                        .font(.caption.monospaced())
                }
                .padding(.horizontal)
                    LabeledContent("模式", value: "OPERA")
                    LabeledContent("保险库", value: store.dataDirectory.path)
                    LabeledContent("核心后端", value: store.activeCoreBackend)
                    LabeledContent("Surface", value: store.operaSurfaceLine)
                    LabeledContent("格式", value: store.operaMeta["format"] ?? "aurum-opera-doc-v1")
                    LabeledContent("Prisma", value: "\(store.operaMeta["prisma"] ?? "0") / \(store.operaMeta["prisma_backend"] ?? "-")")
                    LabeledContent("Rel", value: store.operaMeta["rel_phase"] ?? "-")
                    LabeledContent(aurumText(store.language, "会议", "Meet"), value: store.operaMeta["meet"] ?? "-")
                    LabeledContent("模拟金额", value: store.operaMeta["vtx"] ?? "-")
                    LabeledContent("VHub", value: store.operaMeta["vhub"] ?? "0")
                    Button("identity") { _ = store.invokeOpera("identity") }
                    Button("devices") { _ = store.invokeOpera("devices") }
                    Button("sessions") { _ = store.invokeOpera("sessions") }
                    Button("perms") { _ = store.invokeOpera("perms") }
                    Button("eco discover") { _ = store.invokeOpera("eco discover") }
                    GroupBox("联邦 RSFA（主机面）") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(store.operaEngine?.state.fedStatus ?? "FED idle")
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                            HStack {
                                Button(aurumText(store.language, "建立协作", "Start collaboration")) { _ = store.invokeOpera("fed establish") }
                                Button("Treaty propose") { _ = store.invokeOpera("fed treaty propose") }
                                Button("Treaty confirm") { _ = store.invokeOpera("fed treaty confirm") }
                            }
                            HStack {
                                Button("Enqueue") { _ = store.invokeOpera("fed enqueue host-offline-blob") }
                                Button("Queue") { _ = store.invokeOpera("fed queue") }
                                Button("Drain") { _ = store.invokeOpera("fed drain") }
                                Button("Bridge-probe") { _ = store.invokeOpera("fed bridge-probe") }
                            }
                            Text(aurumText(
                                store.language,
                                "本机运行 · 未接入系统内核 · 禁止公开域与机器人 · 远程桥不宣称常开",
                                "On this Mac · system kernel not attached · no public domain or bots · remote bridge is not always on"
                            ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    GroupBox("Chapter 31 · Bridge") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Button("chapter31 status") { _ = store.invokeOpera("chapter31 status") }
                                Button("bridge exec-status") { _ = store.invokeOpera("bridge exec-status") }
                            }
                            Text(aurumText(store.language, "本机探测只验证 AURUM 服务响应，远程执行需另行验证。", "This probe checks the local AURUM service only. Verify remote execution separately."))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("export archive") { _ = store.invokeOpera("export archive") }
                    Button("probe-cross") {
                        let r = store.probeCrossModeIsolation()
                        store.showBannerInternal(r.ok ? "空间隔离检查通过" : "隔离检查异常，请暂停使用。")
                    }
                    Text(store.operaLastInvoke.isEmpty ? "—" : store.operaLastInvoke)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            #endif
            MerchantPlanView(language: store.language)
            Section(aurumText(store.language, "设置", "Settings")) {
                Picker("Language", selection: Binding(
                    get: { store.language },
                    set: { store.setLanguage($0) }
                )) {
                    ForEach(AurumLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                Picker(aurumText(store.language, "外观主题", "Appearance"), selection: Binding(
                    get: { store.appearanceMode },
                    set: { mode in
                        store.appearanceMode = mode
                        Task { await store.updatePrefs(mode: mode.rawValue) }
                    }
                )) {
                    ForEach(AurumAppearanceMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                Toggle(aurumText(store.language, "高对比度无障碍模式", "High contrast"), isOn: Binding(
                    get: { store.highContrast },
                    set: { v in
                        store.highContrast = v
                        Task { await store.updatePrefs(highContrast: v) }
                    }
                ))
                Toggle(aurumText(store.language, "静谧免打扰模式", "Quiet mode"), isOn: Binding(
                    get: { store.quietPrefs.quietMode },
                    set: { v in Task { await store.updatePrefs(quietMode: v) } }
                ))
                QuietHoursControls()
                Toggle(aurumText(store.language, "启用触控 ID / 系统密码应用锁（启动、失焦或系统空闲 5 分钟后锁定）", "Enable Touch ID / system password lock (locks on launch, blur, or 5 min idle)"), isOn: Binding(
                    get: { store.biometricLockEnabled },
                    set: { store.setBiometricLockEnabled($0) }
                ))
                HStack {
                    Text(aurumText(store.language, "立即锁定", "Lock now"))
                    Spacer()
                    Button(aurumText(store.language, "锁定应用 (⌘L)", "Lock app (⌘L)")) {
                        store.lockApp()
                    }
                }
                Toggle(aurumText(store.language, "记住上次模式", "Remember last mode"), isOn: Binding(
                    get: { store.rememberProductMode },
                    set: {
                        store.rememberProductMode = $0
                        store.persistProductModePrefs()
                    }
                ))
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private func header(_ title: String, _ subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.title2.weight(.semibold))
        Text(subtitle).font(.caption).foregroundStyle(.secondary)
    }
    .padding([.horizontal, .top])
}

private struct DeskItem: Identifiable {
    var id: String
    var title: String
    var body: String
    var status = "open"
    var attachment: OperaEngine.Attachment? = nil
    var local: Bool { id.hasPrefix("local-") }
}

private struct Desk: View {
    @EnvironmentObject var store: AurumAppStore
    let tab: AurumOperaTab
    @State private var query = ""
    @State private var editing: DeskItem?
    @State private var deleting: DeskItem?
    @State private var failed = false
    @State private var showDone = true

    private var label: String {
        switch tab {
        case .work: return "工作笔记"
        case .tasks: return "任务"
        case .docs: return "文档"
        default: return "会议纪要"
        }
    }
    private var items: [DeskItem] {
        switch tab {
        case .docs:
            return store.operaDocs.filter { !$0.revoked }.map { DeskItem(id:$0.id,title:$0.title,body:$0.body,attachment:store.operaEngine?.state.deskFiles[$0.id]) }
        case .tasks:
            return store.operaTasks.map { DeskItem(id:$0.id,title:$0.title,body:"",status:$0.status) }
        default:
            let kinds = tab == .meet ? ["minutes"] : ["note","work","work-letter"]
            return store.operaWorks.filter { kinds.contains($0.kind) }.map {
                DeskItem(id:$0.id,title:"",body:$0.body)
            }
        }
    }
    private var results: [DeskItem] {
        items.filter { (showDone || $0.status != "confirmed") &&
            (query.isEmpty || ($0.title + " " + $0.body).localizedCaseInsensitiveContains(query)) }
    }
    private func save(_ item: DeskItem, remove: Bool = false) throws {
        guard let engine = store.operaEngine else { throw CocoaError(.fileWriteUnknown) }
        try engine.saveLocal(tab, id:item.id.isEmpty ? nil : item.id, title:item.title, body:item.body,
                             status:item.status, remove:remove, attachment:item.attachment, replaceFile:true)
        store.reloadOperaWorkspace()
    }
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(label).font(.system(.title,design:.serif).bold())
                Spacer()
                Button { editing = DeskItem(id:"",title:"",body:"") } label: {
                    Label("新建",systemImage:"plus")
                }.buttonStyle(AurumPrimary()).accessibilityIdentifier("desk.new")
            }
            TextField("搜索"+label,text:$query).textFieldStyle(.roundedBorder)
            if tab == .tasks { Toggle("显示已完成",isOn:$showDone) }
            if results.isEmpty {
                Spacer()
                VStack(spacing:12) {
                    Image(systemName:tab.systemImage).font(.largeTitle)
                    Text(items.isEmpty ? "还没有"+label : "没有匹配的内容").font(.headline)
                    Text(items.isEmpty ? "点「新建」开始，内容保存在本机。" : "试试其他关键词或筛选条件。").font(.callout)
                }.frame(maxWidth:.infinity).foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing:12) {
                        ForEach(results) { item in
                            row(item)
                        }
                    }
                }
            }
        }.padding(22)
        .sheet(item:$editing) { item in
            DeskEditor(tab:tab,label:label,item:item) { value in
                try save(value)
                query = ""
                if value.status == "confirmed" { showDone = true }
            }
        }
        .confirmationDialog("删除这条本机记录？",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting=nil}}),titleVisibility:.visible,presenting:deleting) { item in
            Button("删除",role:.destructive) { do { try save(item,remove:true) } catch { failed=true } }
        }
        .alert("未能保存更改，请检查可用空间后重试",isPresented:$failed) { Button(aurumText(store.language, "好", "OK")) {} }
    }
    private func row(_ item:DeskItem) -> some View {
        HStack(alignment:.top,spacing:12) {
            if tab == .tasks {
                Button {
                    var changed = item
                    changed.status = item.status == "confirmed" ? "open" : "confirmed"
                    do { try save(changed) } catch { failed = true }
                } label: {
                    Image(systemName:item.status == "confirmed" ? "checkmark.circle.fill" : "circle").font(.title2)
                }.disabled(!item.local).accessibilityLabel(item.status == "confirmed" ? "重新打开" : "完成任务")
            }
            Button { editing = item } label: {
                VStack(alignment:.leading,spacing:6) {
                    if !item.title.isEmpty { Text(item.title).font(.headline).strikethrough(item.status == "confirmed") }
                    if !item.body.isEmpty { Text(item.body).lineLimit(4) }
                    if let file = item.attachment { Label(file.name,systemImage:"paperclip").font(.caption) }
                    if item.status == "running" { Text("进行中").font(.caption).foregroundStyle(.secondary) }
                    if !item.local { Text("协作记录 · 只读").font(.caption).foregroundStyle(.secondary) }
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if item.local {
                Menu {
                    Button("编辑") { editing = item }
                    Button("删除",role:.destructive) { deleting = item }
                } label: { Image(systemName:"ellipsis.circle") }.fixedSize()
            }
        }.padding(16).background(.quaternary.opacity(0.45),in:RoundedRectangle(cornerRadius:14))
    }
}

private struct DeskEditor: View {
    let tab:AurumOperaTab
    let label:String
    @State var item:DeskItem
    let commit:(DeskItem)throws->Void
    @Environment(\.dismiss) private var dismiss
    @State private var saveFailed = false
    @State private var discard = false
    @State private var importing = false
    @State private var exporting = false
    @State private var attachmentError = false
    private var editable:Bool { item.local || item.id.isEmpty }
    private var valid:Bool {
        ((tab != .docs && tab != .tasks) || !item.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
        && (tab == .tasks || !item.body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Button(editable ? "取消" : "关闭") { if editable { discard = true } else { dismiss() } }
                Spacer()
                Text(label).font(.headline)
                Spacer()
                if editable {
                    Button("保存") {
                        do { try commit(item); dismiss() } catch { saveFailed = true }
                    }.keyboardShortcut(.defaultAction).disabled(!valid).accessibilityIdentifier("desk.save")
                }
            }
            if editable {
                if tab == .docs || tab == .tasks {
                    TextField(aurumText(AurumAppStore.shared.language, "标题", "Title"),text:$item.title).textFieldStyle(.roundedBorder).accessibilityIdentifier("desk.title")
                }
                if tab == .tasks {
                    Picker("状态",selection:$item.status) {
                        Text("待办").tag("open")
                        Text("进行中").tag("running")
                        Text("已完成").tag("confirmed")
                    }.pickerStyle(.segmented)
                } else {
                    Text(tab == .meet ? "议题、决定和下一步" : "正文").foregroundStyle(.secondary)
                    TextEditor(text:$item.body).font(.body).frame(minHeight:145)
                        .accessibilityIdentifier("desk.body")
                        .overlay(RoundedRectangle(cornerRadius:6).stroke(.secondary.opacity(0.4)))
                }
            } else {
                ScrollView { Text(item.title + "\n" + item.body).textSelection(.enabled) }
            }
            if tab == .docs {
                if let file = item.attachment {
                    Label(file.name,systemImage:"paperclip").lineLimit(1)
                    HStack {
                        Button("另存附件") { exporting = true }
                        if editable { Button("移除附件",role:.destructive) { item.attachment = nil } }
                    }
                } else if editable {
                    Button("添加附件（最多 4 MiB）") { importing = true }
                }
                if attachmentError { Text("请检查文件权限、名称和大小后重试。").foregroundStyle(.orange) }
            }
            if saveFailed { Text("未能保存，输入已保留。请检查可用空间及附件总量（最多 8 MiB）。").foregroundStyle(.orange) }
        }.padding(24).interactiveDismissDisabled(editable)
        #if os(macOS)
        .frame(minWidth:480,minHeight:220)
        #endif
        .fileImporter(isPresented:$importing,allowedContentTypes:[.data]) { selection in
            guard let url = try? selection.get() else {return}
            do {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let file = try FileHandle(forReadingFrom:url)
                defer { try? file.close() }
                let contents = try file.read(upToCount:4*1024*1024+1) ?? Data()
                item.attachment = try OperaEngine.Attachment(name:url.lastPathComponent,data:contents)
                attachmentError = false
            } catch { attachmentError = true }
        }
        .fileExporter(isPresented:$exporting,document:item.attachment.map { DeskFile(bytes:$0.data) },
            contentType:.data,defaultFilename:item.attachment?.name ?? "附件") { result in
                if case .failure = result {attachmentError = true}
        }
        .confirmationDialog("放弃本次编辑？",isPresented:$discard,titleVisibility:.visible) {
            Button("放弃更改",role:.destructive) { dismiss() }
        }
    }
}

private struct DeskFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data
    init(bytes:Data) {self.bytes = bytes}
    init(configuration:ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }
    func fileWrapper(configuration:WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents:bytes) }
}
