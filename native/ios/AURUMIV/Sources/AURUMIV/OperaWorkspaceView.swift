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
        .tint(AurumTheme.gold)
        .background(AurumTheme.obsidian.ignoresSafeArea())
    }

    @ViewBuilder
    private func operaPane(_ tab: AurumOperaTab) -> some View {
        switch tab {
        case .work: OperaWorkPane()
        case .docs: OperaDocsPane()
        case .tasks: OperaTasksPane()
        case .meet: OperaMeetPane()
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
            header("Work · 工作消息", "opera work / work-letter · 全关系生命周期")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("Establish") { _ = store.invokeOpera("rel establish peer-opera-counterpart") }
                    Button("Invite") { _ = store.invokeOpera("rel invite") }
                    Button("Pause") { _ = store.invokeOpera("rel pause") }
                    Button("Resume") { _ = store.invokeOpera("rel resume") }
                    Button("Dissolve", role: .destructive) { _ = store.invokeOpera("rel dissolve") }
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
            if !store.operaLastInvoke.isEmpty {
                Text(store.operaLastInvoke).font(.caption2.monospaced()).foregroundStyle(.secondary)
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
            header("Docs · 文档", "import/grant/revoke/restore + Prisma attest")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("backend=host") { _ = store.invokeOpera("prisma backend host") }
                    Button("Attest") { _ = store.invokeOpera("prisma attest") }
                    Button("Persona-meet") { _ = store.invokeOpera("prisma persona-file-meet run") }
                }
            }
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
                        if doc.revoked { Text("REVOKED").font(.caption2.monospaced()).foregroundStyle(.red) }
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
            header("Tasks / VHub", "全生命周期 · VHub create/assign/result")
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
                    Button("VHub Result") { _ = store.invokeOpera("vhub result \(task.id) done") }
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
                header("Meet / VTX / Contract", "全生命周期 · 诚实 runtime")
                TextField("会议 ID", text: $meetingId).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Invite") {
                        store.ensureOperaRelationActive()
                        let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                        _ = store.invokeOpera(id.isEmpty ? "meet invite" : "meet invite \(id)")
                    }
                    Button("Join") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("meet join")
                    }
                    Button("Leave") { _ = store.invokeOpera("meet leave") }
                    Button("Congress") { _ = store.invokeOpera("meet congress-check") }
                }
                HStack {
                    TextField("VTX", text: $vtxAmount).frame(width: 64).textFieldStyle(.roundedBorder)
                    Button("Reserve") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("vtx reserve \(vtxAmount)")
                    }
                    Button("Execute") { _ = store.invokeOpera("vtx execute") }
                    Button("Settle") { _ = store.invokeOpera("vtx settle") }
                }
                HStack {
                    Button("Contract draft") {
                        store.ensureOperaRelationActive()
                        _ = store.invokeOpera("contract draft NDA")
                    }
                    Button("Sign") { _ = store.invokeOpera("contract sign") }
                    Button("Bind-settle") { _ = store.invokeOpera("contract bind-settle") }
                }
                Text(store.operaLastInvoke.isEmpty ? "—" : store.operaLastInvoke)
                    .font(.caption.monospaced())
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AurumTheme.ink, in: RoundedRectangle(cornerRadius: 8))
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
            Section("OPERA 身份与隔离") {
                LabeledContent("模式", value: "OPERA")
                LabeledContent("Surface", value: store.operaSurfaceLine)
                LabeledContent("Prisma", value: "\(store.operaMeta["prisma"] ?? "0") / \(store.operaMeta["prisma_backend"] ?? "-")")
                LabeledContent("Rel", value: store.operaMeta["rel_phase"] ?? "-")
                LabeledContent("Meet", value: store.operaMeta["meet"] ?? "-")
                LabeledContent("VTX", value: store.operaMeta["vtx"] ?? "-")
                LabeledContent("VHub", value: store.operaMeta["vhub"] ?? "0")
                LabeledContent("production_clearance", value: "false")
                LabeledContent("live_market", value: "0")
            }
            Section("全功能探测") {
                Button("identity") { _ = store.invokeOpera("identity") }
                Button("eco discover") { _ = store.invokeOpera("eco discover") }
                Text("本机探测只验证 AURUM 服务响应，远程执行需另行验证。").font(.caption).foregroundStyle(.secondary)
                Button("fed bridge-probe") { _ = store.invokeOpera("fed bridge-probe") }
                Button("chapter31 status") { _ = store.invokeOpera("chapter31 status") }
                Button("bridge exec-status") { _ = store.invokeOpera("bridge exec-status") }
                Button("export archive") { _ = store.invokeOpera("export archive") }
                Button("返回模式选择") { store.returnToModeChooser() }
                    .foregroundStyle(AurumTheme.gold)
            }
            Section("最近回执") {
                Text(store.operaLastInvoke.isEmpty ? "—" : store.operaLastInvoke)
                    .font(.caption.monospaced())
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
