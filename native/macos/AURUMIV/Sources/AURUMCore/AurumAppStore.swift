import Foundation
import SwiftUI
import UserNotifications

/// Central @MainActor SwiftUI state & ViewModel for the native macOS AURUM IV client.
/// Connects strictly to real business & cryptographic engines via zero-socket stdio JSON-RPC IPC.
@MainActor
public final class AurumAppStore: ObservableObject {
    public static let shared = AurumAppStore()

    // Navigation & UI state (Strictly 4 main tabs)
    @Published public var selectedTab: AurumMainTab = .chat
    @Published public var isBooting: Bool = true
    @Published public var isLocked: Bool = false
    @Published public var biometricLockEnabled: Bool = false
    @Published public var appearanceMode: AurumAppearanceMode = .dark
    @Published public var highContrast: Bool = false
    @Published public var statusBanner: String?
    @Published public var errorMessage: String?

    // Real Core State
    @Published public var identity: AurumIdentity?
    @Published public var bindingStatus: AurumBindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
    @Published public var aurumDomain: AurumDomainInfo?
    @Published public var safetyNumber: String = ""
    @Published public var safetyVerified: Bool = false
    @Published public var messages: [AurumMessage] = []
    @Published public var letters: [AurumLetter] = []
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
    public let dataDirectory: URL
    public private(set) var rustBridge: AurumRustBridge?
    @Published public var activeCoreBackend: String = "rust-xcframework-zero-python"
    @Published public var zeroPythonMode: Bool = false

    public init(ipc: CoreIPCClient = CoreIPCClient(), dataDirectory: URL? = nil) {
        self.ipc = ipc
        if let dir = dataDirectory {
            self.dataDirectory = dir
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.dataDirectory = base.appendingPathComponent("AURUM-IV", isDirectory: true)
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
        preferZeroPython: Bool = false
    ) async {
        isBooting = true
        errorMessage = nil
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let secret: String
            if let override = passphraseOverride {
                secret = override
            } else {
                secret = try KeychainManager.loadOrCreateVaultSecret()
            }
            let deviceLabel = Host.current().localizedName ?? "macOS Native"
            let forceRustEnv = ProcessInfo.processInfo.environment["AURUM_ZERO_PYTHON"] == "1"

            if preferZeroPython || forceRustEnv {
                try await bootEmbeddedRustCore(secret: secret, displayName: displayName, deviceLabel: deviceLabel)
                selectedTab = .chat
                isBooting = false
                return
            }

            let effectiveRelay = relayURL ?? ProcessInfo.processInfo.environment["AURUM_RELAY_URL"]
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
                // Zero-Python resilience: if host Python runtime is absent, seamlessly run on
                // statically linked Rust AurumCoreFFI.xcframework (vodozemac 0.12 Olm + AES-256-GCM).
                try await bootEmbeddedRustCore(secret: secret, displayName: displayName, deviceLabel: deviceLabel)
            }
            // Bound users land directly on Chat (Chapter 4.1)
            selectedTab = .chat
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
    }

    private func applyRustSnapshot(_ snap: [String: Any], fallbackDeviceLabel: String) {
        if let idObj = snap["identity"] as? [String: Any] {
            let vid = (idObj["v_id"] as? String) ?? "vid_rust"
            let name = (idObj["display_name"] as? String) ?? "Traveler"
            self.identity = AurumIdentity(
                vid: vid,
                displayName: name,
                deviceId: "rust_\(vid.prefix(10))",
                deviceLabel: fallbackDeviceLabel
            )
        }
        if let bObj = snap["binding"] as? [String: Any], (bObj["bound"] as? Bool) == true {
            let relId = (bObj["relationship_id"] as? String) ?? ""
            let peerVid = (bObj["peer_vid"] as? String) ?? ""
            let peerName = bObj["peer_name"] as? String
            self.bindingStatus = AurumBindingStatus(
                bound: true,
                binding: AurumBinding(relationshipId: relId, peerVid: peerVid, peerDisplayName: peerName, boundAt: nil),
                pendingInvites: []
            )
            self.safetyNumber = (bObj["safety_number"] as? String) ?? ""
        } else {
            self.bindingStatus = AurumBindingStatus(bound: false, binding: nil, pendingInvites: [])
            self.safetyNumber = ""
        }
        if let book = snap["book"] as? [String: Any] {
            let unlocked = (book["unlocked"] as? Bool) ?? false
            self.bookEligibility = AurumBookEligibility(
                unlocked: unlocked,
                reason: unlocked ? "已满一个自然年，纪念书生成器已解锁。" : "建立 1:1 唯一连接满一个自然年后解锁一键纪念书。个人数据导出永不受限。",
                daysRemaining: nil,
                nextMilestoneUtc: nil,
                unlockedEditions: []
            )
        }
        if let data = try? JSONSerialization.data(withJSONObject: snap, options: [.prettyPrinted, .sortedKeys]),
           let jsonStr = String(data: data, encoding: .utf8) {
            self.diagnosticsJSON = jsonStr
        }
    }

