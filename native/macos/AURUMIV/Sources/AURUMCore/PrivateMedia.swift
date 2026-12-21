import AVFoundation
import AVKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
import CoreTransferable
#else
import AppKit
#endif

enum ClipType: String, Sendable {
    case voice, video
    var suffix: String { self == .voice ? "m4a" : "mp4" }
    var label: String { self == .voice ? "语音" : "视频" }
    var seconds: Double { self == .voice ? 60 : 120 }
    init?(mime: String?) {
        switch mime {
        case "audio/mp4": self = .voice
        case "video/mp4": self = .video
        default: return nil
        }
    }
}

enum ClipError: Error, LocalizedError {
    case invalid, size, microphone, recipient, export, duration
    var errorDescription: String? {
        switch self {
        case .invalid: return "无法读取或播放这段媒体。"
        case .size: return "文件过大，请选择更短的片段。"
        case .microphone: return "无法录音，请检查麦克风权限和设备占用。"
        case .recipient: return "连接已变化，请重新确认收件人。"
        case .export: return "无法转换此视频，请尝试其他片段。"
        case .duration: return "语音限 60 秒，视频限 2 分钟，最短 1 秒。"
        }
    }
}

/// Each decrypted preview has its own private directory. Never use a peer-supplied path.
final class ClipFile: Sendable {
    let url: URL
    init(suffix: String) throws {
        guard ["mp4","m4a","mov","m4v"].contains(suffix) else { throw ClipError.invalid }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aurum-media-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700])
        url = dir.appendingPathComponent("clip." + suffix)
    }
    deinit { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }

    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url:url,options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
    }
    static func size(_ url: URL, limit: Int) throws -> Int {
        guard url.isFileURL else { throw ClipError.invalid }
        let values = try url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let n = values.fileSize, n > 0 else { throw ClipError.invalid }
        guard n <= limit else { throw ClipError.size }
        return n
    }
    static func videoCopy(_ src: URL) throws -> ClipFile {
        _ = try size(src, limit:256*1024*1024)
        guard ["mp4","mov","m4v"].contains(src.pathExtension.lowercased()) else { throw ClipError.invalid }
        let dest = try ClipFile(suffix:src.pathExtension.lowercased())
        try FileManager.default.copyItem(at:src,to:dest.url)
        return dest
    }
}

struct PrivateClip: Identifiable, Sendable {
    let id = UUID()
    let kind: ClipType
    let file: ClipFile
    let seconds: Double
    let bytes: Int
    static let maxBytes = 15*1024*1024 - 28
    static let audioSettings: [String:Any] = [
        AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:24000.0,
        AVNumberOfChannelsKey:1, AVEncoderBitRateKey:64000
    ]
    var title: String {
        let length = Int(seconds.rounded(.up))
        return kind.label + String(format:" %d:%02d",length/60,length%60)
    }

    static func inspect(_ file: ClipFile, kind: ClipType) async throws -> PrivateClip {
        let size = try ClipFile.size(file.url,limit:maxBytes)
        let input = try FileHandle(forReadingFrom:file.url)
        defer { try? input.close() }
        guard let header = try input.read(upToCount:12), header.count == 12,
              header[4..<8] == Data("ftyp".utf8) else { throw ClipError.invalid }
        let asset = ClipFile.asset(file.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration >= 1, duration <= kind.seconds + 0.1 else { throw ClipError.duration }
        let tracks = try await asset.loadTracks(withMediaType:kind == .voice ? .audio : .video)
        guard !tracks.isEmpty, try await asset.load(.isPlayable) else { throw ClipError.invalid }
        if kind == .voice {
            guard try await asset.loadTracks(withMediaType:.video).isEmpty else { throw ClipError.invalid }
        }
        try Task.checkCancellation()
        return PrivateClip(kind:kind,file:file,seconds:min(duration,kind.seconds),bytes:size)
    }

    @MainActor
    static func movie(_ source: ClipFile) async throws -> PrivateClip {
        defer { withExtendedLifetime(source) {} }
        let asset = ClipFile.asset(source.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration >= 1, duration <= 120 else { throw ClipError.duration }
        guard !(try await asset.loadTracks(withMediaType:.video)).isEmpty else { throw ClipError.invalid }
        let dest = try ClipFile(suffix:"mp4")
        guard let session = AVAssetExportSession(asset:asset,presetName:AVAssetExportPreset1280x720),
              session.supportedFileTypes.contains(.mp4) else { throw ClipError.export }
        session.outputURL = dest.url
        session.outputFileType = .mp4
        session.metadata = []
        session.metadataItemFilter = .forSharing()
        try Task.checkCancellation()
        let cancel: @MainActor @Sendable () -> Void = { session.cancelExport() }
        await withTaskCancellationHandler {
            await session.export()
        } onCancel: {
            Task { @MainActor in cancel() }
        }
        try Task.checkCancellation()
        guard session.status == .completed else { throw ClipError.export }
        return try await inspect(dest,kind:.video)
    }

    @MainActor
    static func received(_ id:String, kind:ClipType, relay:AurumZeroPythonRelay) async throws -> PrivateClip {
        let (_,bytes) = try await relay.openFile(id:id)
        try Task.checkCancellation()
        guard bytes.count <= maxBytes else { throw ClipError.size }
        let target = try ClipFile(suffix:kind.suffix)
        try bytes.write(to:target.url,options:.withoutOverwriting)
        return try await inspect(target,kind:kind)
    }
}

#if os(iOS)
private struct SelectedMovie: Transferable {
    let file: ClipFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType:.movie) { copy in
            SelectedMovie(file:try ClipFile.videoCopy(copy.file))
        }
    }
}
#endif

