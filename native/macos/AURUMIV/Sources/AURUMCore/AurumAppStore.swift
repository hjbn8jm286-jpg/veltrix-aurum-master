import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Central @MainActor SwiftUI state & ViewModel for the native macOS AURUM IV client.
/// Connects strictly to real business & cryptographic engines via zero-socket stdio JSON-RPC IPC.
@MainActor
public final class AurumAppStore: ObservableObject {
    public static let shared: AurumAppStore = {
        let env = ProcessInfo.processInfo.environment
        if let path = env["AURUM_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            return AurumAppStore(dataDirectory: URL(fileURLWithPath: expanded, isDirectory: true))
        }
        return AurumAppStore()
    }()

    // Navigation & UI state (Strictly 4 main tabs in VITA; OPERA has its own tabs)
    @Published public var selectedTab: AurumMainTab = .chat
    @Published public var selectedOperaTab: AurumOperaTab = .work
    @Published public var isBooting: Bool = true
    @Published public var isLocked: Bool = false
    @Published public var biometricLockEnabled: Bool = false
    @Published public var appearanceMode: AurumAppearanceMode = .dark
    @Published public var highContrast: Bool = false
    @Published public var statusBanner: String?
    @Published public var errorMessage: String?

    // CONFLUENTIA dual-mode (VITA / OPERA) — not Hybrid/Zero-Python
    @Published public var productMode: AurumProductMode? = nil
    @Published public var defaultProductMode: AurumProductMode? = .vita
    @Published public var rememberProductMode: Bool = true
    @Published public var needsModeChooser: Bool = true
    @Published public var operaWorks: [AurumOperaWorkItem] = []
    @Published public var operaDocs: [AurumOperaDocItem] = []
    @Published public var operaTasks: [AurumOperaTaskItem] = []
    @Published public var operaMeta: [String: String] = [:]
    public var operaStore: OperaLocalStore?
    public var operaEngine: OperaEngine?
    public var timeCapsuleStore: AurumTimeCapsuleStore?
    @Published public var operaLastInvoke: String = ""
    @Published public var operaSurfaceLine: String = ""

    // Real Core State
    @Published public var identity: AurumIdentity?
    @Published public var bindingStatus: AurumBindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
    @Published public var aurumDomain: AurumDomainInfo?
    @Published public var safetyNumber: String = ""
    @Published public var safetyVerified: Bool = false
    @Published public var messages: [AurumMessage] = []
    @Published public var letters: [AurumLetter] = []
    @Published public var timeCapsules: [AurumTimeCapsule] = []
    @Published public var memories: [AurumMemoryItem] = []
    @Published public var devices: [AurumDevice] = []
    @Published public var quietPrefs: AurumQuietPrefs = AurumQuietPrefs()
    @Published public var bookEligibility: AurumBookEligibility = AurumBookEligibility(
        unlocked: false,
        reason: "建立 1:1 唯一连接满一个自然年后解锁一键纪念书。个人数据导出永不受限。",
        daysRemaining: nil,
        nextMilestoneUtc: nil,
        unlockedEditions: []
    )
    @Published public var bookTemplates: [AurumBookTemplate] = []
    @Published public var activeBookDraftId: String?
    @Published public var lastBookExport: AurumBookExportResult?
    @Published public var collabNotes: [AurumCollabNote] = []
    @Published public var collabEvents: [AurumCollabEvent] = []
    @Published public var collabTodos: [AurumCollabTodo] = []
    @Published public var paymentBannerText: String = "模拟测试模式（未接入真实支付渠道）"
    @Published public var paymentEntryCount: Int = 0
    @Published public var rtcSession: AurumRTCSession?
    @Published public var diagnosticsJSON: String = "{}"
    @Published public var latestInvite: AurumInvite?
    @Published public var activeLocationShareId: String?

    // Chat compose helpers
    @Published public var replyingTo: AurumMessage?
    @Published public var editingMessage: AurumMessage?

    public let ipc: CoreIPCClient
    /// Stable product root. `dataDirectory` becomes `vaultRoot/modes/{vita|opera}` after boot.
    public private(set) var vaultRoot: URL
    public internal(set) var dataDirectory: URL
    public internal(set) var nativeRelay = AurumZeroPythonRelay()
    @Published public private(set) var readSent = Set<String>()
    private var endpointOverride: String?
    public private(set) var rustBridge: AurumRustBridge?
    @Published public var activeCoreBackend: String = "rust-xcframework-zero-python"
    @Published public var zeroPythonMode: Bool = false
    @Published public var language: AurumLanguage = {
        let raw = UserDefaults.standard.string(forKey: AurumLanguage.defaultsKey) ?? AurumLanguage.zh.rawValue
        return AurumLanguage(rawValue: raw) ?? .zh
    }()

    public func setLanguage(_ language: AurumLanguage) {
        self.language = language
        UserDefaults.standard.set(language.rawValue, forKey: AurumLanguage.defaultsKey)
    }

    public init(ipc: CoreIPCClient = CoreIPCClient(), dataDirectory: URL? = nil) {
        self.ipc = ipc
        if let dir = dataDirectory {
            self.dataDirectory = dir
        } else if let path = ProcessInfo.processInfo.environment["AURUM_DATA_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            self.dataDirectory = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.dataDirectory = base.appendingPathComponent("AURUM-IV", isDirectory: true)
        }
        self.vaultRoot = self.dataDirectory
        loadPersistedUIPrefs()
        isLocked = biometricLockEnabled
        loadProductModePrefs()
    }

    /// Re-bind vault root from env immediately before boot (GUI launchers can delay env visibility).
    public func applyLaunchEnvironmentDataDirectoryIfNeeded() {
        guard let path = ProcessInfo.processInfo.environment["AURUM_DATA_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        if url.path != vaultRoot.path {
            vaultRoot = url
            dataDirectory = url
        }
    }

    public var isBound: Bool { bindingStatus.bound && bindingStatus.binding != nil }

    public var peerDisplayName: String {
        bindingStatus.binding?.peerDisplayName ?? bindingStatus.binding?.peerVid ?? "唯一连接"
    }

    public var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    // MARK: - Lifecycle

