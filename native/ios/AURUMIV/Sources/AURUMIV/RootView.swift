import SwiftUI

/// Native 4-Tab Root View (Chapter 4: Chat · Letters · Memory · Me).
struct RootView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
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

struct ChatView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if store.messages.isEmpty {
                        Text("端到端加密私人对话。发送第一条消息开始聊天。")
                            .font(.subheadline)
                            .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                            .padding(.top, 24)
                    }
                    ForEach(store.messages) { line in
                        HStack {
                            if line.direction == .out { Spacer(minLength: 40) }
                            Text(line.text)
                                .padding(12)
                                .foregroundStyle(line.direction == .out ? AurumTheme.obsidian : AurumTheme.ivory)
                                .background(line.direction == .out ? AurumTheme.gold : AurumTheme.ink)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            if line.direction == .in { Spacer(minLength: 40) }
                        }
                    }
                }
                .padding()
            }
            HStack(spacing: 10) {
                TextField("输入消息…", text: $draft)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(AurumTheme.ink)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Button("发送") {
                    store.sendText(draft)
                    draft = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
                .foregroundStyle(AurumTheme.obsidian)
            }
            .padding()
        }
        .background(AurumTheme.obsidian)
    }
}

struct LettersView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        List {
            Section {
                Text("Powered by V-Mail Private · 独立私人邮件域")
                    .font(.caption)
                    .foregroundStyle(AurumTheme.gold)
            }
            if store.letters.isEmpty {
                Text("还没有私人书信。绑定完成后可通过专属私人邮件域寄信或设定未来书信。")
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
            }
            ForEach(store.letters) { letter in
                VStack(alignment: .leading, spacing: 6) {
                    Text(letter.title).font(.headline).foregroundStyle(AurumTheme.gold)
                    Text(letter.body).foregroundStyle(AurumTheme.ivory)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}

struct MemoryView: View {
    @EnvironmentObject private var store: AppStore
    @State private var newTitle = ""
    @State private var newBody = ""

    var body: some View {
        List {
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
                    VStack(alignment: .leading, spacing: 4) {
                        Text(mem.title).font(.headline).foregroundStyle(AurumTheme.gold)
                        Text(mem.story).font(.body)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}

struct MeView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        List {
            Section("唯一连接与专属域名") {
                LabeledContent("设备", value: store.identity.label)
                LabeledContent("连接状态", value: store.bound ? "已绑定" : "未绑定")
                if !store.aurumDomainUri.isEmpty {
                    LabeledContent("专属域", value: store.aurumDomainUri)
                }
            }
            Section("免打扰与隐私") {
                Toggle("静谧免打扰模式", isOn: $store.quietMode)
                Toggle("发送已读回执", isOn: $store.readReceiptsEnabled)
            }
            Section("安全说明") {
                Text("端到端加密（vodozemac Olm 默认启用，禁止静默降级）。内部实验阶段，尚未完成独立第三方密码学审计。")
                    .font(.caption)
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}
