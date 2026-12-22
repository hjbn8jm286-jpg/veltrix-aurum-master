import UniformTypeIdentifiers
import SwiftUI

/// OPERA five-tab shell — full command surface parity with Mac `OperaWorkspaceView`.
struct OperaWorkspaceView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        TabView(selection: $store.selectedOperaTab) {
            ForEach(AurumOperaTab.allCases) { tab in
                NavigationStack {
                    operaPane(tab)
                        .navigationTitle("\(tab.enTitle) · \(tab.zhTitle)")
                        .navigationBarTitleDisplayMode(.inline)
                }
                .tabItem {
                    Label(tab.zhTitle, systemImage: tab.systemImage)
                }
                .tag(tab)
            }
        }
        .safeAreaInset(edge:.top) { DeskSyncButton(engine:store.operaEngine) { store.reloadOperaWorkspace() }.padding(8) }
        .tint(AurumTheme.gold)
        .background(AurumTheme.obsidian.ignoresSafeArea())
    }

    @ViewBuilder
    private func operaPane(_ tab: AurumOperaTab) -> some View {
        switch tab {
        case .work: Desk(tab: .work).id(AurumOperaTab.work)
        case .docs: Desk(tab: .docs).id(AurumOperaTab.docs)
        case .tasks: Desk(tab: .tasks).id(AurumOperaTab.tasks)
        case .meet: Desk(tab: .meet).id(AurumOperaTab.meet)
        case .me: OperaMePane()
        }
    }
}

private struct OperaWorkPane: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = ""
    @State private var asLetter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("工作消息", "与工作伙伴沟通，或写一封工作信。")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("建立协作") { _ = store.invokeOpera("rel establish peer-opera-counterpart") }
                    Button("邀请") { _ = store.invokeOpera("rel invite") }
                    Button("暂停") { _ = store.invokeOpera("rel pause") }
                    Button("继续") { _ = store.invokeOpera("rel resume") }
                    Button("结束协作", role: .destructive) { _ = store.invokeOpera("rel dissolve") }
                }
            }
            HStack {
                TextField(asLetter ? "工作书信…" : "工作消息…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                Toggle("书信", isOn: $asLetter)
                Button("发送") {
                    let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { return }
                    store.addOperaWork(body: body, kind: asLetter ? "work-letter" : "work")
                    draft = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
            }

            List(store.operaWorks) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.kind.uppercased()).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Text(item.body)
                }
                .listRowBackground(AurumTheme.ink)
            }
            .scrollContentBackground(.hidden)
        }
        .padding()
        .background(AurumTheme.obsidian.ignoresSafeArea())
        .foregroundStyle(AurumTheme.ivory)
    }
}

private struct OperaDocsPane: View {
    @EnvironmentObject private var store: AppStore
    @State private var title = ""
    @State private var bodyText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("文档", "管理文档内容和访问权限。")
            HStack {
                TextField("标题", text: $title).textFieldStyle(.roundedBorder)
                TextField("正文", text: $bodyText).textFieldStyle(.roundedBorder)
                Button("导入") {
                    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let b = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, !b.isEmpty else { return }
                    store.addOperaDoc(title: t, body: b)
                    title = ""; bodyText = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
            }
            List(store.operaDocs) { doc in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(doc.title).font(.headline)
                        if doc.revoked { Text("已撤销").font(.caption2.monospaced()).foregroundStyle(.red) }
                        Spacer()
                        Button("授权") { _ = store.invokeOpera("doc grant \(doc.id)") }
                        if !doc.revoked {
                            Button("撤权", role: .destructive) { store.revokeOperaDoc(id: doc.id) }
                        } else {
                            Button("恢复") { _ = store.invokeOpera("doc restore \(doc.id)") }
                        }
                    }
                    Text(doc.body)
                }
                .listRowBackground(AurumTheme.ink)
            }
            .scrollContentBackground(.hidden)
        }
        .padding()
        .background(AurumTheme.obsidian.ignoresSafeArea())
        .foregroundStyle(AurumTheme.ivory)
    }
}

private struct OperaTasksPane: View {
    @EnvironmentObject private var store: AppStore
    @State private var title = ""
    @State private var vhubTitle = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("任务", "共同跟进约定、进度与交付。")
            HStack {
                TextField("任务标题", text: $title).textFieldStyle(.roundedBorder)
                Button("创建") {
                    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    store.addOperaTask(title: t)
                    title = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
            }
            HStack {
                TextField("VHub 任务", text: $vhubTitle).textFieldStyle(.roundedBorder)
                Button("VHub Create") {
                    let t = vhubTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    store.ensureOperaRelationActive()
                    _ = store.invokeOpera("vhub native-create \(t)")
                    vhubTitle = ""
                }
            }
            List(store.operaTasks) { task in
                HStack {
                    VStack(alignment: .leading) {
                        Text(task.title)
                        Text(task.status).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("接受") { store.setOperaTaskStatus(id: task.id, status: "accepted") }
                    Button("交付") { store.setOperaTaskStatus(id: task.id, status: "delivered") }
                    Button("确认") { store.setOperaTaskStatus(id: task.id, status: "confirmed") }
                    Button("提交结果") { _ = store.invokeOpera("vhub result \(task.id) done") }
                }
                .listRowBackground(AurumTheme.ink)
            }
            .scrollContentBackground(.hidden)
        }
        .padding()
        .background(AurumTheme.obsidian.ignoresSafeArea())
        .foregroundStyle(AurumTheme.ivory)
    }
}

