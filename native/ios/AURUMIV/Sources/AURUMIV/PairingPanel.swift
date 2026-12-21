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

struct PairingPanel: View {
    @ObservedObject var relay:AurumZeroPythonRelay
    @Binding var address:String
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
    #if os(iOS)
    @State private var photo:PhotosPickerItem?
    #endif

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let safety = relay.safety {
                Label("已绑定 · 请通过可信渠道核对安全码",systemImage:"checkmark.shield").font(.headline)
                Text(safety).monospaced().textSelection(.enabled)
                if relay.awaitingHandshake {
                    Text("正在等待加密会话。双方需连接同一中继。旧版配对请由生成回复码的一方先发消息。").font(.callout)
                }
            }
            if relay.safety == nil {
                Text("建立私人连接").font(.headline)
                Text("分享邀请，收到回复后导入。若已收到对方邀请，请直接导入，再将回复分享给对方。").font(.callout)
                importPanel
            }
            DisclosureGroup(relay.safety == nil ? "我的邀请" : "分享回复码") {
                VStack(alignment:.leading,spacing:10) {
                    if relay.baseURL.hasPrefix("https://") {
                        Toggle("附上当前中继地址",isOn:$includeHost).onChange(of:includeHost) { _ in generate() }
                    }
                    if let qr {
                        Image(decorative:qr,scale:1).interpolation(.none).resizable().scaledToFit()
                            .frame(maxWidth:320).frame(maxWidth:.infinity)
                    }
                    if !share.isEmpty {
                        HStack {
                            ShareLink(item:share) { Label("分享配对码",systemImage:"square.and.arrow.up") }
                            Button("重新生成") { generate() }
                        }
                        Text("包含公开身份信息，请仅分享给对方。新版在生成后 15 分钟内接受，仍需核对安全码。").font(.caption)
                        DisclosureGroup("复制文字或使用旧版") {
                            Text(share).font(.caption.monospaced()).textSelection(.enabled)
                            Text("兼容旧版的公开码（无过期时间）").font(.caption.bold())
                            Text(legacy).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }.padding(.top,8)
            }
            if !hint.isEmpty { Text(hint).font(.callout).foregroundStyle(.secondary) }
        }
        .onAppear { generate() }
        .onChange(of:relay.baseURL) { _ in includeHost = false; generate() }
        .onChange(of:relay.safety) { _ in raw = ""; preview = nil; generate() }
        .onDisappear { generation = UUID() }
    }

    private var importPanel: some View {
        VStack(alignment:.leading,spacing:10) {
            TextField("粘贴邀请或回复码",text:$raw,axis:.vertical)
                .lineLimit(1...3).textFieldStyle(.roundedBorder)
                .onChange(of:raw) { _ in preview = nil; useHost = false }
            HStack {
                Button("预览") { inspect(raw) }.disabled(raw.isEmpty)
                Button("导入二维码图片") { filePicker = true }
                #if os(iOS)
                PhotosPicker("从照片选择",selection:$photo,matching:.images)
                    .onChange(of:photo) { item in
                        guard let item else { return }
                        Task {
                            defer { photo = nil }
                            if let bytes = try? await item.loadTransferable(type:Data.self) {
                                decode { bytes }
                            } else { hint = "无法读取图片，请改用文字码。" }
                        }
                    }
                #endif
            }
            .fileImporter(isPresented:$filePicker,allowedContentTypes:[.image]) { result in
                guard let url = try? result.get() else { return }
                decode {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let handle = try FileHandle(forReadingFrom:url)
                    defer { try? handle.close() }
                    return try handle.read(upToCount:12*1024*1024+1) ?? Data()
                }
            }
            if let card = preview {
                Text(card.reply ? "回复 · \(card.name)" : "邀请 · \(card.name)").bold()
                Text(card.identity).font(.caption.monospaced()).textSelection(.enabled)
                if let endpoint = card.endpoint, endpoint != relay.baseURL {
                    Text(endpoint).font(.caption.monospaced())
                    Toggle("信任并使用这个中继，向其登记公开身份和设备标识",isOn:$useHost)
                }
                Text("请核实对方身份。绑定后会使用已保存的中继。").font(.caption)
                Button(card.reply ? "确认绑定" : "确认绑定并生成回复") { bind(card) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func generate() {
        generation = UUID()
        let id = generation
        qr = nil
        share = ""
        legacy = ""
        do {
            legacy = try relay.pairingCode()
            share = try PairingCard.encode(legacy,endpoint:includeHost ? relay.baseURL : nil)
            let code = share
            Task {
                let image = await Task.detached { PairingCard.qr(code) }.value
                if id == generation { qr = image }
            }
        } catch { hint = "无法生成配对码，请确认私人空间已解锁。" }
    }

    private func decode(_ read:@escaping @Sendable () throws -> Data) {
        let id = generation
        preview = nil
        useHost = false
        Task {
            let result = await Task.detached { try? PairingCard.readImage(read()) }.value
            guard id == generation else { return }
            if let result { inspect(result) } else { hint = "请选取仅含一张 AURUM 配对码的清晰图片。" }
        }
    }

    private func inspect(_ text:String) {
        do {
            preview = try PairingCard(text,own:relay.authVid)
            hint = ""
        } catch {
            preview = nil
            hint = "无法识别、已过期或不是给此设备的配对码，请重新获取。"
        }
        useHost = false
    }

    private func bind(_ card:PairingCard) {
        guard card.expires.map({ $0 > Date() }) ?? true else {
            preview = nil
            hint = "配对码已过期，请重新获取。"
            return
        }
        do {
            try relay.pair(card.bundle, bootstrap:card.modern && !card.reply)
            if useHost, let host = card.endpoint {
                address = host
                relay.configure(host)
            }
            raw = ""
            preview = nil
            hint = card.reply ? "请核对安全码，等待会话建立。" : "请展开“分享回复码”，将回复交给对方。"
            generate()
        } catch { hint = "无法绑定，请核对配对码和当前身份。" }
    }
}