    public func boot(
        passphraseOverride: String? = nil,
        displayName: String = NSFullUserName().isEmpty ? "Traveler" : NSFullUserName(),
        relayURL: String? = nil,
        fastKDF: Bool = false,
        preferZeroPython: Bool = false,
        productModeOverride: AurumProductMode? = nil
    ) async {
        isBooting = true
        errorMessage = nil
        endpointOverride = relayURL ?? ProcessInfo.processInfo.environment["AURUM_RELAY_URL"]
        let mode = productModeOverride ?? productMode ?? .vita
        if productMode == nil { productMode = mode }
        dataDirectory = vaultDirectory(for: mode)
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            // Boot marker for dual-instance / demo diagnostics (safe to ignore).
            let marker: [String: String] = [
                "data_dir": dataDirectory.path,
                "product_mode": mode.rawValue,
                "relay_configured": endpointOverride == nil ? "no" : "yes",
                "zero_python": "\(preferZeroPython || ProcessInfo.processInfo.environment["AURUM_ZERO_PYTHON"] == "1")",
            ]
            if let raw = try? JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys]) {
                try? raw.write(to: dataDirectory.appendingPathComponent(".aurum_boot_marker.json"), options: .atomic)
            }
            let secret: String
            if let override = passphraseOverride {
                secret = override
            } else {
                secret = try KeychainManager.loadOrCreateVaultSecret(forMode: mode)
            }
            let deviceLabel = Host.current().localizedName ?? "macOS Native"
            let forceRustEnv = ProcessInfo.processInfo.environment["AURUM_ZERO_PYTHON"] == "1"

            // Existing hybrid vaults must retain their original backend and identity.
            let env = ProcessInfo.processInfo.environment
            let freshNative = mode == .vita && env["AURUM_FORCE_HYBRID"] != "1"
                && env["AURUM_DATA_DIR"] == nil && !FileManager.default.fileExists(atPath: dataDirectory.appendingPathComponent("device").path)
                && !FileManager.default.fileExists(atPath: dataDirectory.appendingPathComponent("relay").path)
            if preferZeroPython || forceRustEnv || freshNative {
                try await bootEmbeddedRustCore(secret: secret, displayName: displayName, deviceLabel: deviceLabel)
                selectedTab = .chat
                isBooting = false
                return
            }

            let effectiveRelay = relayURL ?? ProcessInfo.processInfo.environment["AURUM_RELAY_URL"]
            let forceHybrid = ProcessInfo.processInfo.environment["AURUM_FORCE_HYBRID"] == "1"
                || ProcessInfo.processInfo.environment["AURUM_DATA_DIR"] != nil
            do {
                let snap = try await ipc.start(
                    passphrase: secret,
                    dataDir: dataDirectory,
                    displayName: displayName,
                    deviceLabel: deviceLabel,
                    relayURL: effectiveRelay,
                    fastKDF: fastKDF
                )
                zeroPythonMode = false
                activeCoreBackend = "hybrid-stdio-ipc+rust-xcframework"
                applySnapshot(snap)
            } catch {
                // Demo / multi-instance vaults must not silently fall back to an empty Rust core.
                if forceHybrid {
                    throw error
                }
                // Zero-Python resilience: if host Python runtime is absent, seamlessly run on
                // statically linked Rust AurumCoreFFI.xcframework (vodozemac 0.12 Olm + AES-256-GCM).
                try await bootEmbeddedRustCore(secret: secret, displayName: displayName, deviceLabel: deviceLabel)
            }
            // Bound users land directly on Chat (Chapter 4.1)
            selectedTab = .chat
            _ = ensureTimeCapsuleStore()
            reloadTimeCapsules()
            mergeCapsulesIntoLetters()
            isBooting = false
        } catch {
            errorMessage = error.localizedDescription
            isBooting = false
        }
    }

    private func bootEmbeddedRustCore(secret: String, displayName: String, deviceLabel: String) async throws {
        let stateFile = dataDirectory.appendingPathComponent("aurum_rust_state.enc")
        let bridge = try AurumRustBridge(
            stateFile: stateFile,
            passphrase: secret,
            displayName: displayName,
            deviceLabel: deviceLabel
        )
        self.rustBridge = bridge
        self.zeroPythonMode = true
        self.activeCoreBackend = "rust-xcframework-zero-python"
        let snap = try await bridge.invoke(op: "core.snapshot")
        applyRustSnapshot(snap, fallbackDeviceLabel: deviceLabel)
        await configureZeroPythonRelayIfNeeded(bridge: bridge)
    }

    func configureZeroPythonRelayIfNeeded(bridge: AurumRustBridge) async {
        guard productMode == .vita else { return }
        do {
            try nativeRelay.attach(root:dataDirectory,endpoint:endpointOverride,engine:{ op,args in
                try bridge.invokeSync(op:op,args:args)
            },refresh:{ [weak self] in
                guard let self, self.rustBridge === bridge,
                      let snap = try? bridge.invokeSync(op:"core.snapshot") else { return }
                self.applyRustSnapshot(snap,fallbackDeviceLabel:"Mac")
            })
        } catch { errorMessage = "无法初始化私人连接" }
    }

    func applyRustSnapshot(_ snap: [String: Any], fallbackDeviceLabel: String) {
        let formatter = ISO8601DateFormatter()
        if let idObj = snap["identity"] as? [String: Any] {
            let vid = (idObj["v_id"] as? String) ?? "vid_rust"
            let name = (idObj["display_name"] as? String) ?? "Traveler"
            let deviceId = (snap["devices"] as? [[String: Any]])?.first?["device_id"] as? String
                ?? "rust_\(vid.prefix(10))"
            self.identity = AurumIdentity(
                vid: vid,
                displayName: name,
                deviceId: deviceId,
                deviceLabel: fallbackDeviceLabel
            )
        }
        if let bObj = snap["binding"] as? [String: Any], (bObj["bound"] as? Bool) == true {
            let relId = (bObj["relationship_id"] as? String) ?? ""
            let peerVid = (bObj["peer_vid"] as? String) ?? ""
            let peerName = bObj["peer_name"] as? String
            let boundAt: String? = {
                if let s = bObj["bound_at"] as? String { return s }
                if let n = bObj["bound_at"] as? NSNumber {
                    return formatter.string(from: Date(timeIntervalSince1970: n.doubleValue))
                }
                return nil
            }()
            self.bindingStatus = AurumBindingStatus(
                bound: true,
                binding: AurumBinding(relationshipId: relId, peerVid: peerVid, peerDisplayName: peerName, boundAt: boundAt),
                pendingInvites: []
            )
            self.safetyNumber = (bObj["safety_number"] as? String) ?? ""
            self.aurumDomain = AurumDomainInfo(
                domainSlug: bObj["domain_id"] as? String,
                vosPrivateUri: bObj["aurum_domain_uri"] as? String,
                vmailPrivateDomain: nil,
                myVmailAddress: bObj["self_private_email"] as? String,
                peerVmailAddress: bObj["peer_private_email"] as? String,
                customAlias: bObj["domain_alias"] as? String,
                pendingCustomAlias: nil,
                publicDnsDeployed: false
            )
        } else {
            self.bindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
            self.safetyNumber = ""
            self.aurumDomain = nil
        }

        readSent = Set(snap["read_sent"] as? [String] ?? [])
        let states = snap["delivery"] as? [String:String] ?? [:]
        if let msgs = snap["messages"] as? [[String: Any]] {
            self.messages = msgs.compactMap { m in
                guard let msgId = m["msg_id"] as? String, states[msgId] != "device" else { return nil }
                let ts: String? = {
                    if let s = m["created_at"] as? String { return s }
                    if let n = m["timestamp"] as? NSNumber {
                        return formatter.string(from: Date(timeIntervalSince1970: n.doubleValue))
                    }
                    return nil
                }()
                let attDesc: AurumAttachmentDescriptor? = {
                    guard let att = m["attachment"] as? [String: Any] else { return nil }
                    return AurumAttachmentDescriptor(
                        attachmentId: att["attachment_id"] as? String,
                        filename: att["filename"] as? String,
                        mimeType: att["mime_type"] as? String,
                        sizeBytes: att["size_bytes"] as? Int,
                        chunked: att["part_count"] != nil,
                        chunkCount: att["part_count"] as? Int
                    )
                }()
                return AurumMessage(
                    msgId: msgId,
                    direction: m["direction"] as? String ?? "out",
                    kind: attDesc != nil ? "file" : ((m["kind"] as? String) ?? "text"),
                    text: (m["text"] as? String) ?? (m["body"] as? String),
                    caption: nil,
                    quotePreview: nil,
                    replyTo: m["reply_to"] as? String,
                    createdAt: ts,
                    deliveryState: states[msgId] ?? "local",
                    edited: m["edited"] as? Bool ?? false,
                    recalled: m["recalled"] as? Bool ?? false,
                    favorited: m["starred"] as? Bool ?? false,
                    reactions: m["reactions"] as? [String: String],
                    attachment: attDesc
                )
            }
        }

        if let lts = snap["letters"] as? [[String: Any]] {
            self.letters = lts.compactMap { l in
                guard let lid = l["letter_id"] as? String else { return nil }
                let created: String? = {
                    if let s = l["created_at"] as? String { return s }
                    if let n = l["created_at"] as? NSNumber {
                        return formatter.string(from: Date(timeIntervalSince1970: n.doubleValue))
                    }
                    return nil
                }()
                return AurumLetter(
                    letterId: lid,
                    title: (l["title"] as? String) ?? (l["subject"] as? String),
                    body: l["body"] as? String,
                    stationery: "ivory_parchment",
                    senderName: l["from_addr"] as? String,
                    direction: l["direction"] as? String,
                    createdAt: created,
                    unlockAt: nil,
                    isCapsule: false,
                    locked: false
                )
            }
        }

        if let mems = snap["memories"] as? [[String: Any]] {
            self.memories = mems.compactMap { m in
                let mid = (m["memory_id"] as? String) ?? (m["entry_id"] as? String)
                guard let id = mid else { return nil }
                let created: String? = {
                    if let s = m["created_at"] as? String { return s }
                    if let n = m["created_at"] as? NSNumber {
                        return formatter.string(from: Date(timeIntervalSince1970: n.doubleValue))
                    }
                    return nil
                }()
                return AurumMemoryItem(
                    memoryId: id,
                    title: m["title"] as? String ?? "私人回忆",
                    story: (m["story"] as? String) ?? (m["body"] as? String) ?? "",
                    memoryType: (m["memory_type"] as? String) ?? (m["category"] as? String),
                    memoryDate: m["memory_date"] as? String,
                    createdAt: created,
                    authorName: nil,
                    starred: m["starred"] as? Bool ?? false,
                    version: 1,
                    likesCount: 0,
                    commentsCount: (m["comments"] as? [Any])?.count ?? 0,
                    isArchiveEntry: false
                )
            }
        }

        if let devs = snap["devices"] as? [[String: Any]] {
            self.devices = devs.compactMap { d in
                let did = d["device_id"] as? String
                guard let id = did else { return nil }
                let active = (d["active"] as? Bool ?? true) && (d["status"] as? String ?? "active") == "active"
                return AurumDevice(
                    deviceId: id,
                    deviceLabel: (d["label"] as? String) ?? (d["device_label"] as? String) ?? fallbackDeviceLabel,
                    status: active ? "active" : "revoked"
                )
            }
        }

        if let notes = snap["notes"] as? [[String: Any]] {
            self.collabNotes = notes.compactMap { n in
                guard let nid = n["note_id"] as? String else { return nil }
                return AurumCollabNote(
                    noteId: nid,
                    title: n["title"] as? String ?? "",
                    content: n["content"] as? String ?? "",
                    version: 1,
                    updatedAt: nil
                )
            }
        }

        collabEvents = (snap["events"] as? [[String:Any]] ?? []).compactMap { row in
            guard let id = row["event_id"] as? String, let date = row["date_iso"] as? String else { return nil }
            return AurumCollabEvent(eventId:id,title:row["title"] as? String ?? "",eventDate:date,notes:row["notes"] as? String)
        }
        collabTodos = (snap["todos"] as? [[String:Any]] ?? []).compactMap { row in
            guard let id = row["todo_id"] as? String else { return nil }
            return AurumCollabTodo(todoId:id,title:row["title"] as? String ?? "",completed:row["done"] as? Bool == true,dueDate:nil)
        }

        if let book = snap["book"] as? [String: Any] {
            let unlocked = (book["unlocked"] as? Bool) ?? false
            self.bookEligibility = AurumBookEligibility(
                unlocked: unlocked,
                reason: (book["reason"] as? String) ?? (unlocked
                    ? "已满一个自然年，纪念书生成器已解锁。"
                    : "建立 1:1 唯一连接满一个自然年后解锁一键纪念书。个人数据导出永不受限。"),
                daysRemaining: book["days_remaining"] as? Int,
                nextMilestoneUtc: book["next_milestone_utc"] as? String,
                unlockedEditions: []
            )
        }

        if let settings = snap["settings"] as? [String: Any] {
            quietPrefs.quietMode = settings["quiet_mode"] as? Bool ?? quietPrefs.quietMode
            quietPrefs.readReceiptsEnabled = settings["read_receipts"] as? Bool ?? quietPrefs.readReceiptsEnabled
            if let theme = settings["theme"] as? String {
                quietPrefs.mode = theme
                if theme == "light" { appearanceMode = .light }
                else if theme == "system" { appearanceMode = .system }
                else { appearanceMode = .dark }
            }
            if let qh = settings["quiet_hours"] as? [String: Any] {
                quietPrefs.quietHours.enabled = qh["enabled"] as? Bool ?? quietPrefs.quietHours.enabled
                if let start = qh["start"] as? String { quietPrefs.quietHours.start = start }
                if let end = qh["end"] as? String { quietPrefs.quietHours.end = end }
            }
        }

        paymentBannerText = "模拟测试模式（未接入真实支付渠道）· 核心 \(snap["core_impl"] as? String ?? "rust")"

        // Never expose the full native vault, file keys or correspondence in the diagnostics UI.
        let health: [String:Any] = [
            "backend":activeCoreBackend,"pending_count":snap["pending_count"] as? Int ?? 0,
            "bound":isBound,"production_clearance":false
        ]
        if let data = try? JSONSerialization.data(withJSONObject: health, options: [.prettyPrinted, .sortedKeys]),
           let jsonStr = String(data: data, encoding: .utf8) {
            self.diagnosticsJSON = jsonStr
        }
    }

    public func shutdown() {
        nativeRelay.stop()
        diagnosticsJSON = "{}"
        ipc.stop()
        rustBridge?.close()
        rustBridge = nil
    }

    public func syncNow() async {
        do {
            if zeroPythonMode {
                await nativeRelay.sync()
            }
            try await refreshFromActiveCore()
            showBanner(zeroPythonMode ? nativeRelay.status : "已同步")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func refreshSnapshot() async {
        do {
            try await refreshFromActiveCore()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func lockApp() {
        nativeRelay.mirror.stop()
        isLocked = true
    }

    public func unlockWithBiometrics() async {
        let res = await KeychainManager.authenticateOwner()
        switch res {
        case .success:
            isLocked = false
        case .failure(let err):
            errorMessage = err.localizedDescription
        }
    }

    // MARK: - Unique Binding & AURUM DOMAIN

    public func createInvite(ttlHours: Int = 24) async {
        do {
            let res = try await coreInvoke(method: "binding.invite", params: ["ttl_hours": ttlHours])
            if let decoded = decodeJSON(AurumInvite.self, from: res) {
                latestInvite = decoded
            }
            await refreshSnapshot()
            showBanner("已生成 1:1 唯一连接邀请码")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func acceptInvite(code: String, token: String) async {
        do {
            _ = try await coreInvoke(method: "binding.accept", params: ["invite_code": code.trimmingCharacters(in: .whitespacesAndNewlines), "invite_token": token.trimmingCharacters(in: .whitespacesAndNewlines)])
            await refreshSnapshot()
            showBanner("已接受邀请，等待对方主动确认")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func confirmInvite(inviteId: String, expectedInviteeVid: String?) async {
        do {
            var p: [String: Any] = ["invite_id": inviteId]
            if let v = expectedInviteeVid, !v.isEmpty { p["expected_invitee_vid"] = v }
            _ = try await coreInvoke(method: "binding.confirm", params: p)
            await refreshSnapshot()
            selectedTab = .chat
            showBanner("唯一连接已建立，专属私人域已自动创建")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func unbindRelationship() async {
        do {
            _ = try await coreInvoke(method: "binding.unbind")
            await AurumCallMediaBridge.shared.stop()
            await AurumScreenCapture.shared.stop()
            rtcSession = nil
            latestInvite = nil
            await refreshSnapshot()
            showBanner("已独立解除绑定，旧专属域已永久退役")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func proposeCustomDomainAlias(_ alias: String) async {
        do {
            _ = try await coreInvoke(method: "domain.propose_alias", params: ["alias": alias])
            await refreshSnapshot()
            showBanner("已提议自定义专属域名，需对方确认后生效")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func confirmCustomDomainAlias() async {
        do {
            _ = try await coreInvoke(method: "domain.confirm_alias")
            await refreshSnapshot()
            showBanner("自定义专属域名已双方确认生效")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Chat

    @discardableResult public func sendTextMessage(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            if let editing = editingMessage {
                _ = try await coreInvoke(method: "chat.edit", params: ["msg_id": editing.msgId, "new_text": trimmed])
                editingMessage = nil
                showBanner("消息已编辑")
            } else {
                var outgoing = trimmed
                if zeroPythonMode, let original = replyingTo, original.recalled != true {
                    let excerpt = (original.text ?? original.attachment?.filename ?? "消息")
                        .split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ").prefix(120)
                    outgoing = "> \(excerpt)\n\n\(trimmed)"
                }
                var p: [String: Any] = ["text": outgoing]
                if let r = replyingTo { p["reply_to"] = r.msgId }
                _ = try await coreInvoke(method: "chat.send_text", params: p)
                replyingTo = nil
            }
            await refreshSnapshot()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func recallMessage(_ msgId: String) async {
        do {
            _ = try await coreInvoke(method: "chat.recall", params: ["msg_id": msgId])
            await refreshSnapshot()
            showBanner("已撤回（无法删除对方此前已保存或截图的内容）")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleFavoriteMessage(_ msg: AurumMessage) async {
        do {
            _ = try await coreInvoke(method: "chat.favorite", params: ["msg_id": msg.msgId, "favorited": !(msg.favorited ?? false)])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func reactToMessage(_ msgId: String, emoji: String) async {
        do {
            _ = try await coreInvoke(method: "chat.react", params: ["msg_id": msgId, "emoji": emoji])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteLocalMessage(_ msgId: String) async {
        do {
            _ = try await coreInvoke(method: "chat.delete_local", params: ["msg_id": msgId])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func sendFileAttachment(url: URL, caption: String = "") async {
        do {
            _ = try await coreInvoke(method: "chat.send_file", params: ["file_path": url.path, "caption": caption])
            await refreshSnapshot()
            showBanner(zeroPythonMode ? "附件已加入发件箱" : "加密附件已发送：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func downloadAttachment(msgId: String, outputDir: URL? = nil) async -> URL? {
        do {
            var params: [String: Any] = ["msg_id": msgId]
            if let dir = outputDir { params["output_dir"] = dir.path }
            let res = try await coreInvoke(method: "chat.download_attachment", params: params)
            if let path = res["saved_path"] as? String {
                return URL(fileURLWithPath: path)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        return nil
    }

    // MARK: - Letters (V-Mail Private)

    public func sendLetter(title: String, body: String, stationery: String = "ivory_parchment", deliverAtISO: String? = nil) async {
        do {
            var p: [String: Any] = ["title": title, "body": body, "stationery": stationery]
            if let d = deliverAtISO, !d.isEmpty { p["deliver_at"] = d }
            _ = try await coreInvoke(method: "letters.send", params: p)
            await refreshSnapshot()
            if zeroPythonMode {
                showBanner(deliverAtISO == nil ? "已加入加密发件箱" : "未来书信仅保存在本机")
            } else {
                showBanner(deliverAtISO == nil ? "私人书信已通过 V-Mail Private 寄出" : "未来书信已设定定时投递（非密码学时间锁）")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func saveLetterDraft(title: String, body: String) async {
        do {
            _ = try await coreInvoke(method: "letters.save_draft", params: ["title": title, "body": body])
            await refreshSnapshot()
            showBanner("书信草稿已保存在独立私人域")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func saveLetterToMemory(title: String, body: String) async {
        do {
            _ = try await coreInvoke(method: "letters.save_to_memory", params: ["title": title, "body": body])
            await refreshSnapshot()
            showBanner(aurumText(language, "书信已珍藏到回忆", "Letter saved to memory"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Memory & LIBER MEMORIAE

    public func publishMemory(title: String, body: String, kind: String = "story", date: String, mediaURLs: [URL] = [], stripExif: Bool = true, star: Bool = false) async {
        do {
            _ = try await coreInvoke(method: "memory.publish", params: [
                "title": title,
                "body": body,
                "kind": kind,
                "memory_date": date,
                "media_paths": mediaURLs.map(\.path),
                "strip_exif": stripExif,
                "star": star,
            ])
            await refreshSnapshot()
            showBanner(aurumText(language, "已发布到私人回忆", "Published to private memory"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Deterministic dual-star map for the active binding (Apple + Python seed-compatible).
    public func currentConstellation() -> AurumConstellation.Map {
        guard isBound,
              let binding = bindingStatus.binding,
              let me = identity else {
            return .unbound
        }
        let starred = memories
            .filter { $0.starred == true }
            .map {
                AurumConstellation.StarredMemory(
                    memoryId: $0.memoryId,
                    title: $0.title,
                    memoryDate: $0.memoryDate,
                    memoryType: $0.memoryType
                )
            }
        return AurumConstellation.build(
            relationshipId: binding.relationshipId,
            localVid: me.vid,
            peerVid: binding.peerVid,
            localDisplayName: me.displayName,
            peerDisplayName: peerDisplayName,
            starred: starred
        )
    }

    public func toggleMemoryStar(_ item: AurumMemoryItem) async {
        do {
            var p: [String: Any] = ["memory_id": item.memoryId, "starred": !(item.starred ?? false)]
            if item.isArchiveEntry == true { p["archive_entry_id"] = item.memoryId }
            _ = try await coreInvoke(method: "memory.toggle_star", params: p)
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func commentOnMemory(entryId: String, body: String) async {
        do {
            _ = try await coreInvoke(method: "memory.comment", params: ["entry_id": entryId, "body": body])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func exportPersonalData(to url: URL) async {
        do {
            if zeroPythonMode, let bridge = rustBridge {
                let exp = try await bridge.invoke(op: "memory.export")
                let data = try JSONSerialization.data(withJSONObject: exp, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: url, options: .atomic)
                showBanner(aurumText(language, "个人数据已由核心直接导出（无脚本、不受一年限制）：\(url.lastPathComponent)", "Personal data exported by the core (no script, not limited to one year): \(url.lastPathComponent)"))
                return
            }
            _ = try await coreInvoke(method: "memory.export_personal", params: ["output_path": url.path])
            showBanner("个人数据已导出（永不受一年纪念书限制）：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func generateAndExportCommemorativeBook(
        title: String,
        preface: String,
        templateId: String,
        pageSize: String = "A5",
        acknowledgeUnencrypted: Bool
    ) async {
        do {
            let draft = try await coreInvoke(method: "book.generate_draft", params: [
                "title": title,
                "preface": preface,
                "template_id": templateId,
                "page_size": pageSize,
            ])
            if let bid = draft["book_id"] as? String {
                activeBookDraftId = bid
                let exp = try await coreInvoke(method: "book.export_print_bundle", params: [
                    "book_id": bid,
                    "page_size": pageSize,
                    "acknowledge_unencrypted_export": acknowledgeUnencrypted,
                ])
                if let decoded = decodeJSON(AurumBookExportResult.self, from: exp) {
                    lastBookExport = decoded
                    showBanner(aurumText(language, "纪念书的印刷文件与电子书已生成", "Print file and ebook for the memorial book are ready"))
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - RTC (V-Lens 1:1 Private Call Bridge)

    public func startPrivateCall(video: Bool) async {
        guard InternetCall.shared.current == nil, !InternetCall.shared.waiting else { return }
        do {
            let res = try await coreInvoke(method: "rtc.start_call", params: ["media_kind": video ? "video" : "audio"])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
            // Product media path: real LAN UDP + RFC 9605 SFrame (verified flag stays false).
            if isBound, let rel = bindingStatus.binding?.relationshipId, !safetyNumber.isEmpty {
                let listen: UInt16 = {
                    if let env = ProcessInfo.processInfo.environment["AURUM_MEDIA_LISTEN_PORT"],
                       let p = UInt16(env) { return p }
                    return 0
                }()
                let callId = rtcSession?.callId ?? "call-\(rel.prefix(12))"
                let localDevice = identity?.deviceId ?? devices.first?.deviceId ?? "mac-local"
                let mode = productMode?.rawValue ?? "vita"
                let authIds = devices.filter { $0.status == "active" }.map(\.deviceId)
                AurumCallMediaBridge.shared.configureContinuum(
                    callId: callId,
                    localDeviceId: localDevice,
                    productMode: mode,
                    authorizedDeviceIds: authIds
                )
                await AurumCallMediaBridge.shared.start(
                    relationshipId: rel,
                    safetyNumber: safetyNumber,
                    listenPort: listen
                )
                guard AurumCallMediaBridge.shared.active else {
                    errorMessage = aurumText(language,"本机通话服务启动失败，请检查网络后重试","Local call service unavailable. Check your connection and try again.")
                    return
                }
                // Prefer dedicated UDP ACS1 control plane; chat offer only if explicitly enabled.
                AurumCallMediaBridge.shared.announceDedicatedSignal()
                if AurumCallMediaBridge.chatFallbackEnabled,
                   let signal = AurumCallMediaBridge.shared.makeCallSignalJSON() {
                    await sendCallOffer(signal)
                }
                switch AurumCallMediaBridge.shared.signalingChannel {
                case "dedicated-udp":
                    showBanner(aurumText(language, "本机通话信令已启动，等待对方连接。通话加密尚未独立核验。", "Local signaling started. Waiting for peer. Call encryption has not been independently verified."))
                case "dedicated-local":
                    showBanner(aurumText(language, "仅本机信令可用，尚未连接其他设备", "Only local signaling is available. No remote connection confirmed."))
                case "chat-fallback":
                    showBanner(aurumText(language, "正在尝试通过聊天传递通话邀请", "Attempting to send the call invitation via chat."))
                default:
                    errorMessage = aurumText(language, "通话信令不可用，请检查网络后重试", "Call signaling unavailable. Check your connection and try again.")
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallMute(_ muted: Bool) async {
        AurumCallMediaBridge.shared.setMuted(muted)
        do {
            let res = try await coreInvoke(method: "rtc.toggle_mute", params: ["muted": muted])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallCamera(_ enabled: Bool) async {
        do {
            let res = try await coreInvoke(method: "rtc.toggle_camera", params: ["video_enabled": enabled])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallScreenShare(_ active: Bool) async {
        if active {
            await AurumScreenCapture.shared.start()
            if !AurumScreenCapture.shared.active {
                errorMessage = AurumScreenCapture.shared.statusLine
                // Keep RTC state honest: share did not start.
                do {
                    let res = try await coreInvoke(method: "rtc.toggle_screen_share", params: ["active": false])
                    rtcSession = decodeJSON(AurumRTCSession.self, from: res)
                } catch {
                    errorMessage = error.localizedDescription
                }
                return
            }
        } else {
            await AurumScreenCapture.shared.stop()
        }
        do {
            let res = try await coreInvoke(method: "rtc.toggle_screen_share", params: [
                "active": AurumScreenCapture.shared.active,
            ])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// CONTINUUM: hand off the active call to another authorized device of this subject.
    @discardableResult
    public func continuumHandoff(toDeviceId: String) -> Bool {
        guard productMode != .opera else {
            // Private call lives in VITA; OPERA meet is a different surface.
            showBannerInternal("CONTINUUM 拒绝 · 私人通话接力不可跨入 OPERA")
            return false
        }
        guard isBound, AurumCallMediaBridge.shared.active else {
            showBannerInternal("CONTINUUM 拒绝 · 无进行中的私人通话")
            return false
        }
        guard devices.contains(where: { $0.deviceId == toDeviceId && $0.status == "active" }) else { return false }
        let ok = AurumCallMediaBridge.shared.announceContinuumHandoff(toDeviceId: toDeviceId)
        showBannerInternal(AurumCallMediaBridge.shared.continuumStatusLine)
        return ok
    }

    // Protocol traffic must never edit the user's message or consume their reply draft.
    private func sendCallOffer(_ signal: String) async {
        guard AurumCallMediaBridge.chatFallbackEnabled, AurumCallMediaBridge.shared.active,
              rtcSession?.active == true else { return }
        do {
            _ = try await coreInvoke(method: "chat.send_text", params: ["text": signal])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func endPrivateCall() async {
        rtcSession = nil
        await AurumCallMediaBridge.shared.stop()
        await AurumScreenCapture.shared.stop()
        do {
            _ = try await coreInvoke(method: "rtc.end_call")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Collaboration & Simulated Payments

    public func saveSharedNote(noteId: String? = nil, title: String, content: String, expectedVersion: Int? = nil) async {
        do {
            var p: [String: Any] = ["title": title, "content": content]
            if let id = noteId { p["note_id"] = id }
            if let v = expectedVersion { p["expected_version"] = v }
            _ = try await coreInvoke(method: "collab.save_note", params: p)
            await refreshSnapshot()
            showBanner("共同笔记已保存")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func addSharedEvent(title: String, date: String, notes: String) async {
        do {
            _ = try await coreInvoke(method: "collab.add_event", params: ["title": title, "event_date": date, "notes": notes])
            await refreshSnapshot()
            showBanner("共同约定已添加（不会读取私人系统日历）")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func addSharedTodo(title: String, dueDate: String?) async {
        do {
            var p: [String: Any] = ["title": title]
            if let d = dueDate, !d.isEmpty { p["due_date"] = d }
            _ = try await coreInvoke(method: "collab.add_todo", params: p)
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleSharedTodo(_ todo: AurumCollabTodo) async {
        do {
            _ = try await coreInvoke(method: "collab.toggle_todo", params: ["todo_id": todo.todoId, "completed": !todo.completed])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createSimulatedRedPacket(amountYuan: Double, blessing: String) async {
        do {
            let minor = max(1, Int((amountYuan * 100.0).rounded()))
            _ = try await coreInvoke(method: "payments.create_simulated", params: [
                "kind": "red_packet",
                "amount_minor": minor,
                "currency": "CNY",
                "blessing": blessing,
                "idempotency_key": "sim-\(UUID().uuidString)",
                "live_mode_requested": false,
            ])
            await refreshSnapshot()
            showBanner(aurumText(language, "已创建模拟红包（仅测试，没有真实资金）", "Simulated gift created (test only, no real money)"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createLicensedCheckout(amountYuan: Double) async {
        do {
            let minor = max(1, Int((amountYuan * 100.0).rounded()))
            let res = try await coreInvoke(method: "payments.create_licensed_checkout", params: [
                "kind": "red_packet",
                "amount_minor": minor,
                "currency": "CNY",
                "idempotency_key": "psp-\(UUID().uuidString)",
            ])
            if let urlString = res["checkout_url"] as? String, let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
                showBanner(aurumText(language, "已打开持牌收银台。款项由支付机构收取，未收到验签回调前不算已支付。", "Licensed checkout opened. The payment firm collects the money. It is not paid until a verified notice arrives."))
            } else {
                errorMessage = "持牌通道没有返回收银台地址"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Security, Devices, Prefs, Backup

    public func markSafetyVerified() async {
        do {
            _ = try await coreInvoke(method: "security.verify")
            safetyVerified = true
            await refreshSnapshot()
            showBanner("安全号码已核验确认")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func revokeDevice(_ deviceId: String) async {
        do {
            _ = try await coreInvoke(method: "devices.revoke", params: ["target_device_id": deviceId])
            AurumCallMediaBridge.shared.removeHandoffDevice(deviceId)
            await refreshSnapshot()
            showBanner("设备授权已撤销")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updatePrefs(
        quietMode: Bool? = nil,
        readReceipts: Bool? = nil,
        highContrast: Bool? = nil,
        mode: String? = nil,
        quietHoursEnabled: Bool? = nil,
        quietHoursStart: String? = nil,
        quietHoursEnd: String? = nil
    ) async {
        var updates: [String: Any] = [:]
        if let q = quietMode { updates["quiet_mode"] = q }
        if let r = readReceipts { updates["read_receipts_enabled"] = r }
        if let h = highContrast { updates["high_contrast"] = h }
        if let m = mode { updates["mode"] = m }
        if quietHoursEnabled != nil || quietHoursStart != nil || quietHoursEnd != nil {
            let startRaw = quietHoursStart ?? quietPrefs.quietHours.start
            let endRaw = quietHoursEnd ?? quietPrefs.quietHours.end
            guard let start = AurumQuietHours.normalizedClock(startRaw),
                  let end = AurumQuietHours.normalizedClock(endRaw) else {
                errorMessage = "安静时段需要 24 小时制 HH:mm，例如 22:00 与 08:00"
                return
            }
            updates["quiet_hours"] = [
                "enabled": quietHoursEnabled ?? quietPrefs.quietHours.enabled,
                "start": start,
                "end": end,
            ]
        }
        do {
            _ = try await coreInvoke(method: "prefs.update", params: ["updates": updates])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func verifyHistory(_ url:URL, password:String) async {
        do {
            try await PortableHistory.verify(url,password:password)
            showBanner("备份及附件验证通过，未修改当前资料")
        } catch { errorMessage = error.localizedDescription }
    }

    public func exportEncryptedBackup(passphrase: String, to url: URL) async {
        do {
            if zeroPythonMode, productMode == .vita, let bridge = rustBridge {
                try await PortableHistory.export(bridge,relay:nativeRelay,to:url,password:passphrase)
                showBanner("已导出并验证聊天和附件备份")
                return
            }
            _ = try await coreInvoke(method: "backup.export", params: [
                "backup_passphrase": passphrase,
                "output_path": url.path,
            ])
            showBanner("加密备份已保存：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restoreEncryptedBackup(passphrase: String, from url: URL) async {
        do {
            if zeroPythonMode, productMode == .vita, let bridge = rustBridge {
                try await PortableHistory.verify(url,password:passphrase,destination:bridge,relay:nativeRelay)
                await refreshSnapshot()
                showBanner("已恢复历史资料。请重新配对后再发送消息。")
                return
            }
            _ = try await coreInvoke(method: "backup.restore", params: [
                "backup_passphrase": passphrase,
                "input_path": url.path,
            ])
            await refreshSnapshot()
            reloadTimeCapsules()
            showBanner("加密备份已恢复：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func ensureTimeCapsuleStore() -> AurumTimeCapsuleStore? {
        if let timeCapsuleStore { return timeCapsuleStore }
        guard let mode = productMode else { return nil }
        do {
            let secret = try KeychainManager.loadOrCreateVaultSecret(forMode: mode)
            let store = AurumTimeCapsuleStore(root: dataDirectory, sealPassphrase: secret)
            timeCapsuleStore = store
            return store
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func reloadTimeCapsules() {
        guard let store = ensureTimeCapsuleStore() else {
            timeCapsules = []
            return
        }
        timeCapsules = store.list()
    }

    @discardableResult
    public func createTimeCapsule(title: String, message: String, unlockAt: Date) async -> Bool {
        guard isBound,
              let binding = bindingStatus.binding,
              let me = identity,
              let store = ensureTimeCapsuleStore() else {
            errorMessage = "需先建立唯一连接才能创建时间胶囊"
            return false
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let unlockISO = iso.string(from: unlockAt)
        do {
            if !zeroPythonMode {
                _ = try await coreInvoke(method: "capsule.create", params: [
                    "title": title,
                    "message": message,
                    "unlock_at": unlockISO,
                ])
            }
            let cap = AurumTimeCapsule(
                relationshipId: binding.relationshipId,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "时间胶囊" : title,
                message: message,
                unlockAt: unlockISO,
                senderVid: me.vid,
                senderName: me.displayName
            )
            _ = try store.upsert(cap)
            reloadTimeCapsules()
            // Mirror into letters list for V-Mail Private reader.
            await refreshSnapshot()
            mergeCapsulesIntoLetters()
            showBanner("时间胶囊已密封 · 解锁 \(unlockISO) · 非密码学时间锁")
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func mergeCapsulesIntoLetters() {
        let now = Date()
        let mapped: [AurumLetter] = timeCapsules.map { cap in
            let gate = cap.gated(at: now)
            return AurumLetter(
                letterId: cap.capsuleId,
                title: cap.title,
                body: gate.visibleMessage,
                stationery: "time_capsule",
                senderName: cap.senderName,
                direction: "out",
                createdAt: cap.createdAt,
                unlockAt: cap.unlockAt,
                isCapsule: true,
                locked: !gate.unlocked
            )
        }
        // Replace capsule-tagged letters; keep ordinary letters.
        let ordinary = letters.filter { $0.isCapsule != true }
        letters = ordinary + mapped
    }

    // MARK: - Snapshot hydration

    public func applySnapshot(_ snap: [String: Any]) {
        if let ident = snap["identity"] as? [String: Any],
           let decoded = decodeJSON(AurumIdentity.self, from: ident) {
            identity = decoded
        }
        if let bs = snap["binding_status"] as? [String: Any] {
            if let decoded = decodeJSON(AurumBindingStatus.self, from: bs) {
                bindingStatus = decoded
            } else if (bs["bound"] as? Bool) == true, let b = bs["binding"] as? [String: Any] {
                bindingStatus = AurumBindingStatus(
                    bound: true,
                    binding: AurumBinding(
                        relationshipId: b["relationship_id"] as? String ?? "",
                        peerVid: b["peer_vid"] as? String ?? "",
                        peerDisplayName: b["peer_display_name"] as? String,
                        boundAt: b["bound_at"] as? String
                    ),
                    pendingInvites: []
                )
            } else {
                bindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
            }
        }
        if let dom = snap["aurum_domain"] as? [String: Any] {
            aurumDomain = decodeJSON(AurumDomainInfo.self, from: dom)
        } else {
            aurumDomain = nil
        }
        if let sn = snap["safety_number"] as? [String: Any] {
            safetyNumber = sn["fingerprint_60"] as? String ?? sn["safety_number"] as? String ?? ""
            safetyVerified = sn["verified"] as? Bool ?? false
        }
        if let msgs = snap["messages"] as? [[String: Any]] {
            let decoded = msgs.compactMap { decodeJSON(AurumMessage.self, from: $0) }
            if AurumCallMediaBridge.chatFallbackEnabled, rtcSession?.active == true,
               let rel = bindingStatus.binding?.relationshipId, AurumCallMediaBridge.shared.active {
                let seen = Set(messages.map(\.msgId))
                for msg in decoded where msg.direction == "in" && !seen.contains(msg.msgId)
                    && msg.recalled != true && msg.edited != true {
                    guard let text = msg.text, text.hasPrefix(AurumCallMediaBridge.callSignalPrefix) else { continue }
                    AurumCallMediaBridge.shared.considerChatOffer(text, relationship: rel) { [weak self] response in
                        guard let self, self.bindingStatus.binding?.relationshipId == rel else { return }
                        await self.sendCallOffer(response)
                    }
                }
            }
            messages = decoded
        }
        var combinedLetters: [AurumLetter] = []
        if let lts = snap["letters"] as? [[String: Any]] {
            combinedLetters.append(contentsOf: lts.compactMap { decodeJSON(AurumLetter.self, from: $0) })
        }
        if let caps = snap["capsules"] as? [[String: Any]] {
            for c in caps {
                if let id = c["capsule_id"] as? String {
                    combinedLetters.append(AurumLetter(
                        letterId: id,
                        title: c["title"] as? String ?? "未来书信",
                        body: c["body"] as? String,
                        stationery: "future_letter",
                        senderName: c["sender_name"] as? String,
                        direction: c["direction"] as? String,
                        createdAt: c["created_at"] as? String,
                        unlockAt: c["unlock_at"] as? String,
                        isCapsule: true,
                        locked: c["locked"] as? Bool
                    ))
                }
            }
        }
        letters = combinedLetters

        // Prefer archive_memories if populated, merge legacy memories cleanly
        var memList: [AurumMemoryItem] = []
        if let arch = snap["archive_memories"] as? [[String: Any]] {
            for a in arch {
                if let eid = a["entry_id"] as? String {
                    memList.append(AurumMemoryItem(
                        memoryId: eid,
                        title: a["title"] as? String ?? "私人回忆",
                        story: a["body"] as? String ?? "",
                        memoryType: a["kind"] as? String ?? "story",
                        memoryDate: a["memory_date"] as? String,
                        createdAt: a["created_at"] as? String,
                        authorName: a["author_vid"] as? String,
                        starred: a["favorited"] as? Bool ?? false,
                        version: a["version"] as? Int ?? 1,
                        likesCount: (a["likes"] as? [Any])?.count ?? 0,
                        commentsCount: (a["comments"] as? [Any])?.count ?? 0,
                        isArchiveEntry: true
                    ))
                }
            }
        }
        if memList.isEmpty, let mems = snap["memories"] as? [[String: Any]] {
            memList = mems.compactMap { decodeJSON(AurumMemoryItem.self, from: $0) }
        }
        memories = memList

        if let devs = snap["devices"] as? [[String: Any]] {
            devices = devs.compactMap { decodeJSON(AurumDevice.self, from: $0) }
        }
        if let qp = snap["quiet_prefs"] as? [String: Any],
           let decoded = decodeJSON(AurumQuietPrefs.self, from: qp) {
            quietPrefs = decoded
            highContrast = decoded.highContrast
            if decoded.mode == "light" { appearanceMode = .light }
            else if decoded.mode == "system" { appearanceMode = .system }
            else { appearanceMode = .dark }
        }
        if let lm = snap["liber_memoriae"] as? [String: Any],
           let decoded = decodeJSON(AurumBookEligibility.self, from: lm) {
            bookEligibility = decoded
        }
        if let tpls = snap["book_templates"] as? [[String: Any]] {
            bookTemplates = tpls.compactMap { decodeJSON(AurumBookTemplate.self, from: $0) }
        }
        if let col = snap["collab"] as? [String: Any] {
            if let ns = col["notes"] as? [[String: Any]] { collabNotes = ns.compactMap { decodeJSON(AurumCollabNote.self, from: $0) } }
            if let evs = col["events"] as? [[String: Any]] { collabEvents = evs.compactMap { decodeJSON(AurumCollabEvent.self, from: $0) } }
            if let tds = col["todos"] as? [[String: Any]] { collabTodos = tds.compactMap { decodeJSON(AurumCollabTodo.self, from: $0) } }
        }
        if let pay = snap["payments"] as? [String: Any] {
            if let b = pay["banner"] as? [String: Any], let label = b["banner"] as? String {
                paymentBannerText = label
            }
            if let rec = pay["reconciliation"] as? [String: Any] {
                paymentEntryCount = rec["entry_count"] as? Int ?? 0
            }
        }
        if let rtc = snap["rtc"] as? [String: Any] {
            let decoded = decodeJSON(AurumRTCSession.self, from: rtc)
            rtcSession = (decoded?.active == false && decoded?.callId == nil) ? nil : decoded
        }
        if let rt = snap["runtime_info"] {
            if let data = try? JSONSerialization.data(withJSONObject: rt, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                diagnosticsJSON = str
            }
        }
        reloadTimeCapsules()
        mergeCapsulesIntoLetters()
    }

    private func showBanner(_ text: String) {
        if quietPrefs.suppressesStatusBanner(at: Date()) { return }
        statusBanner = text
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if statusBanner == text { statusBanner = nil }
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from dict: [String: Any]) -> T? {
        var normalized = dict
        // Python IPC / client_snapshot compatibility aliases
        if normalized["pending_invites"] == nil, let pending = normalized["pending_invitations"] {
            normalized["pending_invites"] = pending
        }
        if normalized["delivery_state"] == nil, let status = normalized["delivery_status"] {
            normalized["delivery_state"] = status
        }
        if normalized["story"] == nil, let body = normalized["body"] {
            normalized["story"] = body
        }
        if normalized["memory_id"] == nil, let entryId = normalized["entry_id"] {
            normalized["memory_id"] = entryId
        }
        guard let data = try? JSONSerialization.data(withJSONObject: normalized, options: []) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
