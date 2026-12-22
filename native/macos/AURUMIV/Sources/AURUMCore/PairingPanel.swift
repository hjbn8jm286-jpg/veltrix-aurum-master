#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI
import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// A public invitation, never a credential or an instruction to connect.
/// Expiration limits accidental reuse in the UI, not proof of identity.
struct PairingCard {
    let bundle: String
    let name: String
    let identity: String
    let reply: Bool
    let modern: Bool
    let endpoint: String?
    let expires: Date?
    private static let prefix = "AURUMIV1:"
    private struct Wrapper: Codable {
        let aurum_pairing: Int
        let bundle: String
        let valid_until: Int64
        let endpoint: String?
    }

    static func encode(_ bundle: String, endpoint: String? = nil, now: Date = Date()) throws -> String {
        guard bundle.utf8.count < 8192 else { throw URLError(.dataLengthExceedsMaximum) }
        let card = Wrapper(aurum_pairing:1, bundle:bundle, valid_until:Int64(now.timeIntervalSince1970) + 900, endpoint:endpoint)
        return prefix + (try JSONEncoder().encode(card)).base64EncodedString()
    }

    @MainActor
    init(_ raw: String, own: String, now: Date = Date()) throws {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard value.utf8.count <= 16384 else { throw URLError(.dataLengthExceedsMaximum) }
        modern = value.hasPrefix(Self.prefix)
        if modern {
            guard let bytes = Data(base64Encoded:String(value.dropFirst(Self.prefix.count))) else { throw URLError(.cannotParseResponse) }
            let card = try JSONDecoder().decode(Wrapper.self, from:bytes)
            let remaining = Double(card.valid_until) - now.timeIntervalSince1970
            guard card.aurum_pairing == 1, remaining > 0, remaining <= 960 else { throw URLError(.timedOut) }
            expires = Date(timeIntervalSince1970:Double(card.valid_until))
            bundle = card.bundle
            if let host = card.endpoint {
                guard host.utf8.count <= 255, host.hasPrefix("https://"),
                      host == AurumZeroPythonRelay.normalized(host),
                      host.utf8.allSatisfy({ $0 >= 33 && $0 < 127 }) else { throw URLError(.badURL) }
                endpoint = host
            } else { endpoint = nil }
        } else {
            bundle = value
            endpoint = nil
            expires = nil
        }
        guard bundle.utf8.count < 8192,
              let fields = try JSONSerialization.jsonObject(with:Data(bundle.utf8)) as? [String:Any],
              !modern || fields["protocol"] as? String == "aurum-iv/2",
              let id = fields["v_id"] as? String, !id.isEmpty, id != own, id.utf8.count <= 160,
              id.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw URLError(.cannotParseResponse) }
        reply = fields["domain_id"] != nil
        if reply {
            guard fields["intended_peer"] as? String == own, fields["one_time_key"] == nil else {
                throw URLError(.cannotParseResponse)
            }
        } else {
            guard fields["intended_peer"] == nil, fields["one_time_key"] is [String:Any] else {
                throw URLError(.cannotParseResponse)
            }
        }
        identity = id
        let display = fields["display_name"] as? String ?? "对方"
        name = String(display.filter { !$0.isNewline && !$0.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) }.prefix(60))
    }

    static func qr(_ code:String) -> CGImage? {
        guard !code.isEmpty, code.utf8.count <= 2100, let filter = CIFilter(name:"CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(code.utf8), forKey:"inputMessage")
        filter.setValue("M", forKey:"inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let full = image.extent.insetBy(dx:-4,dy:-4)
        let white = CIImage(color:CIColor(red:1,green:1,blue:1)).cropped(to:full)
        let scaled = image.composited(over:white).transformed(by:CGAffineTransform(scaleX:6,y:6))
        return CIContext().createCGImage(scaled,from:scaled.extent)
    }

    static func isCameraCode(_ text: String) -> Bool {
        text.hasPrefix(prefix) && text.utf8.count <= 16384
    }

    static func readImage(_ bytes: Data) throws -> String {
        guard bytes.count <= 12*1024*1024,
              let src = CGImageSourceCreateWithData(bytes as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:2048
              ] as CFDictionary),
              let reader = CIDetector(ofType:CIDetectorTypeQRCode,context:nil,options:[CIDetectorAccuracy:CIDetectorAccuracyHigh])
        else { throw URLError(.cannotDecodeContentData) }
        let codes = reader.features(in:CIImage(cgImage:image)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        guard codes.count == 1, let code = codes.first, code.hasPrefix(prefix) else { throw URLError(.cannotParseResponse) }
        return code
    }
}

public enum PairingEntry: String, Identifiable {
    case invite, receive, resume
    public var id:String { rawValue }
}

public struct ConnectionShortcut:View {
    @ObservedObject var relay:AurumZeroPythonRelay
    @State private var entry:PairingEntry?
    private let pendingOnly:Bool
    private let english:Bool
    public init(relay:AurumZeroPythonRelay, pendingOnly:Bool = false, english:Bool = false) {
        self.relay=relay; self.pendingOnly=pendingOnly; self.english=english
    }
    public var body:some View {
        let phase = relay.introduction
        let waiting = phase == .returnCode
        let done = phase == .finished
        if entry != nil || !pendingOnly || (!done && phase != .start) {
            Button { entry = .resume } label: {
                Label(phase == .start ? (english ? "Pair with someone" : "邀请或接受配对") :
                        waiting ? (english ? "Send your reply code" : "把回复码交给对方") :
                        done ? (english ? "Review your safety number" : "查看安全码与回复码") :
                        (english ? "Compare safety numbers" : "一起核对安全码"),
                      systemImage:waiting ? "arrowshape.turn.up.left" : "checkmark.shield")
                    .padding(.vertical,6)
            }.accessibilityIdentifier("pair.resume")
                .sheet(item:$entry) { item in
                    ConnectionSheet(relay:relay,entry:item,english:english)
                }
        }
    }
}

public struct ConnectionSheet:View {
    @ObservedObject var relay:AurumZeroPythonRelay
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var step:IntroductionStep
    @State private var previous:IntroductionStep = .receive
    @State private var share = ""
    @State private var legacy = ""
    @State private var qr:CGImage?
    @State private var raw = ""
    @State private var preview:PairingCard?
    @State private var hint = ""
    @State private var filePicker = false
    @State private var includeHost = false
    @State private var useHost = false
    @State private var generation = UUID()
    @State private var openedFor = ""
    @State private var number = ""
    @State private var readBack = false
    @State private var address = ""
    @State private var shareUntil = Date.distantPast
    @State private var importing = false
    @AccessibilityFocusState private var headingFocused:Bool
    @FocusState private var editing:Bool
    let english:Bool
    @State private var scanning = false
    @Environment(\.scenePhase) private var phase
    #if os(iOS)
    @State private var photo:PhotosPickerItem?
    #endif

    @MainActor public init(relay:AurumZeroPythonRelay,entry:PairingEntry,english:Bool) {
        self.relay=relay; self.english=english
        let current=relay.introduction
        let initial:IntroductionStep
        if current != .start { initial = current == .finished ? .compare : current }
        else { initial = entry == .invite ? .invite : entry == .receive ? .receive : .start }
        _step=State(initialValue:initial)
    }
    private func tr(_ zh:String,_ en:String)->String { english ? en : zh }
    private var accent:Color {
        scheme == .dark ? Color(red:0.91,green:0.80,blue:0.61) : Color(red:0.40,green:0.27,blue:0.09)
    }
    private var title:String {
        switch step {
        case .start: return tr("开始配对","Get started")
        case .invite: return tr("把邀请交给对方","Share your invitation")
        case .receive: return tr("收到配对码了吗？","Enter a pairing code")
        case .reply: return tr("输入对方的回复码","Enter their reply")
        case .confirm: return tr("确认是你认识的人","Check who’s here")
        case .returnCode: return tr("把回复码发回去","Send your reply")
        case .compare: return tr("一起核对安全码","Compare safety numbers")
        case .finished: return tr("已在本机确认一致","Confirmed on this device")
        }
    }
    public var body:some View {
        VStack(spacing:0) {
            HStack {
                if [.invite,.receive,.reply,.confirm].contains(step) {
                    Button { back() } label: { Label(tr("上一步","Back"),systemImage:"chevron.left").padding(.vertical,8) }
                        .accessibilityIdentifier("pair.back")
                }
                Spacer()
                Button(tr("关闭","Close")) { dismiss() }.padding(.vertical,8)
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("pair.close")
            }.buttonStyle(.plain).padding(.horizontal,22).padding(.vertical,8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        HStack(spacing:6) {
                            ForEach(1...3,id:\.self) { i in
                                Capsule().fill(i <= step.position ? accent : accent.opacity(0.20)).frame(width:30,height:3)
                            }
                            Text("\(step.position) / 3").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.accessibilityElement(children:.ignore)
                         .accessibilityLabel(tr("第 \(step.position) 步，共三步","Step \(step.position) of 3")).id("top")
                        Text(title).font(.system(.title,design:.serif).weight(.medium))
                            .accessibilityAddTraits(.isHeader).accessibilityFocused($headingFocused)
                        content
                        if !hint.isEmpty {
                            Label(hint,systemImage:"info.circle").font(.callout)
                                .fixedSize(horizontal:false, vertical:true).accessibilityIdentifier("pair.notice")
                        }
                    }.lineSpacing(3).frame(maxWidth:450,alignment:.leading).padding(.horizontal,24)
                        .padding(.bottom,30).frame(maxWidth:.infinity)
                }.onChange(of:step) { _ in
                    proxy.scrollTo("top",anchor:.top)
                    headingFocused=true
                    editing=false
                    hint=""
                    readBack=false
                }
            }
        }
        .background(WelcomeBackdrop()).tint(accent)
        #if os(macOS)
        .frame(width:520,height:558)
        #endif
        .onAppear {
            openedFor=relay.authVid; number=relay.safety ?? ""; address=relay.baseURL
            if step == .invite || step == .returnCode { generate() }
        }
        .onChange(of:relay.baseURL) { _ in
            if step == .invite || step == .returnCode { includeHost=false;generate() }
        }
        .onChange(of:relay.authVid) { id in if id != openedFor { dismiss() } }
        .onChange(of:relay.safety) { code in
            if (code ?? "") != number { dismiss() }
        }
        .onDisappear { generation=UUID() }
    }

    @ViewBuilder private var content:some View {
        switch step {
        case .start:
            Text(tr("选择一个人，建立你们的私人空间。","Choose one person to share your private space."))
            Button(tr("邀请对方","Invite someone")) { step = .invite; generate() }.buttonStyle(AurumPrimary())
            Button(tr("我收到配对码了","I have a code")) { step = .receive }.padding(.vertical,8)
        case .invite,.returnCode:
            outgoing
        case .receive,.reply:
            importPanel
        case .confirm:
            if let card=preview {
                Label(card.name.isEmpty ? tr("对方","Other person") : card.name,systemImage:"person.crop.circle")
                    .font(.title3.weight(.semibold))
                Text(card.reply ? tr("收到对方的回复。确认后，请一起核对安全码。","This is a reply. Compare numbers after confirming.") :
                     tr("接受邀请后，你需要将回复码交给对方。","After accepting, you will send a reply code back."))
                Text(tr("显示名称可以重复，请通过可信渠道确认邀请来自本人。","Names can be copied. Check the sender through a trusted channel."))
                    .foregroundStyle(.secondary)
                DisclosureGroup(tr("查看对方的通信标识","View public identifier")) {
                    Text(card.identity).font(.caption.monospaced()).textSelection(.enabled)
                }
                if !card.modern {
                    Text(tr("旧版配对码没有有效期，请确认来源。","This older code has no expiry. Check its origin."))
                }
                if let endpoint=card.endpoint, endpoint != relay.baseURL {
                    Text(endpoint).font(.callout.monospaced())
                    Toggle(tr("信任此消息服务并向它登记公开身份和设备标识","Trust this service and register my public identity and device ID"),isOn:$useHost)
                }
                Text(tr("默认沿用本机保存的消息服务。","Your saved message service is used by default.")).font(.callout)
                Button(card.reply ? tr("确认配对","Confirm pairing") : tr("接受并生成回复码","Accept and create a reply")) { bind(card) }
                    .buttonStyle(AurumPrimary()).accessibilityIdentifier("pair.confirm")
            }
        case .compare:
            comparison
        case .finished:
            Label(tr("你已确认两台设备显示相同的安全码。","You confirmed that both devices show the same number."),systemImage:"checkmark.circle")
            if relay.baseURL.isEmpty {
                Text(tr("还没有连接消息服务。两个人需要使用同一可信服务才能收发消息。","Both people need the same trusted service to exchange messages."))
                TextField(tr("消息服务的 HTTPS 地址","Service HTTPS address"),text:$address).textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                Text(tr("连接时会向该服务登记公开身份和设备标识。","Connecting registers your public identity and device ID with this service.")).font(.callout)
                Button(tr("保存并连接","Save and connect")) {
                    guard address.hasPrefix("https://"),AurumZeroPythonRelay.normalized(address) != nil else {
                        hint=tr("请填写可信的 HTTPS 根地址。","Enter a trusted HTTPS origin.");return
                    }
                    relay.configure(address)
                    hint=""
                }
            } else {
                Text(relay.status)
                if relay.awaitingHandshake {
                    Text(tr("正在等待对方连接。使用旧配对码时，请生成回复码的一方先发消息。","Waiting for the other device. For older codes the responder sends first."))
                }
            }
            Button(tr("完成","Done")) { dismiss() }.buttonStyle(AurumPrimary()).accessibilityIdentifier("pair.done")
        }
    }
    private var outgoing:some View {
        VStack(alignment:.leading,spacing:14) {
            Text(step == .invite ?
                 tr("私下把配对码发给对方，等对方接受后，在这里输入回复码。","Send your code privately. When they accept, enter their reply here.") :
                 tr("对方导入回复码后，你们会看到同一组安全码。","Once they import your reply you can compare safety numbers."))
            if relay.baseURL.hasPrefix("https://") {
                Toggle(tr("附上当前消息服务地址","Include the message service address"),isOn:$includeHost)
                    .onChange(of:includeHost) { _ in generate() }
            }
            if !share.isEmpty {
                TimelineView(.periodic(from:.now,by:1)) { clock in
                    if clock.date < shareUntil {
                        VStack(alignment:.leading,spacing:12) {
                            if let qr {
                                Image(decorative:qr,scale:1).interpolation(.none).resizable().scaledToFit()
                                    .frame(width:174,height:174).frame(maxWidth:.infinity)
                                    .accessibilityHidden(true)
                            }
                            HStack {
                                ShareLink(item:share) { Label(tr("分享","Share"),systemImage:"square.and.arrow.up") }
                                Button { copyCode() } label:{ Label(tr("复制配对码","Copy code"),systemImage:"doc.on.doc") }
                                    .accessibilityIdentifier("pair.copy")
                            }.buttonStyle(.bordered).controlSize(.large).frame(maxWidth:.infinity)
                            HStack(spacing:4) {
                                Text(tr("仅发给本人，有效至","Private code · valid until"))
                                Text(shareUntil,style:.time)
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(tr("此码已过期，请重新生成。","This code has expired. Create a new one."))
                    }
                }
            }
            if step == .invite {
                Button(tr("输入回复码","Enter reply")) { step = .reply; raw="" }
                    .buttonStyle(AurumPrimary()).accessibilityIdentifier("pair.enterReply")
            } else {
                Button(tr("已发回，去核对安全码","I sent it · compare numbers")) {
                    relay.rememberIntroduction(.compare,matching:number)
                    step = .compare
                }.buttonStyle(AurumPrimary()).accessibilityIdentifier("pair.sent")
            }
            Button(tr("重新生成配对码","Create a fresh code")) { generate() }.padding(.vertical,4)
            if !legacy.isEmpty {
                DisclosureGroup(tr("使用旧版客户端","Using an earlier version")) {
                    Text(tr("旧版公开码没有有效期。仅私下发给对方。","This older public code has no expiry. Only share it privately.")).font(.callout)
                    Text(legacy).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
    }

    static func grouped(_ number:String) -> String {
        guard number.count == 60, number.allSatisfy({ $0.isNumber }) else { return number }
        let digits=Array(number)
        return stride(from:0,to:60,by:5).map { String(digits[$0..<($0+5)]) }.joined(separator:" ")
    }

    private var comparison:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(tr("请当面或通过可信的通话逐组核对。两边全部一致，才勾选确认。","Compare every group in person or over a trusted call. Confirm only if both numbers match."))
            if !number.isEmpty {
                Text(Self.grouped(number)).font(.system(.title3,design:.monospaced).weight(.medium))
                    .textSelection(.enabled).multilineTextAlignment(.leading)
                    .fixedSize(horizontal:false,vertical:true).padding(16).frame(maxWidth:.infinity)
                    .background(accent.opacity(0.09),in:RoundedRectangle(cornerRadius:14))
                    .accessibilityIdentifier("pair.number")
                Toggle(tr("我已和对方核对，全部一致","We compared every group and they match"),isOn:$readBack)
                    .accessibilityIdentifier("pair.match")
                Button(tr("确认一致","Confirm match")) {
                    guard readBack, number == relay.safety, !number.isEmpty, openedFor == relay.authVid else { return }
                    relay.rememberIntroduction(.finished,matching:number)
                    step = .finished
                }.buttonStyle(AurumPrimary()).disabled(!readBack).opacity(readBack ? 1 : 0.55)
                    .accessibilityIdentifier("pair.verify")
            }
            Button(tr("数字不一致或无法核对","Numbers differ or are unavailable")) {
                readBack=false
                relay.rememberIntroduction(.compare,matching:number)
                hint=tr("请停止发送消息，重新确认对方身份和配对码。不要确认不一致的数字。","Stop sending messages. Recheck the sender and code. Never confirm a mismatch.")
            }
            Button(tr("对方还需要回复码","Share the reply again")) { step = .returnCode;generate() }
        }
    }

    private var cameraUnavailable: String {
        tr("无法使用相机，请检查权限或导入图片。","Camera unavailable. Check permission or import an image.")
    }

    private var importPanel:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(tr("粘贴文字，或导入一张配对二维码图片。预览后再决定是否接受。","Paste text or import a QR image. Preview before accepting."))
            TextField(tr("粘贴配对码","Paste code"),text:$raw)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($editing)
                .onSubmit { if !importing { inspect(raw) } }
                .accessibilityIdentifier("pair.code")
                .onChange(of:raw) { _ in generation=UUID();importing=false;hint="";preview=nil;useHost=false }
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            Button(tr("查看配对信息","Preview pairing")) { inspect(raw) }
                .buttonStyle(AurumPrimary()).disabled(importing)
                .accessibilityIdentifier("pair.preview")
            Button { filePicker=true } label:{ Label(tr("从文件导入二维码","Import QR image"),systemImage:"folder") }
            #if os(macOS) || (os(iOS) && !targetEnvironment(macCatalyst))
            Button {
                editing = false
                generation = UUID()
                let token = generation
                Task {
                    let allowed = await PairingScanner.permitted()
                    guard generation == token else { return }
                    if allowed { scanning = true }
                    else { hint = cameraUnavailable }
                }
            } label: { Label(tr("扫描配对码","Scan pairing QR"),systemImage:"qrcode.viewfinder") }
            .disabled(importing)
            .accessibilityIdentifier("pair.scan")
            .sheet(isPresented:$scanning) {
                #if os(macOS)
                PairingScanner(title:tr("将配对二维码放入画面中","Show the pairing QR to the camera"),
                               cancel:tr("取消","Cancel"), scanning:$scanning) { payload in
                    guard scanning else { return }
                    scanning = false
                    guard let payload else { hint = cameraUnavailable; return }
                    if PairingCard.isCameraCode(payload) { inspect(payload) }
                    else { hint = tr("未读取到配对码，请重试或导入图片。","No pairing code read. Retry or import an image.") }
                }
                #else
                NavigationStack {
                    PairingScanner { payload in
                        guard scanning else { return }
                        scanning = false
                        if let payload, PairingCard.isCameraCode(payload) { inspect(payload) }
                        else { hint = tr("未读取到配对码，请重试或导入图片。","No pairing code read. Retry or import an image.") }
                    }
                    .navigationTitle(tr("轻点配对二维码","Tap the pairing QR"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button(tr("取消","Cancel")) { scanning = false } }
                }
                #endif
            }
            .onChange(of:phase) { if $0 != .active { scanning = false } }
            #endif
            #if os(iOS)
            PhotosPicker(selection:$photo,matching:.images) { Label(tr("从相册选择","Choose photo"),systemImage:"photo") }
                .onChange(of:photo) { item in
                    guard let item else { return }
                    let token=generation
                    Task {
                        let bytes=try? await item.loadTransferable(type:Data.self)
                        guard token == generation, photo == item else { return }
                        photo=nil
                        if let bytes { decode { bytes } }
                        else { hint=tr("无法读取图片，请粘贴文字。","Couldn’t read this image. Paste the code instead.") }
                    }
                }
            #endif
            if importing { ProgressView() }
        }.fileImporter(isPresented:$filePicker,allowedContentTypes:[.image]) { result in
            guard let url = try? result.get() else { return }
            decode {
                let scoped=url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle=try FileHandle(forReadingFrom:url)
                defer { try? handle.close() }
                return try handle.read(upToCount:12*1024*1024+1) ?? Data()
            }
        }
    }

    private func back() {
        generation=UUID();importing=false;preview=nil;useHost=false
        switch step {
        case .confirm: step=previous
        case .reply: step = .invite;generate()
        default: step = .start; raw="";share="";qr=nil
        }
    }

    private func copyCode() {
        guard !share.isEmpty, Date() < shareUntil, openedFor == relay.authVid else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(share,forType:.string) else {
            hint=tr("无法复制，请改用分享。","Copy failed. Try Share.");return
        }
        #else
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:share]],options:[.expirationDate:shareUntil])
        #endif
        hint=tr("配对码已复制，请只发给对方。","Copied. Only send it to the other person.")
    }

    private func generate() {
        generation=UUID()
        let id=generation
        qr=nil;share="";legacy="";hint=""
        do {
            let now=Date()
            guard openedFor == relay.authVid else { throw URLError(.cancelled) }
            legacy=try relay.pairingCode()
            share=try PairingCard.encode(legacy,endpoint:includeHost ? relay.baseURL : nil,now:now)
            shareUntil=Date(timeIntervalSince1970:floor(now.timeIntervalSince1970)+900)
            let code=share
            Task {
                let image=await Task.detached { PairingCard.qr(code) }.value
                if id == generation { qr=image }
            }
        } catch { hint=tr("请先解锁私人空间，再重新生成。","Unlock your private space, then try again.") }
    }

    private func decode(_ read:@escaping @Sendable () throws -> Data) {
        generation=UUID()
        let id=generation
        importing=true
        Task {
            let result=await Task.detached { try? PairingCard.readImage(read()) }.value
            guard id == generation else { return }
            importing=false
            if let result { inspect(result) }
            else { hint=tr("请选择只含一个清晰配对码的图片。","Choose a clear image with just one pairing code.") }
        }
    }

    private func inspect(_ text:String) {
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            hint=tr("请先粘贴配对码，或选择一张二维码图片。","Paste a code or choose a QR image.")
            editing=true
            return
        }
        do {
            let card=try PairingCard(text,own:relay.authVid)
            guard step.accepts(reply:card.reply) else {
                hint=tr("这是邀请。请对方接受你的邀请后，发回回复码。","This is an invitation. Ask them to send a reply instead.");return
            }
            preview=card;useHost=false;previous=step;step = .confirm
        } catch let error as URLError where error.code == .timedOut {
            hint=tr("配对码已过期，请对方重新生成。","Code expired. Ask for a fresh code.")
        } catch {
            hint=tr("配对码无效或不属于这台设备。请检查是否复制完整。","This code is incomplete or belongs to another device.")
        }
    }

    private func bind(_ card:PairingCard) {
        guard openedFor == relay.authVid, relay.safety == nil else { dismiss();return }
        guard card.expires.map({ $0 > Date() }) ?? true else {
            hint=tr("配对码已过期，请返回并换一个新码。","Expired. Go back and enter a fresh code.");return
        }
        do {
            try relay.pair(card.bundle,bootstrap:card.modern && !card.reply)
            if useHost,let host=card.endpoint { relay.configure(host) }
            raw="";preview=nil;number=relay.safety ?? ""
            step=card.reply ? .compare : .returnCode
            relay.rememberIntroduction(step,matching:number)
            if !card.reply { generate() }
        } catch { hint=tr("无法配对，请检查配对码和当前身份后重试。","Couldn’t pair. Check the code and your identity, then retry.") }
    }
}