    public func shutdown() {
        ipc.stop()
        rustBridge?.close()
        rustBridge = nil
    }

    public func syncNow() async {
        do {
            let snap = try await ipc.call(method: "state.sync")
            applySnapshot(snap)
            showBanner("已同步")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func refreshSnapshot() async {
        do {
            let snap = try await ipc.call(method: "state.snapshot")
            applySnapshot(snap)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func lockApp() {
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
            let res = try await ipc.call(method: "binding.invite", params: ["ttl_hours": ttlHours])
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
            _ = try await ipc.call(method: "binding.accept", params: ["invite_code": code.trimmingCharacters(in: .whitespacesAndNewlines), "invite_token": token.trimmingCharacters(in: .whitespacesAndNewlines)])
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
            _ = try await ipc.call(method: "binding.confirm", params: p)
            await refreshSnapshot()
            selectedTab = .chat
            showBanner("唯一连接已建立，专属私人域已自动创建")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func unbindRelationship() async {
        do {
            _ = try await ipc.call(method: "binding.unbind")
            latestInvite = nil
            await refreshSnapshot()
            showBanner("已独立解除绑定，旧专属域已永久退役")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func proposeCustomDomainAlias(_ alias: String) async {
        do {
            _ = try await ipc.call(method: "domain.propose_alias", params: ["alias": alias])
            await refreshSnapshot()
            showBanner("已提议自定义专属域名，需对方确认后生效")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func confirmCustomDomainAlias() async {
        do {
            _ = try await ipc.call(method: "domain.confirm_alias")
            await refreshSnapshot()
            showBanner("自定义专属域名已双方确认生效")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Chat

    public func sendTextMessage(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            if let editing = editingMessage {
                _ = try await ipc.call(method: "chat.edit", params: ["msg_id": editing.msgId, "new_text": trimmed])
                editingMessage = nil
                showBanner("消息已编辑")
            } else {
                var p: [String: Any] = ["text": trimmed]
                if let r = replyingTo { p["reply_to"] = r.msgId }
                _ = try await ipc.call(method: "chat.send_text", params: p)
                replyingTo = nil
            }
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func recallMessage(_ msgId: String) async {
        do {
            _ = try await ipc.call(method: "chat.recall", params: ["msg_id": msgId])
            await refreshSnapshot()
            showBanner("已撤回（无法删除对方此前已保存或截图的内容）")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleFavoriteMessage(_ msg: AurumMessage) async {
        do {
            _ = try await ipc.call(method: "chat.favorite", params: ["msg_id": msg.msgId, "favorited": !(msg.favorited ?? false)])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func reactToMessage(_ msgId: String, emoji: String) async {
        do {
            _ = try await ipc.call(method: "chat.react", params: ["msg_id": msgId, "emoji": emoji])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteLocalMessage(_ msgId: String) async {
        do {
            _ = try await ipc.call(method: "chat.delete_local", params: ["msg_id": msgId])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func sendFileAttachment(url: URL, caption: String = "") async {
        do {
            _ = try await ipc.call(method: "chat.send_file", params: ["file_path": url.path, "caption": caption])
            await refreshSnapshot()
            showBanner("加密附件已发送：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func downloadAttachment(msgId: String, outputDir: URL? = nil) async -> URL? {
        do {
            var params: [String: Any] = ["msg_id": msgId]
            if let dir = outputDir { params["output_dir"] = dir.path }
            let res = try await ipc.call(method: "chat.download_attachment", params: params)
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
            _ = try await ipc.call(method: "letters.send", params: p)
            await refreshSnapshot()
            showBanner(deliverAtISO == nil ? "私人书信已通过 V-Mail Private 寄出" : "未来书信已设定定时投递（非密码学时间锁）")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func saveLetterDraft(title: String, body: String) async {
        do {
            _ = try await ipc.call(method: "letters.save_draft", params: ["title": title, "body": body])
            await refreshSnapshot()
            showBanner("书信草稿已保存在独立私人域")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func saveLetterToMemory(title: String, body: String) async {
        do {
            _ = try await ipc.call(method: "letters.save_to_memory", params: ["title": title, "body": body])
            await refreshSnapshot()
            showBanner("书信已珍藏至 Memory")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Memory & LIBER MEMORIAE

    public func publishMemory(title: String, body: String, kind: String = "story", date: String, mediaURLs: [URL] = [], stripExif: Bool = true, star: Bool = false) async {
        do {
            _ = try await ipc.call(method: "memory.publish", params: [
                "title": title,
                "body": body,
                "kind": kind,
                "memory_date": date,
                "media_paths": mediaURLs.map(\.path),
                "strip_exif": stripExif,
                "star": star,
            ])
            await refreshSnapshot()
            showBanner("已发布至私人 Memory")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleMemoryStar(_ item: AurumMemoryItem) async {
        do {
            var p: [String: Any] = ["memory_id": item.memoryId, "starred": !(item.starred ?? false)]
            if item.isArchiveEntry == true { p["archive_entry_id"] = item.memoryId }
            _ = try await ipc.call(method: "memory.toggle_star", params: p)
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func commentOnMemory(entryId: String, body: String) async {
        do {
            _ = try await ipc.call(method: "memory.comment", params: ["entry_id": entryId, "body": body])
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
                showBanner("个人数据已由 Rust 核心直接导出（零 Python、永不受一年限制）：\(url.lastPathComponent)")
                return
            }
            _ = try await ipc.call(method: "memory.export_personal", params: ["output_path": url.path])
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
            let draft = try await ipc.call(method: "book.generate_draft", params: [
                "title": title,
                "preface": preface,
                "template_id": templateId,
                "page_size": pageSize,
            ])
            if let bid = draft["book_id"] as? String {
                activeBookDraftId = bid
                let exp = try await ipc.call(method: "book.export_print_bundle", params: [
                    "book_id": bid,
                    "page_size": pageSize,
                    "acknowledge_unencrypted_export": acknowledgeUnencrypted,
                ])
                if let decoded = decodeJSON(AurumBookExportResult.self, from: exp) {
                    lastBookExport = decoded
                    showBanner("LIBER MEMORIAE 印刷级 PDF 与 EPUB 已生成")
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - RTC (V-Lens 1:1 Private Call Bridge)

    public func startPrivateCall(video: Bool) async {
        do {
            let res = try await ipc.call(method: "rtc.start_call", params: ["media_kind": video ? "video" : "audio"])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallMute(_ muted: Bool) async {
        do {
            let res = try await ipc.call(method: "rtc.toggle_mute", params: ["muted": muted])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallCamera(_ enabled: Bool) async {
        do {
            let res = try await ipc.call(method: "rtc.toggle_camera", params: ["video_enabled": enabled])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleCallScreenShare(_ active: Bool) async {
        do {
            let res = try await ipc.call(method: "rtc.toggle_screen_share", params: ["active": active])
            rtcSession = decodeJSON(AurumRTCSession.self, from: res)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func endPrivateCall() async {
        do {
            _ = try await ipc.call(method: "rtc.end_call")
            rtcSession = nil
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
            _ = try await ipc.call(method: "collab.save_note", params: p)
            await refreshSnapshot()
            showBanner("共同笔记已保存")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func addSharedEvent(title: String, date: String, notes: String) async {
        do {
            _ = try await ipc.call(method: "collab.add_event", params: ["title": title, "event_date": date, "notes": notes])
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
            _ = try await ipc.call(method: "collab.add_todo", params: p)
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleSharedTodo(_ todo: AurumCollabTodo) async {
        do {
            _ = try await ipc.call(method: "collab.toggle_todo", params: ["todo_id": todo.todoId, "completed": !todo.completed])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createSimulatedRedPacket(amountYuan: Double, blessing: String) async {
        do {
            let minor = max(1, Int((amountYuan * 100.0).rounded()))
            _ = try await ipc.call(method: "payments.create_simulated", params: [
                "kind": "red_packet",
                "amount_minor": minor,
                "currency": "CNY",
                "blessing": blessing,
                "idempotency_key": "sim-\(UUID().uuidString)",
                "live_mode_requested": false,
            ])
            await refreshSnapshot()
            showBanner("已创建模拟红包（仅测试模式，未发生真实资金交易）")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Security, Devices, Prefs, Backup

    public func markSafetyVerified() async {
        do {
            _ = try await ipc.call(method: "security.verify")
            await refreshSnapshot()
            showBanner("安全号码已核验确认")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func revokeDevice(_ deviceId: String) async {
        do {
            _ = try await ipc.call(method: "devices.revoke", params: ["target_device_id": deviceId])
            await refreshSnapshot()
            showBanner("设备授权已撤销")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updatePrefs(quietMode: Bool? = nil, readReceipts: Bool? = nil, highContrast: Bool? = nil, mode: String? = nil) async {
        var updates: [String: Any] = [:]
        if let q = quietMode { updates["quiet_mode"] = q }
        if let r = readReceipts { updates["read_receipts_enabled"] = r }
        if let h = highContrast { updates["high_contrast"] = h }
        if let m = mode { updates["mode"] = m }
        do {
            _ = try await ipc.call(method: "prefs.update", params: ["updates": updates])
            await refreshSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func exportEncryptedBackup(passphrase: String, to url: URL) async {
        do {
            _ = try await ipc.call(method: "backup.export", params: ["backup_passphrase": passphrase, "output_path": url.path])
            showBanner("加密备份已保存：\(url.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Snapshot hydration

    public func applySnapshot(_ snap: [String: Any]) {
        if let ident = snap["identity"] as? [String: Any],
           let decoded = decodeJSON(AurumIdentity.self, from: ident) {
            identity = decoded
        }
        if let bs = snap["binding_status"] as? [String: Any],
           let decoded = decodeJSON(AurumBindingStatus.self, from: bs) {
            bindingStatus = decoded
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
            messages = msgs.compactMap { decodeJSON(AurumMessage.self, from: $0) }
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
    }

    private func showBanner(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if statusBanner == text { statusBanner = nil }
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from dict: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
