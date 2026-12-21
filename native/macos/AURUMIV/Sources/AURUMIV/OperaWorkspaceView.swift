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
                    Text("AURUM · OPERA")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .tracking(1.5)
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Text("专业双边加密工作空间 · 全功能表面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(store.operaSurfaceLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

                List(AurumOperaTab.allCases, selection: Binding<AurumOperaTab?>(
                    get: { store.selectedOperaTab },
                    set: { if let v = $0 { store.selectedOperaTab = v } }
                )) { tab in
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tab.enTitle).font(.body.weight(.medium))
                            Text(tab.zhTitle).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: tab.systemImage)
                    }
                    .tag(tab)
                }
                .listStyle(.sidebar)

                Divider()
                Button("返回模式选择") {
                    store.returnToModeChooser()
                }
                .buttonStyle(.borderless)
                .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 280)
        } detail: {
            switch store.selectedOperaTab {
            case .work: OperaWorkPane()
            case .docs: OperaDocsPane()
            case .tasks: OperaTasksPane()
            case .meet: OperaMeetPane()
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
            header("Work · 工作消息", "opera work / work-letter · 需 Active 双边关系（自动 establish）")
            relationToolbar
            HStack {
                TextField(asLetter ? "工作书信…" : "工作消息…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                Toggle("书信", isOn: $asLetter).toggleStyle(.checkbox)
                Button("发送") {
                    let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { return }
                    store.addOperaWork(body: body, kind: asLetter ? "work-letter" : "work")
                    draft = ""
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)
            if !store.operaLastInvoke.isEmpty {
                Text(store.operaLastInvoke)
                    .font(.caption2.monospaced())
                    .padding(.horizontal)
            }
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
            Button("Establish") { _ = store.invokeOpera("rel establish peer-opera-counterpart") }
            Button("Invite") { _ = store.invokeOpera("rel invite") }
            Button("Pause") { _ = store.invokeOpera("rel pause") }
            Button("Resume") { _ = store.invokeOpera("rel resume") }
            Button("Dissolve", role: .destructive) { _ = store.invokeOpera("rel dissolve") }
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
            header("Docs · 文档", "import/read/append/grant/revoke/restore + Prisma HOST_BRIDGE")
            HStack {
                Button("Prisma backend=host") { _ = store.invokeOpera("prisma backend host") }
                Button("Attest") { _ = store.invokeOpera("prisma attest") }
                Button("Verify") { _ = store.invokeOpera("prisma verify") }
                Button("Persona-file-meet") { _ = store.invokeOpera("prisma persona-file-meet run") }
                Text("prisma=\(store.operaMeta["prisma"] ?? "0") · \(store.operaMeta["prisma_backend"] ?? "-")")
                    .font(.caption.monospaced())
            }
            .padding(.horizontal)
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
            }
            .padding(.horizontal)
            if !store.operaLastInvoke.isEmpty {
                Text(store.operaLastInvoke).font(.caption2.monospaced()).padding(.horizontal)
            }
            List(store.operaDocs) { doc in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(doc.title).font(.headline)
                        if doc.revoked {
                            Text("REVOKED").font(.caption2.monospaced()).foregroundStyle(.red)
                        }
                        Spacer()
                        Button("读") { _ = store.invokeOpera("doc read \(doc.id)") }
                        Button("授权") { _ = store.invokeOpera("doc grant \(doc.id)") }
                        if !doc.revoked {
                            Button("撤权", role: .destructive) { store.revokeOperaDoc(id: doc.id) }
                        } else {
                            Button("恢复") { _ = store.invokeOpera("doc restore \(doc.id)") }
                        }
                    }
                    Text(doc.body).font(.body)
                    HStack {
                        TextField("追加…", text: $appendText).textFieldStyle(.roundedBorder)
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
            header("Tasks · 任务 / VHub", "create→accept→confirm→deliver→run · VHub create/assign/result")
            HStack {
                TextField("任务标题", text: $title).textFieldStyle(.roundedBorder)
                Button("创建") {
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
            if !store.operaLastInvoke.isEmpty {
                Text(store.operaLastInvoke).font(.caption2.monospaced()).padding(.horizontal)
            }
            List(store.operaTasks) { task in
                HStack {
                    VStack(alignment: .leading) {
                        Text(task.title)
                        Text(task.status).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("接受") { store.setOperaTaskStatus(id: task.id, status: "accepted") }
                    Button("运行") { store.setOperaTaskStatus(id: task.id, status: "running") }
                    Button("交付") { store.setOperaTaskStatus(id: task.id, status: "delivered") }
                    Button("确认") { store.setOperaTaskStatus(id: task.id, status: "confirmed") }
                    Button("VHub Assign") { _ = store.invokeOpera("vhub assign \(task.id) counterpart") }
                    Button("VHub Result") { _ = store.invokeOpera("vhub result \(task.id) done") }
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
                header("Meet · Congressus / VTX / Contract", "全生命周期 · 诚实 runtime 标签")
                GroupBox("Meet") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("会议 ID / 邀请名", text: $meetingId)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button("Invite") {
                                store.ensureOperaRelationActive()
                                let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                                _ = store.invokeOpera(id.isEmpty ? "meet invite" : "meet invite \(id)")
                            }
                            Button("Join") {
                                store.ensureOperaRelationActive()
                                let id = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
                                _ = store.invokeOpera(id.isEmpty ? "meet join" : "meet join \(id)")
                            }
                            Button("Leave") { _ = store.invokeOpera("meet leave") }
                            Button("Congress-check") { _ = store.invokeOpera("meet congress-check") }
                        }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

                GroupBox("VTX（live_market=0 · SIMULATED_TEST_ONLY）") {
                    HStack {
                        TextField("额度", text: $vtxAmount).frame(width: 80).textFieldStyle(.roundedBorder)
                        Button("Reserve") {
                            store.ensureOperaRelationActive()
                            _ = store.invokeOpera("vtx reserve \(vtxAmount)")
                        }
                        Button("Execute") { _ = store.invokeOpera("vtx execute") }
                        Button("Settle") { _ = store.invokeOpera("vtx settle") }
                        Button("Lifecycle") { _ = store.invokeOpera("vtx lifecycle") }
                        Button("Probe-chat拒") { _ = store.invokeOpera("vtx probe-chat") }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

                GroupBox("Contractus") {
                    HStack {
                        TextField("合同草案", text: $contractBody).textFieldStyle(.roundedBorder)
                        Button("Draft") {
                            store.ensureOperaRelationActive()
                            _ = store.invokeOpera("contract draft \(contractBody)")
                        }
                        Button("Sign") { _ = store.invokeOpera("contract sign") }
                        Button("Mark") { _ = store.invokeOpera("contract mark marked") }
                        Button("Bind-settle") { _ = store.invokeOpera("contract bind-settle") }
                    }
                    .padding(6)
                }
                .padding(.horizontal)

                Text(store.operaLastInvoke)
                    .font(.callout.monospaced())
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal)
            }
        }
    }
}

private struct OperaMePane: View {
    @EnvironmentObject private var store: AurumAppStore

    var body: some View {
        Form {
            Section("OPERA 身份与隔离") {
                LabeledContent("模式", value: "OPERA")
                LabeledContent("保险库", value: store.dataDirectory.path)
                LabeledContent("核心后端", value: store.activeCoreBackend)
                LabeledContent("Surface", value: store.operaSurfaceLine)
                LabeledContent("格式", value: store.operaMeta["format"] ?? "aurum-opera-doc-v1")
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
                            Button("Establish") { _ = store.invokeOpera("fed establish") }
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
                    store.showBannerInternal(r.detail)
                }
            }
            Section("最近回执") {
                Text(store.operaLastInvoke.isEmpty ? "—" : store.operaLastInvoke)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            Section("模式") {
                Button("返回 VITA / OPERA 选择页") {
                    store.returnToModeChooser()
                }
                Toggle("记住上次模式", isOn: Binding(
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
