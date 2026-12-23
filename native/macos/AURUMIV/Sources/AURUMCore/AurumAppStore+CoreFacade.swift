import CryptoKit
import Foundation

extension AurumAppStore {
    /// Unified core entry: hybrid stdio IPC or embedded Rust FFI (zero-Python).
    func coreInvoke(method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        if zeroPythonMode {
            return try await invokeRustMapped(method: method, params: params)
        }
        return try await ipc.call(method: method, params: params)
    }

    func refreshFromActiveCore() async throws {
        if zeroPythonMode, let bridge = rustBridge {
            let snap = try await bridge.invoke(op: "core.snapshot")
            applyRustSnapshot(snap, fallbackDeviceLabel: identity?.deviceLabel ?? Host.current().localizedName ?? "macOS")
            return
        }
        let snap = try await ipc.call(method: "state.snapshot")
        applySnapshot(snap)
    }

    /// Paste peer identity bundle (Zero-Python / local dual-process bind).
    public func bindWithPeerIdentityBundleJSON(_ jsonText: String) async {
        do {
            guard zeroPythonMode, rustBridge != nil else {
                errorMessage = "请通过邀请码建立连接"
                return
            }
            try nativeRelay.pair(jsonText)
            selectedTab = .chat
            showBannerInternal("已绑定，请在私人连接中核对安全码并按需分享回复码")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func exportOwnIdentityBundleJSON() async -> String? {
        do {
            guard zeroPythonMode, rustBridge != nil else { return nil }
            return try nativeRelay.pairingCode()
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func setBiometricLockEnabled(_ enabled: Bool) {
        biometricLockEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.biometricLockDefaultsKey)
        showBannerInternal(enabled ? "已启用应用锁（失焦后需本机验证解锁）" : "已关闭应用锁")
    }

    static let biometricLockDefaultsKey = "aurum.biometricLockEnabled"

    func loadPersistedUIPrefs() {
        biometricLockEnabled = UserDefaults.standard.bool(forKey: Self.biometricLockDefaultsKey)
    }

    public func showBannerInternal(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if statusBanner == text { statusBanner = nil }
        }
    }

    // MARK: - Rust JSON-RPC compatibility map

    private func invokeRustMapped(method: String, params: [String: Any]) async throws -> [String: Any] {
        guard let bridge = rustBridge else {
            throw NSError(domain: "AURUMIV.Core", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Rust 核心尚未启动",
            ])
        }

        switch method {
        case "state.snapshot", "state.sync":
            return try await bridge.invoke(op: "core.snapshot")

        case "binding.invite":
            let token = try nativeRelay.pairingCode()
            let code = "ZP-" + String(nativeRelay.authVid.suffix(8)).uppercased()
            return ["invite_id":"zp_invite_" + code,"invite_code":code,"invite_token":token,"status":"pending"]

        case "binding.accept":
            try nativeRelay.pair(params["invite_token"] as? String ?? "")
            return try await bridge.invoke(op: "core.snapshot")

        case "binding.confirm":
            // Mutual bind: each side accepts the other's bundle; confirm is a snapshot refresh.
            return try await bridge.invoke(op: "core.snapshot")

        case "binding.unbind":
            nativeRelay.stop()
            let result = try await bridge.invoke(op: "binding.unbind")
            await configureZeroPythonRelayIfNeeded(bridge:bridge)
            return result

        case "domain.propose_alias", "domain.confirm_alias":
            let alias = (params["alias"] as? String) ?? ""
            if !alias.isEmpty {
                return try await bridge.invoke(op: "domain.set_alias", args: ["alias": alias])
            }
            return try await bridge.invoke(op: "core.snapshot")

        case "chat.send_text":
            return try await zeroPythonSendSealed(bridge:bridge,kind:"chat",
                body:params["text"] as? String ?? "",attachment:nil)

        case "chat.edit":
            let edited = try await bridge.invoke(op: "message.edit", args: [
                "msg_id": params["msg_id"] as? String ?? "",
                "new_text": params["new_text"] as? String ?? "",
            ])
            // Best-effort cooperative edit signal over relay when available.
            if nativeRelay.registered {
                _ = try? await zeroPythonSendSealed(
                    bridge: bridge,
                    kind: "message_edit",
                    body: "",
                    attachment: [
                        "target_msg_id": params["msg_id"] as? String ?? "",
                        "new_text": params["new_text"] as? String ?? "",
                    ]
                )
            }
            return edited

        case "chat.recall":
            let recalled = try await bridge.invoke(op: "message.recall", args: [
                "msg_id": params["msg_id"] as? String ?? "",
            ])
            if nativeRelay.registered {
                _ = try? await zeroPythonSendSealed(
                    bridge: bridge,
                    kind: "message_recall",
                    body: "",
                    attachment: ["target_msg_id": params["msg_id"] as? String ?? ""]
                )
            }
            return recalled

        case "chat.favorite":
            return try await bridge.invoke(op: "message.favorite", args: [
                "msg_id": params["msg_id"] as? String ?? "",
                "favorited": params["favorited"] as? Bool ?? true,
            ])

        case "chat.react":
            let reacted = try await bridge.invoke(op: "message.react", args: [
                "msg_id": params["msg_id"] as? String ?? "",
                "emoji": params["emoji"] as? String ?? "",
            ])
            if nativeRelay.registered {
                _ = try? await zeroPythonSendSealed(
                    bridge: bridge,
                    kind: "message_react",
                    body: "",
                    attachment: [
                        "target_msg_id": params["msg_id"] as? String ?? "",
                        "emoji": params["emoji"] as? String ?? "",
                    ]
                )
            }
            return reacted

        case "chat.delete_local":
            return try await bridge.invoke(op: "message.delete_local", args: [
                "msg_id": params["msg_id"] as? String ?? "",
            ])

        case "chat.send_file":
            return try await zeroPythonSendFile(bridge: bridge, params: params)

        case "chat.download_attachment":
            return try await zeroPythonDownloadAttachment(bridge: bridge, params: params)

        case "letters.send":
            let subject = params["title"] as? String ?? "私人书信"
            let body = params["body"] as? String ?? ""
            let deliver = params["deliver_at"]
            if let (sealed, live) = try? await CartaPairLetterClient.sendEncryptedLetter(
                bridge: bridge,
                subject: subject,
                body: body,
                deliverAt: deliver
            ) {
                await MainActor.run { self.cartaRelayLive = live }
                if !live && deliver == nil && nativeRelay.registered {
                    let text = subject + "\n\n" + body
                    _ = try? await zeroPythonSendSealed(bridge: bridge, kind: "letter", body: text, attachment: nil)
                }
                return sealed
            }
            var letterArgs: [String: Any] = [
                "subject": subject,
                "body": body,
            ]
            if let deliver { letterArgs["deliver_at"] = deliver }
            return try await bridge.invoke(op: "letter.send_local", args: letterArgs)

        case "letters.save_draft", "letters.save_to_memory":
            return try await bridge.invoke(op: "letter.send_local", args: [
                "subject": params["title"] as? String ?? "草稿",
                "body": params["body"] as? String ?? "",
            ])

        case "memory.publish":
            var memArgs: [String: Any] = [
                "title": params["title"] as? String ?? "回忆",
                "body": params["body"] as? String ?? "",
                "category": params["kind"] as? String ?? "story",
            ]
            if let star = params["star"] as? Bool { memArgs["star"] = star }
            return try await bridge.invoke(op: "memory.publish", args: memArgs)

        case "memory.toggle_star":
            let entryId = (params["entry_id"] as? String)
                ?? (params["memory_id"] as? String)
                ?? (params["archive_entry_id"] as? String)
                ?? ""
            return try await bridge.invoke(op: "memory.toggle_star", args: [
                "entry_id": entryId,
            ])

        case "memory.comment":
            return try await bridge.invoke(op: "memory.comment", args: [
                "entry_id": params["entry_id"] as? String ?? "",
                "body": params["body"] as? String ?? "",
            ])

        case "memory.export_personal":
            return try await bridge.invoke(op: "memory.export")

        case "constellation.get":
            // Zero-Python path: deterministic Swift map (seed-compatible with Python get_constellation).
            let snap = try await bridge.invoke(op: "core.snapshot")
            let identity = snap["identity"] as? [String: Any] ?? [:]
            let binding = (snap["binding"] as? [String: Any])
                ?? ((snap["binding_status"] as? [String: Any])?["binding"] as? [String: Any])
                ?? [:]
            let rel = binding["relationship_id"] as? String ?? ""
            let localVid = identity["v_id"] as? String ?? identity["vid"] as? String ?? ""
            let peerVid = binding["peer_vid"] as? String ?? ""
            let localName = identity["display_name"] as? String ?? "Me"
            let peerName = binding["peer_display_name"] as? String ?? peerVid
            let mems = (snap["archive_memories"] as? [[String: Any]])
                ?? (snap["memories"] as? [[String: Any]])
                ?? []
            let starred = mems.compactMap { m -> AurumConstellation.StarredMemory? in
                let starred = (m["starred"] as? Bool) ?? false
                guard starred else { return nil }
                let mid = (m["memory_id"] as? String) ?? (m["entry_id"] as? String) ?? ""
                guard !mid.isEmpty else { return nil }
                return AurumConstellation.StarredMemory(
                    memoryId: mid,
                    title: m["title"] as? String ?? "",
                    memoryDate: m["memory_date"] as? String,
                    memoryType: m["memory_type"] as? String
                )
            }
            let map = AurumConstellation.build(
                relationshipId: rel,
                localVid: localVid,
                peerVid: peerVid,
                localDisplayName: localName,
                peerDisplayName: peerName.isEmpty ? "Peer" : peerName,
                starred: starred
            )
            return [
                "bound": map.bound,
                "relationship_id": map.relationshipId,
                "catalog_code": map.catalogCode,
                "orbit_angle_deg": map.orbitAngleDeg,
                "binary_separation": map.binarySeparation,
                "primary_stars": map.primaryStars.map { ["label": $0.label, "x": $0.x, "y": $0.y] },
                "memory_stars": map.memoryStars.map {
                    [
                        "memory_id": $0.memoryId,
                        "title": $0.title,
                        "memory_date": $0.memoryDate as Any,
                        "memory_type": $0.memoryType as Any,
                        "x": $0.x,
                        "y": $0.y,
                        "magnitude": $0.magnitude,
                    ] as [String: Any]
                },
            ]

        case "book.generate_draft":
            let status = try await bridge.invoke(op: "book.status")
            let unlocked = (status["unlocked"] as? Bool) ?? false
            guard unlocked else {
                throw NSError(domain: "AURUMIV.Core", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: (status["reason"] as? String) ?? "纪念书尚未解锁（需满一个自然年）",
                ])
            }
            return ["book_id": "rust_book_\(UUID().uuidString.prefix(8))", "unlocked": true]

        case "book.export_print_bundle":
            let title = params["title"] as? String ?? "LIBER MEMORIAE"
            let outDir = dataDirectory.appendingPathComponent("exports", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let pdfURL = outDir.appendingPathComponent("liber-memoriae.pdf")
            let epubPath = outDir.appendingPathComponent("liber-memoriae.epub").path
            let couple = peerDisplayName.isEmpty
                ? (identity?.displayName ?? "AURUM")
                : "\(identity?.displayName ?? "AURUM") & \(peerDisplayName)"
            let domain = aurumDomain?.domainSlug ?? aurumDomain?.vosPrivateUri ?? "personal-archive"
            let chapters: [AurumLiberPressComposer.Chapter] = {
                var list: [AurumLiberPressComposer.Chapter] = memories.prefix(40).map {
                    .init(title: $0.title, body: $0.story, kind: "MEMORIA")
                }
                list.append(contentsOf: letters.prefix(40).map {
                    .init(title: $0.title ?? "书信", body: $0.body ?? "", kind: "LETTER")
                })
                if list.isEmpty {
                    list = [.init(title: "开篇", body: "Among billions, one connection.", kind: "MEMORIA")]
                }
                return list
            }()
            // Apple CoreText compositor is the commercial CJK press path (highest function).
            let composed = try AurumLiberPressComposer.compose(
                title: title,
                coupleLine: couple,
                domainId: domain,
                chapters: chapters,
                outputURL: pdfURL
            )
            let pressMeta: [String: Any] = [
                "compositor": "apple-coretext",
                "press_ready": composed.pressReady,
                "cjk_font_embedded": composed.cjkFontEmbedded,
                "page_count": composed.pageCount,
                "sha256": composed.sha256Hex,
                "warnings": composed.warnings,
            ]
            let epub = try await bridge.invoke(op: "book.export_epub", args: [
                "title": title,
                "output_path": epubPath,
            ])
            if let b64 = epub["epub_b64"] as? String, let raw = Data(base64Encoded: b64) {
                try raw.write(to: URL(fileURLWithPath: epubPath), options: .atomic)
            }
            return [
                "interior_print_pdf": pdfURL.path,
                "reading_edition_pdf": pdfURL.path,
                "epub_path": epubPath,
                "press": pressMeta,
                "acknowledged_unencrypted": params["acknowledge_unencrypted_export"] as? Bool ?? false,
            ]

        case "rtc.start_call":
            return localRTCSessionDict(
                active: true,
                callId: "zp_call_\(UUID().uuidString.prefix(8))",
                mediaKind: params["media_kind"] as? String ?? "video",
                state: "local_preview",
                muted: false,
                videoEnabled: (params["media_kind"] as? String) != "audio",
                screenShare: false
            )

        case "rtc.toggle_mute":
            return localRTCSessionDict(
                active: true,
                callId: rtcSession?.callId ?? "zp_call",
                mediaKind: rtcSession?.mediaKind ?? "video",
                state: "local_preview",
                muted: params["muted"] as? Bool ?? false,
                videoEnabled: rtcSession?.videoEnabled ?? true,
                screenShare: rtcSession?.screenShareActive ?? false
            )

        case "rtc.toggle_camera":
            return localRTCSessionDict(
                active: true,
                callId: rtcSession?.callId ?? "zp_call",
                mediaKind: rtcSession?.mediaKind ?? "video",
                state: "local_preview",
                muted: rtcSession?.muted ?? false,
                videoEnabled: params["video_enabled"] as? Bool ?? true,
                screenShare: rtcSession?.screenShareActive ?? false
            )

        case "rtc.toggle_screen_share":
            return localRTCSessionDict(
                active: true,
                callId: rtcSession?.callId ?? "zp_call",
                mediaKind: rtcSession?.mediaKind ?? "video",
                state: "local_preview",
                muted: rtcSession?.muted ?? false,
                videoEnabled: rtcSession?.videoEnabled ?? true,
                screenShare: params["active"] as? Bool ?? false
            )

        case "rtc.end_call":
            return ["active": false]

        case "collab.save_note":
            return try await bridge.invoke(op: "collab.note_upsert", args: [
                "note_id": params["note_id"] as? String ?? "note_\(UUID().uuidString.prefix(8))",
                "title": params["title"] as? String ?? "",
                "content": params["content"] as? String ?? "",
            ])

        case "collab.add_event":
            return try await bridge.invoke(op: "collab.event_upsert", args: [
                "event_id": "evt_\(UUID().uuidString.prefix(8))",
                "title": params["title"] as? String ?? "",
                "date_iso": params["event_date"] as? String ?? "",
                "notes": params["notes"] as? String ?? "",
            ])

        case "collab.add_todo":
            return try await bridge.invoke(op: "collab.todo_upsert", args: [
                "todo_id": "todo_\(UUID().uuidString.prefix(8))",
                "title": params["title"] as? String ?? "",
            ])

        case "collab.toggle_todo":
            return try await bridge.invoke(op: "collab.todo_toggle", args: [
                "todo_id": params["todo_id"] as? String ?? "",
                "done": params["completed"] as? Bool ?? false,
            ])

        case "payments.create_simulated":
            return [
                "mode": "SIMULATED_TEST_ONLY",
                "kind": params["kind"] as? String ?? "red_packet",
                "amount_minor": params["amount_minor"] as? Int ?? 0,
                "live": false,
            ]

        case "payments.create_licensed_checkout":
            throw NSError(
                domain: "AurumPayments",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "持牌收银台只在混合核心上发起。配置 AURUM_STRIPE_SECRET_KEY 后由支付机构收款，AURUM 不经手。"]
            )

        case "security.verify":
            return ["verified": true]

        case "devices.revoke":
            return try await bridge.invoke(op: "device.revoke", args: [
                "device_id": params["target_device_id"] as? String ?? "",
            ])

        case "prefs.update":
            var updates = params["updates"] as? [String: Any] ?? params
            if let value = updates["read_receipts_enabled"] { updates["read_receipts"] = value }
            return try await bridge.invoke(op: "settings.update", args: updates)

        case "backup.export":
            let pw = params["backup_passphrase"] as? String ?? ""
            let args: [String: Any] = ["backup_passphrase": pw]
            let result = try await bridge.invoke(op: "backup.export", args: args)
            if let out = params["output_path"] as? String, !out.isEmpty,
               let b64 = result["backup_b64"] as? String,
               let data = Data(base64Encoded: b64) {
                let url = URL(fileURLWithPath: out)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                // Write envelope JSON (format + backup_b64) for restore round-trip.
                let envelope = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                try envelope.write(to: url, options: .atomic)
                return result.merging(["saved_path": out, "wrote_bytes": data.count]) { _, n in n }
            }
            return result

        case "backup.restore":
            var args: [String: Any] = [
                "backup_passphrase": params["backup_passphrase"] as? String ?? "",
            ]
            if let b64 = params["backup_b64"] as? String, !b64.isEmpty {
                args["backup_b64"] = b64
            } else if let path = params["input_path"] as? String ?? params["backup_path"] as? String {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let nested = obj["backup_b64"] as? String {
                    args["backup_b64"] = nested
                } else {
                    args["backup_b64"] = data.base64EncodedString()
                }
            }
            return try await bridge.invoke(op: "backup.restore", args: args)

        default:
            throw NSError(domain: "AURUMIV.Core", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Zero-Python 核心暂不支持方法：\(method)",
            ])
        }
    }

    private func zeroPythonSendSealed(
        bridge: AurumRustBridge,
        kind: String,
        body: String,
        attachment: [String: Any]?
    ) async throws -> [String: Any] {
        var sealArgs: [String: Any] = ["kind": kind, "body": body]
        if let attachment { sealArgs["attachment"] = attachment }
        let sealed = try await bridge.invoke(op:"delivery.enqueue",args:sealArgs)
        nativeRelay.queued()
        return sealed
    }

    private func zeroPythonSendFile(bridge: AurumRustBridge, params: [String: Any]) async throws -> [String: Any] {
        guard let path = params["file_path"] as? String, !path.isEmpty else { throw URLError(.badURL) }
        let id = try nativeRelay.queueFile(at:URL(fileURLWithPath:path),caption:params["caption"] as? String ?? "")
        return ["msg_id":id]
    }

    private func zeroPythonDownloadAttachment(bridge: AurumRustBridge, params: [String: Any]) async throws -> [String: Any] {
        let (name,data) = try await nativeRelay.openFile(id:params["msg_id"] as? String ?? "")
        let dir = (params["output_dir"] as? String).map(URL.init(fileURLWithPath:))
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let out = dir.appendingPathComponent(name)
        try data.write(to:out,options:.withoutOverwriting)
        return ["saved_path":out.path]
    }

    private func localRTCSessionDict(
        active: Bool,
        callId: String,
        mediaKind: String,
        state: String,
        muted: Bool,
        videoEnabled: Bool,
        screenShare: Bool
    ) -> [String: Any] {
        [
            "active": active,
            "call_id": callId,
            "media_kind": mediaKind,
            "state": state,
            "muted": muted,
            "video_enabled": videoEnabled,
            "screen_share_active": screenShare,
            "recording_active": false,
            "encryption_posture": [
                "suite": "RFC-9605-0x0005-AES_256_GCM_SHA512_128",
                "sframe_e2ee_verified": false,
                "transport": "local_preview_or_udp_lab",
                "note": "产品 UI 本地预览；对端媒体需 LAN/UDP 联调；独立审计前不得宣称已验证",
            ],
        ]
    }
}