@MainActor
final class VoiceDraft: ObservableObject {
    @Published var elapsed = 0.0
    @Published var recording = false
    @Published var busy = false
    @Published var issue: String?
    @Published var clip: PrivateClip?
    private var file: ClipFile?
    private var recorder: AVAudioRecorder?
    private var loop: Task<Void,Never>?
    #if os(iOS)
    private var oldSession: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    #endif

    static func shouldDiscard(background:Bool, inactive:Bool, recording:Bool) -> Bool {
        background || (inactive && recording)
    }

    func start() {
        guard !busy, !recording else { return }
        clip = nil
        issue = nil
        busy = true
        elapsed = 0
        loop = Task { [weak self] in
            let allowed = await AVCaptureDevice.requestAccess(for:.audio)
            guard let self, !Task.isCancelled else { return }
            do {
                guard allowed else { throw ClipError.microphone }
                // Permission can complete after the user leaves the conversation.
                #if os(iOS)
                guard UIApplication.shared.applicationState == .active else { throw ClipError.microphone }
                #else
                guard NSApp.isActive else { throw ClipError.microphone }
                #endif
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                oldSession = (session.category,session.mode,session.categoryOptions)
                try session.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker])
                try session.setActive(true)
                #endif
                let target = try ClipFile(suffix:"m4a")
                let source = try AVAudioRecorder(url:target.url,settings:PrivateClip.audioSettings)
                guard source.record(forDuration:60) else { throw ClipError.microphone }
                file = target
                recorder = source
                recording = true
                busy = false
                while !Task.isCancelled && source.isRecording {
                    elapsed = source.currentTime
                    try await Task.sleep(nanoseconds:100_000_000)
                }
                if !Task.isCancelled { finish() }
            } catch {
                guard !Task.isCancelled else { return }
                reset()
                issue = ClipError.microphone.localizedDescription
            }
        }
    }

    func finish() {
        guard recording, let target = file else { return }
        reset()
        busy = true
        loop = Task { [weak self] in
            defer { if !Task.isCancelled { self?.busy = false } }
            do {
                let result = try await PrivateClip.inspect(target,kind:.voice)
                if !Task.isCancelled { self?.clip = result }
            } catch {
                if !Task.isCancelled { self?.issue = error.localizedDescription }
            }
        }
    }

    func reset() {
        loop?.cancel()
        loop = nil
        recorder?.stop()
        recorder = nil
        recording = false
        busy = false
        file = nil
        clip = nil
        #if os(iOS)
        if let old = oldSession {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false,options:.notifyOthersOnDeactivation)
            try? session.setCategory(old.0,mode:old.1,options:old.2)
            oldSession = nil
        }
        #endif
    }
}

