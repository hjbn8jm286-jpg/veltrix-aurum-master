import AppKit
import AURUMCore
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Native SwiftUI Memory & LIBER MEMORIAE View (Chapter 5.3 & 5.4).
/// Text-first private publishing, timeline/album/stories/favorites filtering, comments,
/// unrestricted personal data export, and native PDFKit commemorative book preview.
struct MemoryView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme

    enum FilterKind: String, CaseIterable, Identifiable {
        case all = "全部回忆"
        case timeline = "时间轴"
        case album = "相册"
        case stories = "故事与文字"
        case starred = "收藏"
        var id: String { rawValue }
    }

    @State private var filter: FilterKind = .all
    @State private var searchText: String = ""
    @State private var showPublishSheet: Bool = false
    @State private var showBookSheet: Bool = false
    @State private var commentingEntryId: String?
    @State private var commentDraft: String = ""

    private var filteredMemories: [AurumMemoryItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.memories.filter { m in
            switch filter {
            case .all, .timeline: break
            case .album:
                if !(m.memoryType == "photo" || m.memoryType == "video" || m.memoryType == "album") { return false }
            case .stories:
                if !(m.memoryType == "story" || m.memoryType == "diary" || m.memoryType == "text" || m.memoryType == "long_article" || m.memoryType == "private_letter") { return false }
            case .starred:
                if m.starred != true { return false }
            }
            if !q.isEmpty {
                return (m.title + " " + m.story + " " + (m.memoryDate ?? "")).lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                // Embedded LIBER MEMORIAE 1-year commemorative book banner (inside Memory, no extra main tab)
                liberMemoriaeCard

                Picker("筛选", selection: $filter) {
                    ForEach(FilterKind.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)

                if filteredMemories.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "book.pages")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("还没有回忆内容")
                            .font(.headline)
                        Text("纯文字是一级发布能力，不需要配图、不需要打卡、没有推荐算法。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    ForEach(filteredMemories) { item in
                        memoryCard(item)
                    }
                }
            }
            .padding(22)
        }
        .background(AurumColors.canvas(for: scheme))
        .navigationTitle("Memory · 回忆")
        .navigationSubtitle("仅属于当前唯一连接双方的私人发布空间与共同历史档案")
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索回忆标题、正文或日期")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    exportPersonalDataViaSavePanel()
                } label: {
                    Label("导出个人数据", systemImage: "square.and.arrow.down")
                }
                .help("普通个人数据导出永不受一年纪念书时间限制")

                Button {
                    showBookSheet = true
                } label: {
                    Label("纪念书 (LIBER MEMORIAE)", systemImage: "book.closed")
                }

                Button {
                    showPublishSheet = true
                } label: {
                    Label("发布回忆", systemImage: "plus")
                }
                .disabled(!store.isBound)
            }
        }
        .sheet(isPresented: $showPublishSheet) {
            PublishMemorySheet().environmentObject(store)
        }
        .sheet(isPresented: $showBookSheet) {
            LiberMemoriaeSheet().environmentObject(store)
        }
    }

    private var liberMemoriaeCard: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("LIBER MEMORIAE · 一周年实体纪念书")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AurumColors.accent(for: scheme))
                if store.bookEligibility.unlocked {
                    Text("已满一个自然年 · 实体纪念书生成器已解锁")
                        .font(.headline)
                } else if let days = store.bookEligibility.daysRemaining {
                    Text("距离一周年解锁还差 \(days) 天")
                        .font(.headline)
                } else {
                    Text("等待建立唯一连接以开始计时")
                        .font(.headline)
                }
                Text((store.bookEligibility.reason ?? "") + "（个人数据导出永不受一年限制）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("查看纪念书") {
                showBookSheet = true
            }
            .buttonStyle(.borderedProminent)
            .tint(AurumColors.accent(for: scheme))
        }
        .padding(16)
        .background(AurumColors.card(for: scheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AurumColors.accent(for: scheme).opacity(0.32), lineWidth: 1)
        )
    }

    private func memoryCard(_ item: AurumMemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.system(.title3, design: .serif).weight(.semibold))
                    HStack(spacing: 6) {
                        Text(item.memoryDate ?? String(item.createdAt?.prefix(10) ?? ""))
                        Text("·")
                        Text(item.memoryType ?? "story")
                        if let v = item.version, v > 1 {
                            Text("· v\(v)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.toggleMemoryStar(item) }
                } label: {
                    Image(systemName: item.starred == true ? "star.fill" : "star")
                        .foregroundStyle(item.starred == true ? AurumColors.accent(for: scheme) : .secondary)
                }
                .buttonStyle(.borderless)
            }

            Text(item.story)
                .font(.body)
                .lineSpacing(4)
                .textSelection(.enabled)

            if item.isArchiveEntry == true {
                Divider()
                HStack(spacing: 14) {
                    Text("评论 \(item.commentsCount ?? 0)").font(.caption).foregroundStyle(.secondary)
                    Button("写评论") {
                        commentingEntryId = (commentingEntryId == item.memoryId) ? nil : item.memoryId
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    Spacer()
                }
                if commentingEntryId == item.memoryId {
                    HStack {
                        TextField("写下给彼此的评论…", text: $commentDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("发送") {
                            let c = commentDraft
                            commentDraft = ""
                            commentingEntryId = nil
                            Task { await store.commentOnMemory(entryId: item.memoryId, body: c) }
                        }
                        .disabled(commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .padding(16)
        .background(AurumColors.card(for: scheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(store.highContrast ? 0.45 : 0.08), lineWidth: 1)
        )
    }

    private func exportPersonalDataViaSavePanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "aurum-iv-personal-archive.json"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.exportPersonalData(to: url) }
        }
    }
}

private struct PublishMemorySheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var kind: String = "story"
    @State private var memoryDate: Date = Date()
    @State private var mediaURLs: [URL] = []
    @State private var stripExif: Bool = true
    @State private var star: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("发布私人回忆（纯文字一级支持）").font(.title3.weight(.semibold))
                Spacer()
                Button("取消") { dismiss() }
            }

            TextField("标题（可选）", text: $title).textFieldStyle(.roundedBorder)

            HStack {
                Picker("类型", selection: $kind) {
                    Text("故事").tag("story")
                    Text("纯文字").tag("text")
                    Text("日记").tag("diary")
                    Text("长文").tag("long_article")
                    Text("照片 / 图文").tag("photo")
                    Text("声音档案").tag("audio")
                }
                .frame(width: 240)
                DatePicker("纪念日期", selection: $memoryDate, displayedComponents: .date)
            }

            TextEditor(text: $bodyText)
                .font(.body)
                .frame(minHeight: 200)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

            HStack {
                Button("选择照片 / 音视频（可选）") {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK {
                        mediaURLs.append(contentsOf: panel.urls)
                    }
                }
                if !mediaURLs.isEmpty {
                    Text("已附加 \(mediaURLs.count) 个原文件").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("自动剥离照片 GPS/EXIF 元数据", isOn: $stripExif)
                    .font(.caption)
            }

            HStack {
                Toggle("同时加入收藏", isOn: $star)
                Spacer()
                Button("发布至 Memory") {
                    let f = DateFormatter()
                    f.dateFormat = "yyyy-MM-dd"
                    Task {
                        await store.publishMemory(
                            title: title.isEmpty ? "私人回忆" : title,
                            body: bodyText,
                            kind: kind,
                            date: f.string(from: memoryDate),
                            mediaURLs: mediaURLs,
                            stripExif: stripExif,
                            star: star
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 500)
    }
}

// MARK: - Native PDFKit LIBER MEMORIAE Sheet (Chapter 5.4)

private struct LiberMemoriaeSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var bookTitle: String = "LIBER MEMORIAE · 第一周年纪念书"
    @State private var preface: String = ""
    @State private var selectedTemplateId: String = "ivory_hardcover"
    @State private var pageSize: String = "A5"
    @State private var ackUnencrypted: Bool = false
    @State private var previewPDFURL: URL?

    private var availableTemplates: [AurumBookTemplate] {
        if !store.bookTemplates.isEmpty {
            return store.bookTemplates
        }
        return [
            AurumBookTemplate(id: "ivory_hardcover", name: "古典象牙白精装版", tagline: "Classical Ivory Hardcover"),
            AurumBookTemplate(id: "obsidian_collector", name: "曜石黑典藏版", tagline: "Obsidian Collector"),
            AurumBookTemplate(id: "classical_gold_anniversary", name: "古典金周年版", tagline: "Classical Gold Anniversary"),
            AurumBookTemplate(id: "minimal_literary", name: "极简文学版", tagline: "Minimal Literary"),
            AurumBookTemplate(id: "private_letters_edition", name: "私人书信版", tagline: "Private Letters Edition"),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("LIBER MEMORIAE · 实体纪念书工作台（原生 PDFKit）")
                        .font(.title3.weight(.semibold))
                    Text("严格遵守连续保持同一唯一绑定满 1 自然年解锁机制，不可付费提前解锁。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
            }

            Divider()

            HSplitView {
                // Left: native book editor & export controls
                Form {
                    Section("一周年资格验证") {
                        LabeledContent("解锁状态", value: store.bookEligibility.unlocked ? "已解锁" : "未满一年（已锁定）")
                        if let days = store.bookEligibility.daysRemaining {
                            LabeledContent("剩余天数", value: "\(days) 天")
                        }
                        if let reason = store.bookEligibility.reason {
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Section("书籍编辑与模板") {
                        TextField("书名", text: $bookTitle)
                        Picker("印刷模板", selection: $selectedTemplateId) {
                            ForEach(availableTemplates) { tpl in
                                Text(tpl.name).tag(tpl.id)
                            }
                        }
                        Picker("成书开本", selection: $pageSize) {
                            Text("A5（精装推荐）").tag("A5")
                            Text("B5").tag("B5")
                            Text("A4").tag("A4")
                        }
                        TextField("序言 / 寄语", text: $preface, axis: .vertical).lineLimit(2...4)
                    }

                    Section("导出隐私提示（必读）") {
                        Toggle("我已知晓：导出的普通印刷 PDF 将脱离应用端到端加密保护，后续保管由本人负责", isOn: $ackUnencrypted)
                            .font(.caption)
                        Button("生成印刷级 PDF 与 EPUB（含出血/装订边距/书脊/预检）") {
                            Task {
                                await store.generateAndExportCommemorativeBook(
                                    title: bookTitle,
                                    preface: preface,
                                    templateId: selectedTemplateId,
                                    pageSize: pageSize,
                                    acknowledgeUnencrypted: ackUnencrypted
                                )
                                if let p = store.lastBookExport?.readingEditionPdf ?? store.lastBookExport?.interiorPrintPdf {
                                    previewPDFURL = URL(fileURLWithPath: p)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.bookEligibility.unlocked || !ackUnencrypted)

                        Button("打开本地 PDF 预览（PDFKit）") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.pdf]
                            if panel.runModal() == .OK, let u = panel.url {
                                previewPDFURL = u
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(minWidth: 340, maxWidth: 400)

                // Right: real macOS PDFKit.PDFView native page-turning preview
                VStack(spacing: 0) {
                    if let url = previewPDFURL {
                        NativePDFKitView(url: url)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "doc.richtext")
                                .font(.system(size: 42))
                                .foregroundStyle(.secondary)
                            Text("原生 PDFKit 翻页预览区")
                                .font(.headline)
                            Text("解锁后生成纪念书，或点击左侧「打开本地 PDF 预览」直接在此审阅出血、装订边距与书脊排版。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 300)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 400)
            }
        }
        .padding(18)
        .frame(width: 860, height: 600)
    }
}

/// Real AppKit/PDFKit native PDFView wrapper (zero WebView).
struct NativePDFKitView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .twoUpContinuous
        pdfView.displayDirection = .vertical
        pdfView.document = PDFDocument(url: url)
        return pdfView
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document?.documentURL != url {
            nsView.document = PDFDocument(url: url)
        }
    }
}