private struct OperaMeetPane: View {
    @EnvironmentObject private var store: AppStore
    @State private var meetingId = ""
    @State private var vtxAmount = "1"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header("会议与约定", "结算功能仅供模拟，不涉及真实资金。")
                TextField("会议 ID", text: $meetingId).textFieldStyle(.roundedBorder)
                HStack {
                    Button("邀请") {
                        store.ensureOperaRelationActive()
                        let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                        _ = store.invokeOpera(id.isEmpty ? "meet invite" : "meet invite \(id)")
                    }
                    Button("加入") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("meet join")
                    }
                    Button("离开") { _ = store.invokeOpera("meet leave") }
                    Button("检查参会资格") { _ = store.invokeOpera("meet congress-check") }
                }
                HStack {
                    TextField("模拟金额", text: $vtxAmount).frame(width: 64).textFieldStyle(.roundedBorder)
                    Button("模拟预留") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("vtx reserve \(vtxAmount)")
                    }
                    Button("模拟执行") { _ = store.invokeOpera("vtx execute") }
                    Button("模拟结算") { _ = store.invokeOpera("vtx settle") }
                }
                HStack {
                    Button("创建草案") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("contract draft NDA")
                    }
                    Button("模拟签署") { _ = store.invokeOpera("contract sign") }
                    Button("关联结算") { _ = store.invokeOpera("contract bind-settle") }
                }
            }
            .padding()
        }
        .background(AurumTheme.obsidian.ignoresSafeArea())
        .foregroundStyle(AurumTheme.ivory)
    }
}

private struct OperaMePane: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        List {
            Section("工作空间") {
                Text("内部测试版。工作资料与私人资料分开保存。")
                Button("切换空间") { store.returnToModeChooser() }
            }
            Section {
                DisclosureGroup("高级诊断与工具") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Button("backend=host") { _ = store.invokeOpera("prisma backend host") }
                        Button("Attest") { _ = store.invokeOpera("prisma attest") }
                        Button("Persona-meet") { _ = store.invokeOpera("prisma persona-file-meet run") }
                    }
                }
                    LabeledContent("模式", value: "OPERA")
                    LabeledContent("Surface", value: store.operaSurfaceLine)
                    LabeledContent("Prisma", value: "\(store.operaMeta["prisma"] ?? "0") / \(store.operaMeta["prisma_backend"] ?? "-")")
                    LabeledContent("Rel", value: store.operaMeta["rel_phase"] ?? "-")
                    LabeledContent("会议", value: store.operaMeta["meet"] ?? "-")
                    LabeledContent("模拟金额", value: store.operaMeta["vtx"] ?? "-")
                    LabeledContent("VHub", value: store.operaMeta["vhub"] ?? "0")
                    Button("identity") { _ = store.invokeOpera("identity") }
                    Button("eco discover") { _ = store.invokeOpera("eco discover") }
                    Text("本机探测只验证 AURUM 服务响应，远程执行需另行验证。").font(.caption).foregroundStyle(.secondary)
                    Button("fed bridge-probe") { _ = store.invokeOpera("fed bridge-probe") }
                    Button("chapter31 status") { _ = store.invokeOpera("chapter31 status") }
                    Button("bridge exec-status") { _ = store.invokeOpera("bridge exec-status") }
                    Button("export archive") { _ = store.invokeOpera("export archive") }
                    Text(store.operaLastInvoke.isEmpty ? "—" : store.operaLastInvoke)
                        .font(.caption.monospaced())
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian.ignoresSafeArea())
        .foregroundStyle(AurumTheme.ivory)
    }
}

private func header(_ title: String, _ subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.title2.weight(.semibold)).foregroundStyle(AurumTheme.gold)
        Text(subtitle).font(.caption).foregroundStyle(AurumTheme.ivory.opacity(0.65))
    }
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
    @EnvironmentObject var store: AppStore
    let tab: AurumOperaTab
    @State private var query = ""
    @State private var editing: DeskItem?
    @State private var deleting: DeskItem?
    @State private var failed = false
    @State private var showDone = true
    @State private var tools = false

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
            Divider()
            HStack {
                Text("本机资料").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("协作工具（模拟）") { tools = true }.font(.caption)
            }
        }.padding(22)
        .sheet(item:$editing) { item in
            DeskEditor(tab:tab,label:label,item:item) { value in
                try save(value)
                query = ""
                if value.status == "confirmed" { showDone = true }
            }
        }
        .sheet(isPresented:$tools) {
            VStack {
                HStack { Text("协作模拟 · 不会发送给他人"); Spacer(); Button("关闭") { tools=false } }.padding()
                switch tab {
                case .work: OperaWorkPane()
                case .tasks: OperaTasksPane()
                case .docs: OperaDocsPane()
                default: OperaMeetPane()
                }
            }
            #if os(macOS)
            .frame(minWidth:820,minHeight:580)
            #endif
        }
        .confirmationDialog("删除这条本机记录？",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting=nil}}),titleVisibility:.visible,presenting:deleting) { item in
            Button("删除",role:.destructive) { do { try save(item,remove:true) } catch { failed=true } }
        }
        .alert("未能保存更改，请检查可用空间后重试",isPresented:$failed) { Button("好") {} }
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
                    TextField("标题",text:$item.title).textFieldStyle(.roundedBorder).accessibilityIdentifier("desk.title")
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