private struct ClipPlayback: View {
    let clip: PrivateClip
    @State private var player: AVPlayer?
    @State private var audio: AVAudioPlayer?
    @State private var failure = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing:14) {
            Label(clip.title,systemImage:clip.kind == .voice ? "waveform" : "film")
                .font(.headline.monospacedDigit())
            if clip.kind == .video {
                VideoPlayer(player:player).frame(minHeight:190,idealHeight:260,maxHeight:320)
                    .clipShape(RoundedRectangle(cornerRadius:14))
            } else if let audio {
                TimelineView(.periodic(from:.now,by:0.2)) { _ in
                    HStack(spacing:14) {
                        Button {
                            if audio.isPlaying { audio.pause() }
                            else {
                                if audio.currentTime >= audio.duration - 0.02 { audio.currentTime = 0 }
                                if !audio.play() { failure = true }
                            }
                        } label: {
                            Image(systemName:audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size:36))
                        }.buttonStyle(.plain).accessibilityLabel(audio.isPlaying ? "暂停" : "播放")
                        Slider(value:Binding(get:{ audio.currentTime },set:{ audio.currentTime = $0 }),
                               in:0...max(0.1,audio.duration)).accessibilityLabel("播放进度")
                        Text(String(format:"%02d:%02d",Int(audio.currentTime)/60,Int(audio.currentTime)%60))
                            .monospacedDigit()
                    }.padding().background(.quaternary,in:RoundedRectangle(cornerRadius:16))
                }
            }
            if failure { Text("无法播放此片段").foregroundStyle(.secondary) }
            Text(ByteCountFormatter.string(fromByteCount:Int64(clip.bytes),countStyle:.file))
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            if clip.kind == .voice {
                audio = try? AVAudioPlayer(contentsOf:clip.file.url)
                failure = audio == nil
            } else {
                let item = AVPlayerItem(asset:ClipFile.asset(clip.file.url))
                player = AVPlayer(playerItem:item)
                player?.allowsExternalPlayback = false
            }
        }
        .onChange(of:phase) { next in
            if next != .active { player?.pause(); audio?.pause() }
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with:nil)
            player = nil
            audio?.stop()
            audio = nil
        }
    }
}

public struct ClipMessageButton: View {
    let relay: AurumZeroPythonRelay
    let messageID: String
    let mime: String?
    @State private var showing = false
    @State private var clip: PrivateClip?
    @State private var failed = false
    @State private var saveHint = ""

    public init(relay:AurumZeroPythonRelay, id:String, mime:String?) {
        self.relay = relay
        self.messageID = id
        self.mime = mime
    }
    public var body: some View {
        if let kind = ClipType(mime:mime) {
            Button { showing = true } label: {
                Label("播放" + kind.label,systemImage:"play.circle.fill")
            }
            .accessibilityIdentifier("clip-open-" + kind.rawValue)
            .sheet(isPresented:$showing,onDismiss:{ clip = nil; failed = false; saveHint = "" }) {
                VStack(spacing:20) {
                    if let clip {
                        ClipPlayback(clip:clip)
                        #if os(macOS)
                        Button("另存为…") {
                            let panel = NSSavePanel()
                            panel.nameFieldStringValue = kind.label + "." + kind.suffix
                            panel.allowedContentTypes = kind == .voice ? [.mpeg4Audio] : [.mpeg4Movie]
                            if panel.runModal() == .OK, let url = panel.url {
                                do {
                                    try FileManager.default.copyItem(at:clip.file.url,to:url)
                                    saveHint = "已保存"
                                } catch { saveHint = "未保存，请选择有写入权限的位置和新文件名。" }
                            }
                        }
                        if !saveHint.isEmpty { Text(saveHint).font(.caption) }
                        #endif
                    }
                    else if failed { Text("无法取得或验证媒体，请检查网络后重试。") }
                    else { ProgressView("正在解密…") }
                    Button("关闭") { showing = false }
                }
                .padding(24)
                #if os(macOS)
                .frame(width:480)
                #endif
                .task {
                    do {
                        let result = try await PrivateClip.received(messageID,kind:kind,relay:relay)
                        if !Task.isCancelled { clip = result }
                    } catch { if !Task.isCancelled { failed = true } }
                }
            }
        }
    }
}

public struct ClipComposerButton: View {
    let relay: AurumZeroPythonRelay
    @State private var recipient: String?
    @State private var showing = false

    public init(relay:AurumZeroPythonRelay) { self.relay = relay }

    public var body: some View {
        Button {
            recipient = relay.mediaScope
            showing = true
        } label: {
            Image(systemName:"waveform.circle").font(.title2)
        }
        .accessibilityLabel("语音和短视频")
        .accessibilityIdentifier("chat-media")
        .help("录制语音或选择短视频")
        .sheet(isPresented:$showing) {
            if let recipient {
                ClipComposer(relay:relay,recipient:recipient)
            } else {
                VStack(spacing:16) {
                    Text("请先在私人连接中完成配对")
                    Button("关闭") { showing = false }
                }.padding(32)
            }
        }
    }
}

