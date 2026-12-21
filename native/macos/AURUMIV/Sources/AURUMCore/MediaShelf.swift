import SwiftUI
import UniformTypeIdentifiers
import ImageIO

struct ShelfItem: Identifiable, Equatable {
    enum Kind: String, CaseIterable { case photo = "图片", voice = "语音", video = "视频", file = "文件" }
    let id: String
    let name: String
    let mime: String
    let caption: String
    let size: Int
    let date: Date
    let outgoing: Bool
    let favorite: Bool
    var kind: Kind {
        switch ClipType(mime: mime) {
        case .voice: return .voice
        case .video: return .video
        case nil:
            let ext = (name as NSString).pathExtension.lowercased()
            return ["jpg","jpeg","png","heic","heif","gif","webp"].contains(ext) ? .photo : .file
        }
    }
    var symbol: String {
        switch kind {
        case .photo: return "photo"
        case .voice: return "waveform"
        case .video: return "film"
        case .file: return "doc"
        }
    }
    var title: String { ClipType(mime:mime) != nil && !caption.isEmpty ? caption : name }

    init?(_ row: [String:Any]) {
        guard let id = row["id"] as? String, !id.isEmpty,
              let name = row["name"] as? String, AurumZeroPythonRelay.validFilename(name),
              let n = row["size"] as? Int, (1...(row["mime"] as? String == "application/vnd.aurum.parts-v1" ? 100 : 15)*1024*1024).contains(n),
              let ts = row["timestamp"] as? Double, ts.isFinite, ts >= 0, ts < 253402300800,
              let out = row["outgoing"] as? Bool else { return nil }
        self.id = id
        self.name = name
        mime = row["mime"] as? String ?? ""
        caption = row["caption"] as? String ?? ""
        favorite = row["favorite"] as? Bool ?? false
        size = n
        outgoing = out
        date = Date(timeIntervalSince1970: ts)
    }

    static func filtered(_ rows:[Self], query:String, kind:Kind?, starred:Bool, outgoing:Bool?) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter {
            (!starred || $0.favorite) && (outgoing == nil || outgoing == $0.outgoing) &&
            (kind == nil || kind == $0.kind) && (term.isEmpty ||
                $0.name.localizedCaseInsensitiveContains(term) || $0.caption.localizedCaseInsensitiveContains(term))
        }
    }

    static func thumbnail(_ bytes:Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.jpeg","public.png","public.heic","public.heif","com.compuserve.gif","org.webmproject.webp"].contains(type)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,
            kCGImageSourceThumbnailMaxPixelSize:1600
        ] as CFDictionary)
    }
}

private struct ShelfExport: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data
    init(_ bytes:Data) { self.bytes = bytes }
    init(configuration:ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw URLError(.cannotOpenFile) }
        bytes = data
    }
    func fileWrapper(configuration:WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:bytes)
    }
}

struct MediaShelfButton: View {
    @ObservedObject var relay: AurumZeroPythonRelay
    @State private var showing = false
    var body: some View {
        Button { showing = true } label: { Label("媒体", systemImage:"photo.stack") }
            .accessibilityIdentifier("vita-media-shelf")
            .sheet(isPresented:$showing) { MediaShelf(relay:relay) }
    }
}

private struct MediaShelf: View {
    @ObservedObject var relay: AurumZeroPythonRelay
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var items: [ShelfItem] = []
    @State private var scope: String?
    @State private var query = ""
    @State private var kind: ShelfItem.Kind?
    @State private var outgoing: Bool?
    @State private var starred = false
    @State private var error: String?
    @State private var loading: String?
    @State private var job: Task<Void,Never>?
    @State private var document: ShelfExport?
    @State private var filename = ""
    @State private var exporting = false
    @State private var preview: CGImage?
    @State private var presenting = false

