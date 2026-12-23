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
    @State private var showConstellationSheet: Bool = false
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
                constellationCard
                // Embedded LIBER MEMORIAE 1-year commemorative book banner (inside Memory, no extra main tab)
                liberMemoriaeCard

                Picker(aurumText(store.language, "筛选", "Filter"), selection: $filter) {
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
                        Text(aurumText(store.language, "还没有回忆内容", "No memories yet"))
                            .font(.headline)
                        Text(aurumText(store.language, "写下一段文字、放一张照片，把值得记住的时刻留在这里。", "Write a few words or add a photo to keep the moments worth remembering."))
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
        .navigationTitle(aurumText(store.language, "回忆", "Memory"))
        .navigationSubtitle(aurumText(store.language, "只属于你们两个人的回忆", "Memories that belong only to the two of you"))
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索回忆标题、正文或日期")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showPublishSheet = true
                } label: {
                    Label(aurumText(store.language, "发布回忆", "New memory"), systemImage: "plus")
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
        .sheet(isPresented: $showConstellationSheet) {
            ConstellationSheet().environmentObject(store)
        }
    }

    private var constellationCard: some View {
        let map = store.currentConstellation()
        return HStack(spacing: 16) {
            ConstellationCanvas(map: map, compact: true)
                .frame(width: 120, height: 72)
            VStack(alignment: .leading, spacing: 5) {
                Text(aurumText(store.language, "星座 · 双星", "Constellation · binary star"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AurumColors.accent(for: scheme))
                if map.bound {
                    Text(map.catalogCode)
                        .font(.headline.monospaced())
                    Text("轨道角 \(map.orbitAngleDeg)° · 珍藏星 \(map.memoryStars.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(aurumText(store.language, "建立唯一连接后生成专属双星标识", "Pair with your partner to generate your binary star"))
                        .font(.headline)
                }
            }
            Spacer()
            Button(aurumText(store.language, "打开星图", "Open star map")) {
                showConstellationSheet = true
            }
            .buttonStyle(.bordered)
            .disabled(!map.bound)
        }
        .padding(16)
        .background(AurumColors.card(for: scheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(AurumColors.accent(for: scheme).opacity(0.28), lineWidth: 1)
        )
    }

    private var liberMemoriaeCard: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(aurumText(store.language, "纪念书 · 一周年实体书", "Memorial book · first anniversary"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AurumColors.accent(for: scheme))
                if store.bookEligibility.unlocked {
                    Text(aurumText(store.language, "已满一个自然年 · 实体纪念书生成器已解锁", "One full year reached · Keepsake book unlocked"))
                        .font(.headline)
                } else if let days = store.bookEligibility.daysRemaining {
                    Text("距离一周年解锁还差 \(days) 天")
                        .font(.headline)
                } else {
                    Text(aurumText(store.language, "等待建立唯一连接以开始计时", "Pair to start your anniversary countdown"))
                        .font(.headline)
                }
                Text((store.bookEligibility.reason ?? "") + "（个人数据导出永不受一年限制）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(aurumText(store.language, "查看纪念书", "View keepsake book")) {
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
                    Button(aurumText(store.language, "写评论", "Comment")) {
                        commentingEntryId = (commentingEntryId == item.memoryId) ? nil : item.memoryId
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    Spacer()
                }
                if commentingEntryId == item.memoryId {
                    HStack {
                        TextField(aurumText(store.language, "写下给彼此的评论…", "Write a comment…"), text: $commentDraft)
                            .textFieldStyle(.roundedBorder)
                        Button(aurumText(store.language, "发送", "Send")) {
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
                Text(aurumText(store.language, "发布私人回忆（纯文字一级支持）", "Publish private memory")).font(.title3.weight(.semibold))
                Spacer()
                Button(aurumText(store.language, "取消", "Cancel")) { dismiss() }
            }

            TextField(aurumText(store.language, "标题（可选）", "Title (optional)"), text: $title).textFieldStyle(.roundedBorder)

            HStack {
                Picker(aurumText(store.language, "类型", "Type"), selection: $kind) {
                    Text(aurumText(store.language, "故事", "Story")).tag("story")
                    Text(aurumText(store.language, "纯文字", "Text")).tag("text")
                    Text(aurumText(store.language, "日记", "Journal")).tag("diary")
                    Text(aurumText(store.language, "长文", "Essay")).tag("long_article")
                    Text(aurumText(store.language, "照片 / 图文", "Photo")).tag("photo")
                    Text(aurumText(store.language, "声音档案", "Voice note")).tag("audio")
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
                Button(aurumText(store.language, "选择照片 / 音视频（可选）", "Choose photo or media (optional)")) {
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
                Toggle(aurumText(store.language, "自动剥离照片 GPS/EXIF 元数据", "Strip photo GPS/EXIF metadata"), isOn: $stripExif)
                    .font(.caption)
            }

            HStack {
                Toggle(aurumText(store.language, "同时加入收藏", "Also add to favorites"), isOn: $star)
                Spacer()
                Button(aurumText(store.language, "发布至 Memory", "Publish to Memory")) {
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
                    Text(aurumText(store.language, "纪念书 · 实体书工作台（原生预览）", "Memorial book desk (native preview)"))
                        .font(.title3.weight(.semibold))
                    Text("严格遵守连续保持同一唯一绑定满 1 自然年解锁机制，不可付费提前解锁。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(aurumText(store.language, "关闭", "Close")) { dismiss() }
            }

            Divider()

            HSplitView {
                // Left: native book editor & export controls
                Form {
                    Section(aurumText(store.language, "一周年资格验证", "One-year eligibility")) {
                        LabeledContent(aurumText(store.language, "解锁状态", "Status"), value: store.bookEligibility.unlocked ? "已解锁" : "未满一年（已锁定）")
                        if let days = store.bookEligibility.daysRemaining {
                            LabeledContent(aurumText(store.language, "剩余天数", "Days remaining"), value: "\(days) 天")
                        }
                        if let reason = store.bookEligibility.reason {
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Section(aurumText(store.language, "书籍编辑与模板", "Book editor & template")) {
                        TextField(aurumText(store.language, "书名", "Book title"), text: $bookTitle)
                        Picker(aurumText(store.language, "印刷模板", "Print template"), selection: $selectedTemplateId) {
                            ForEach(availableTemplates) { tpl in
                                Text(tpl.name).tag(tpl.id)
                            }
                        }
                        Picker(aurumText(store.language, "成书开本", "Page size"), selection: $pageSize) {
                            Text("A5（精装推荐）").tag("A5")
                            Text("B5").tag("B5")
                            Text("A4").tag("A4")
                        }
                        TextField(aurumText(store.language, "序言 / 寄语", "Preface / dedication"), text: $preface, axis: .vertical).lineLimit(2...4)
                    }

                    Section(aurumText(store.language, "导出隐私提示（必读）", "Export privacy notice")) {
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
                            Text(aurumText(store.language, "原生翻页预览区", "Native page preview"))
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

private struct ConstellationSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let map = store.currentConstellation()
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CONSTELLATION")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Text(map.bound ? map.catalogCode : "未绑定")
                        .font(.title2.monospaced().weight(.semibold))
                    if map.bound {
                        Text(aurumText(
                            store.language,
                            "轨道 \(map.orbitAngleDeg)° · 间距 \(map.binarySeparation) · 珍藏 \(map.memoryStars.count)",
                            "Orbit \(map.orbitAngleDeg)° · separation \(map.binarySeparation) · starred \(map.memoryStars.count)"
                        ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(aurumText(store.language, "关闭", "Close")) { dismiss() }
            }
            ConstellationCanvas(map: map, compact: false)
                .frame(maxWidth: .infinity)
                .frame(height: 360)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.05, green: 0.06, blue: 0.10),
                            Color(red: 0.08, green: 0.09, blue: 0.14),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 14)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(AurumColors.accent(for: scheme).opacity(0.35), lineWidth: 1)
                )
            if map.memoryStars.isEmpty {
                Text("将回忆点亮为星标后，星点会确定性落在双方专属轨道上。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(map.memoryStars) { star in
                            HStack {
                                Text(star.title)
                                    .font(.body.weight(.medium))
                                Spacer()
                                Text(star.memoryDate ?? "")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text(String(format: "m%.1f", star.magnitude))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(AurumColors.accent(for: scheme))
                            }
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(width: 720, height: 620)
        .background(AurumColors.canvas(for: scheme))
    }
}

struct ConstellationCanvas: View {
    let map: AurumConstellation.Map
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion || compact ? 1.0 : 1.0 / 30.0, paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                guard map.bound else {
                    let r = CGRect(origin: .zero, size: size)
                    ctx.fill(Path(ellipseIn: r.insetBy(dx: size.width * 0.35, dy: size.height * 0.35)), with: .color(.white.opacity(0.08)))
                    return
                }
                let sx = size.width / 440.0
                let sy = size.height / 280.0
                let orbit = Angle.degrees(Double(map.orbitAngleDeg) + (compact ? 0 : t * 4)).radians

                // Soft horizon arc
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: size.width * 0.5, y: size.height * 0.72),
                    radius: min(size.width, size.height) * 0.42,
                    startAngle: .degrees(200),
                    endAngle: .degrees(340),
                    clockwise: false
                )
                ctx.stroke(arc, with: .color(Color(red: 0.79, green: 0.66, blue: 0.42).opacity(0.35)), lineWidth: compact ? 0.8 : 1.2)

                // Binary tether
                if map.primaryStars.count >= 2 {
                    let a = project(map.primaryStars[0].x, map.primaryStars[0].y, sx: sx, sy: sy, orbit: orbit, size: size)
                    let b = project(map.primaryStars[1].x, map.primaryStars[1].y, sx: sx, sy: sy, orbit: orbit, size: size)
                    var line = Path()
                    line.move(to: a)
                    line.addQuadCurve(to: b, control: CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - 12))
                    ctx.stroke(line, with: .color(Color(red: 0.79, green: 0.66, blue: 0.42).opacity(0.55)), lineWidth: compact ? 0.9 : 1.4)
                    drawPrimary(ctx: ctx, at: a, label: compact ? nil : map.primaryStars[0].label, size: compact ? 5 : 8)
                    drawPrimary(ctx: ctx, at: b, label: compact ? nil : map.primaryStars[1].label, size: compact ? 5 : 8)
                }

                for star in map.memoryStars {
                    let p = project(star.x, star.y, sx: sx, sy: sy, orbit: orbit, size: size)
                    let r = max(1.2, star.magnitude * (compact ? 0.7 : 1.1))
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                             with: .color(Color(red: 0.87, green: 0.77, blue: 0.55).opacity(0.9)))
                }
            }
        }
    }

    private func project(_ x: Double, _ y: Double, sx: CGFloat, sy: CGFloat, orbit: Double, size: CGSize) -> CGPoint {
        let cx = 220.0
        let cy = 140.0
        let dx = x - cx
        let dy = y - cy
        let rx = dx * cos(orbit) - dy * sin(orbit)
        let ry = dx * sin(orbit) + dy * cos(orbit)
        return CGPoint(x: CGFloat(cx + rx) * sx, y: CGFloat(cy + ry) * sy)
    }

    private func drawPrimary(ctx: GraphicsContext, at p: CGPoint, label: String?, size: CGFloat) {
        let gold = Color(red: 0.79, green: 0.66, blue: 0.42)
        // Four-point classical star
        var path = Path()
        let arms: [(CGFloat, CGFloat)] = [(0, -1), (0.28, -0.28), (1, 0), (0.28, 0.28), (0, 1), (-0.28, 0.28), (-1, 0), (-0.28, -0.28)]
        for (i, a) in arms.enumerated() {
            let pt = CGPoint(x: p.x + a.0 * size, y: p.y + a.1 * size)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        ctx.fill(path, with: .color(gold))
        if let label {
            ctx.draw(
                Text(label).font(.system(size: 9, weight: .medium)).foregroundColor(gold.opacity(0.9)),
                at: CGPoint(x: p.x, y: p.y + size + 10),
                anchor: .top
            )
        }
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