private struct ClipComposer: View {
    let relay: AurumZeroPythonRelay
    let recipient: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var voice = VoiceDraft()
    @State private var capturing = false
    @State private var importing = false
    @State private var processing = false
    @State private var task: Task<Void,Never>?
    @State private var message: String?
    #if os(iOS)
    @State private var selection: PhotosPickerItem?
    #endif

    var body: some View {
        VStack(spacing:20) {
            HStack {
                Text("语音与短视频").font(.title2.bold())
                Spacer()
                Button("取消") { cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if capturing {
                CaptureDraft { file, issue in
                    capturing = false
                    message = issue
                    if let file { prepare { file } }
                }
            } else if let clip = voice.clip {
                ClipPlayback(clip:clip).id(clip.id)
                HStack(spacing:20) {
                    Button("重新选择") { cancel() }
                    Button("发送" + clip.kind.label) {
                        do {
                            _ = try relay.queueClip(clip,recipient:recipient)
                            dismiss()
                        } catch {
                            message = "未发送，请确认配对状态和发件箱容量。"
                        }
                    }.buttonStyle(.borderedProminent)
                }
            } else if voice.recording {
                Label(String(format:"录音中  0:%02d / 1:00",Int(voice.elapsed)),systemImage:"mic.fill")
                    .foregroundStyle(.red).font(.headline.monospacedDigit())
                ProgressView(value:min(60,voice.elapsed),total:60)
                Button("停止并试听") { voice.finish() }.buttonStyle(.borderedProminent)
            } else if processing || voice.busy {
                ProgressView(processing ? "正在准备视频…" : "正在准备录音…")
            } else {
                Button {
                    message = nil
                    voice.start()
                } label: {
                    Label("开始录音",systemImage:"mic.fill").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                Button {
                    message = nil
                    voice.issue = nil
                    capturing = true
                } label: {
                    Label("拍摄短视频", systemImage:"video.fill").frame(maxWidth:.infinity)
                }.buttonStyle(.bordered).controlSize(.large)
                HStack(spacing:16) {
                    #if os(iOS)
                    PhotosPicker(selection:$selection,matching:.videos) {
                        Label("相册视频",systemImage:"film")
                    }
                    #endif
                    Button { importing = true } label: {
                        Label("选择视频文件",systemImage:"folder")
                    }
                }.buttonStyle(.bordered)
                Text("语音 1–60 秒。视频 1–120 秒，转换为 MP4 后须小于 15 MiB。确认后才会发送。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if let issue = message ?? voice.issue {
                Text(issue).font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(24)
        #if os(macOS)
        .frame(width:480)
        #endif
        .fileImporter(isPresented:$importing,allowedContentTypes:[.mpeg4Movie,.quickTimeMovie]) { result in
            guard case let .success(url) = result else { return }
            prepare {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try await Task.detached(priority:.userInitiated) { try ClipFile.videoCopy(url) }.value
            }
        }
        #if os(iOS)
        .onChange(of:selection) { selected in
            guard let selected else { return }
            selection = nil
            prepare {
                guard let movie = try await selected.loadTransferable(type:SelectedMovie.self) else { throw ClipError.invalid }
                return movie.file
            }
        }
        #endif
        .onChange(of:phase) { next in
            if VoiceDraft.shouldDiscard(background:next == .background, inactive:next == .inactive, recording:voice.recording) {
                cancel()
                dismiss()
            }
        }
        .onDisappear { cancel() }
    }

    private func prepare(_ source: @escaping () async throws -> ClipFile) {
        message = nil
        voice.issue = nil
        processing = true
        task = Task { @MainActor in
            defer { if !Task.isCancelled { processing = false } }
            do {
                let file = try await source()
                try Task.checkCancellation()
                let clip = try await PrivateClip.movie(file)
                if !Task.isCancelled { voice.clip = clip }
            } catch {
                if !Task.isCancelled { message = (error as? ClipError)?.localizedDescription ?? "无法导入所选视频。" }
            }
        }
    }

    private func cancel() {
        capturing = false
        task?.cancel()
        task = nil
        processing = false
        voice.reset()
        message = nil
    }
}