    var body: some View {
        let rows = ShelfItem.filtered(items, query:query, kind:kind, starred:starred, outgoing:outgoing)
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("会话媒体").font(.title2.bold())
                Spacer()
                Button("刷新") { reload() }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("搜索文件名或说明",text:$query).textFieldStyle(.roundedBorder)
            Picker("类型", selection:$kind) {
                Text("全部").tag(nil as ShelfItem.Kind?)
                ForEach(ShelfItem.Kind.allCases,id:\.self) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Picker("来源",selection:$outgoing) {
                    Text("双方").tag(nil as Bool?)
                    Text("我发送的").tag(Optional(true))
                    Text("我收到的").tag(Optional(false))
                }.labelsHidden().frame(maxWidth:140)
                Toggle("仅收藏",isOn:$starred).toggleStyle(.button)
                Spacer()
                Text("\(rows.count) 项").foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.orange).font(.callout) }
            if rows.isEmpty {
                Spacer()
                Text(items.isEmpty ? "当前会话暂无附件" : "没有匹配的媒体").foregroundStyle(.secondary).frame(maxWidth:.infinity)
                Spacer()
            } else {
                List(rows) { item in row(item) }.listStyle(.plain)
            }
            Text("按需解密。收藏只保留标记。导出后的副本由你管理。").font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        #if os(macOS)
        .frame(width:620,height:530)
        #endif
        .onAppear { reload() }
        .onChange(of:relay.libraryRevision) { _ in reload() }
        .onChange(of:phase) { next in if next == .background { clear(); dismiss() } }
        .onDisappear { clear() }
        .sheet(isPresented:$presenting,onDismiss:{ preview = nil }) {
            VStack {
                if let preview {
                    Image(decorative:preview,scale:1).resizable().scaledToFit()
                }
                Button("关闭") { presenting = false }
            }.padding()
            #if os(macOS)
            .frame(width:540,height:460)
            #endif
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.data,defaultFilename:filename) { result in
            document = nil
            if case .failure = result { error = "保存失败，请重新选择位置。" }
        }
    }

    @ViewBuilder private func row(_ item: ShelfItem) -> some View {
        HStack(spacing:12) {
            Image(systemName:item.symbol).frame(width:24).font(.title3)
            VStack(alignment:.leading,spacing:4) {
                Text(item.title).font(.headline).lineLimit(1)
                Text((item.outgoing ? "发出 · " : "收到 · ") + item.date.formatted(date:.numeric,time:.shortened) +
                     " · " + ByteCountFormatter.string(fromByteCount:Int64(item.size),countStyle:.file))
                    .foregroundStyle(.secondary).font(.caption)
                HStack {
                    if item.kind == .photo { Button("查看图片") { fetch(item, image:true) } }
                    ClipMessageButton(relay:relay,id:item.id,mime:item.mime)
                    Button("导出") { fetch(item, image:false) }
                    if loading == item.id { ProgressView().controlSize(.small) }
                }.disabled(loading != nil)
            }
            Spacer()
            Button {
                do {
                    guard let scope else { throw ClipError.recipient }
                    try relay.mark(item, scope:scope)
                } catch { self.error = "无法更新收藏，请刷新会话。" }
            } label: { Image(systemName:item.favorite ? "star.fill" : "star") }
            .accessibilityLabel(item.favorite ? "取消收藏" : "收藏")
        }.buttonStyle(.borderless).padding(.vertical,6)
    }

    private func reload() {
        do {
            let index = try relay.mediaIndex()
            if let scope, scope != index.scope { clear(); dismiss(); return }
            scope = index.scope
            items = index.items
            error = nil
        } catch {
            clear()
            self.error = "无法访问会话，请确认配对和解锁状态。"
        }
    }

    private func clear() {
        job?.cancel()
        job = nil
        loading = nil
        preview = nil
        presenting = false
        exporting = false
        document = nil
        items = []
    }

    private func fetch(_ item:ShelfItem, image:Bool) {
        guard let scope, relay.mediaScope == scope, loading == nil else { return }
        loading = item.id
        error = nil
        job = Task { @MainActor in
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let (name,data) = try await relay.openFile(id:item.id)
                let picture = image ? await Task.detached { ShelfItem.thumbnail(data) }.value : nil
                guard !Task.isCancelled, relay.mediaScope == scope, items.contains(where:{$0.id == item.id}) else { return }
                if image {
                    guard let picture else { throw ClipError.invalid }
                    preview = picture
                    presenting = true
                } else {
                    filename = name
                    document = ShelfExport(data)
                    exporting = true
                }
            } catch { if !Task.isCancelled { self.error = "无法读取或验证附件，请刷新后重试。" } }
        }
    }
}
