import AppKit
import AURUMCore
import SwiftUI

/// Native macOS Settings / Me View (Chapter 5.5).
/// Binding & AURUM DOMAIN, safety number, device management & revocation, quiet mode,
/// Touch ID app lock, theme/contrast, encrypted backup, independent unbind, and collapsed diagnostics.
struct MeView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme

    @State private var legacy:PairingEntry?
    @State private var customAliasInput: String = ""
    @State private var backupPassphrase: String = ""
    @State private var showUnbindConfirm: Bool = false
    @State private var showDiagnostics: Bool = false


    var body: some View {
        Form {
            Section(aurumText(store.language, "私人空间", "Private space")) {
                LabeledContent(aurumText(store.language, "显示名称", "Display name"), value: store.identity?.displayName ?? "—")
                if store.zeroPythonMode { DeliveryBar(relay:store.nativeRelay,english:!store.language.isChinese,settingsOnly:true) }
            }
            MerchantPlanView(language: store.language)
            Section(aurumText(store.language, "两个人的连接", "Connection for two")) {
                if store.zeroPythonMode { ConnectionShortcut(relay:store.nativeRelay,english:!store.language.isChinese) }
                if store.isBound, let b = store.bindingStatus.binding {
                    LabeledContent(aurumText(store.language, "连接状态", "Connection status"), value: "已配对")
                    LabeledContent(aurumText(store.language, "对方", "Partner"), value: b.peerDisplayName ?? "已配对")
                    if let dom = store.aurumDomain {
                        if let pairDom = dom.vmailPrivateDomain {
                            LabeledContent(aurumText(store.language, "加密书信域", "Encrypted Letter domain"), value: pairDom)
                            LabeledContent(
                                aurumText(store.language, "公网路由状态", "Domain routing status"),
                                value: dom.publicDnsDeployed == true
                                    ? aurumText(store.language, "cartaiv.com 纯密文路由已启用", "cartaiv.com pure-ciphertext DNS active")
                                    : aurumText(store.language, "本地加密就绪（联网自动激活）", "Local E2EE ready (auto-activates online)")
                            )
                        }
                        if let mail=dom.myVmailAddress { LabeledContent(aurumText(store.language, "私人信箱", "Private mailbox"),value:mail) }
                        HStack {
                            TextField(aurumText(store.language, "提议双方确认的自定义别名", "Propose custom alias"), text: $customAliasInput)
                            Button(aurumText(store.language, "提议", "Propose")) {
                                let a = customAliasInput
                                customAliasInput = ""
                                Task { await store.proposeCustomDomainAlias(a) }
                            }
                            .disabled(customAliasInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if dom.pendingCustomAlias != nil {
                                Button(aurumText(store.language, "确认对方提议", "Confirm proposal")) {
                                    Task { await store.confirmCustomDomainAlias() }
                                }
                            }
                        }
                    }
                    Button(aurumText(store.language, "解除唯一绑定（任意一方可独立退出）", "Unbind (either person can leave independently)"), role: .destructive) {
                        showUnbindConfirm = true
                    }
                } else {
                    LabeledContent(aurumText(store.language, "连接状态", "Connection status"), value: "等待配对")
                    if !store.zeroPythonMode {
                        Button(aurumText(store.language, "邀请或接受配对", "Invite or accept pairing")) { legacy = .invite }
                    }
                }
            }

            Section(aurumText(store.language, "安全验证与已授权设备", "Security verification & authorized devices")) {
                if store.zeroPythonMode {
                    Text("可在「两个人的连接」查看和核对安全码。")
                } else if !store.safetyNumber.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(aurumText(store.language, "双方安全号码（60 位指纹）", "Safety number (60-digit fingerprint)")).font(.caption).foregroundStyle(.secondary)
                        Text(store.safetyNumber)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack {
                            Label(
                                store.safetyVerified ? "已核验一致" : "待核验",
                                systemImage: store.safetyVerified ? "checkmark.shield.fill" : "exclamationmark.shield"
                            )
                            .foregroundStyle(store.safetyVerified ? .green : .orange)
                            Spacer()
                            if !store.safetyVerified {
                                Button(aurumText(store.language, "标记已核验", "Mark verified")) {
                                    Task { await store.markSafetyVerified() }
                                }
                            }
                        }
                    }
                } else {
                    Text(aurumText(store.language, "建立唯一绑定后显示双方安全号码。", "Safety number appears after pairing.")).font(.caption).foregroundStyle(.secondary)
                }

                ForEach(store.devices) { dev in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(dev.deviceLabel ?? "已授权设备")
                            Text(dev.status == "revoked" ? "已撤销" : dev.status == "active" ? "已授权" : "状态待确认").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if dev.status == "active" && dev.deviceId != store.identity?.deviceId {
                            Button(aurumText(store.language, "撤销设备", "Revoke device"), role: .destructive) {
                                Task { await store.revokeDevice(dev.deviceId) }
                            }
                        }
                    }
                }
            }

            Section(aurumText(store.language, "设置", "Settings")) {
                Picker("Language", selection: Binding(
                    get: { store.language },
                    set: { store.setLanguage($0) }
                )) {
                    ForEach(AurumLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                Toggle(aurumText(store.language, "静谧免打扰模式", "Quiet mode"), isOn: Binding(
                    get: { store.quietPrefs.quietMode },
                    set: { v in Task { await store.updatePrefs(quietMode: v) } }
                ))
                QuietHoursControls()
                Toggle(aurumText(store.language, "允许发送已读回执（默认关闭）", "Send read receipts (off by default)"), isOn: Binding(
                    get: { store.quietPrefs.readReceiptsEnabled },
                    set: { v in Task { await store.updatePrefs(readReceipts: v) } }
                ))
                Toggle(aurumText(store.language, "高对比度无障碍模式", "High contrast"), isOn: Binding(
                    get: { store.highContrast },
                    set: { v in
                        store.highContrast = v
                        Task { await store.updatePrefs(highContrast: v) }
                    }
                ))
                Picker(aurumText(store.language, "外观主题", "Appearance"), selection: Binding(
                    get: { store.appearanceMode },
                    set: { mode in
                        store.appearanceMode = mode
                        Task { await store.updatePrefs(mode: mode.rawValue) }
                    }
                )) {
                    ForEach(AurumAppearanceMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                Toggle(aurumText(store.language, "启用触控 ID / 系统密码应用锁（启动、失焦或系统空闲 5 分钟后锁定）", "Enable Touch ID / system password lock (locks on launch, blur, or 5 min idle)"), isOn: Binding(
                    get: { store.biometricLockEnabled },
                    set: { store.setBiometricLockEnabled($0) }
                ))
                HStack {
                    Text(aurumText(store.language, "立即锁定", "Lock now"))
                    Spacer()
                    Button(aurumText(store.language, "锁定应用 (⌘L)", "Lock app (⌘L)")) {
                        store.lockApp()
                    }
                }
            }

            Section(aurumText(store.language, "加密备份与数据主权", "Encrypted backup & data sovereignty")) {
                HStack {
                    SecureField(aurumText(store.language, "设置备份加密口令（≥ 8 位）", "Backup passphrase (≥ 8 chars)"), text: $backupPassphrase)
                    Button(aurumText(store.language, "导出加密备份…", "Export encrypted backup…")) {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "aurum-iv-encrypted-backup.aurumbak"
                        if panel.runModal() == .OK, let url = panel.url {
                            let bp = backupPassphrase
                            backupPassphrase = ""
                            Task { await store.exportEncryptedBackup(passphrase: bp, to: url) }
                        }
                    }
                    .disabled(backupPassphrase.count < 8)
                    Button(aurumText(store.language, "恢复加密备份…", "Restore encrypted backup…")) {
                        let panel = NSOpenPanel()
                        panel.allowsMultipleSelection = false
                        panel.canChooseDirectories = false
                        if panel.runModal() == .OK, let url = panel.url {
                            let bp = backupPassphrase
                            backupPassphrase = ""
                            Task { await store.restoreEncryptedBackup(passphrase: bp, from: url) }
                        }
                    }
                    .disabled(backupPassphrase.count < 8)
                }
                if store.zeroPythonMode && store.productMode == .vita {
                    Button(aurumText(store.language, "只验证备份与附件…", "Verify backup & attachments…")) {
                        let panel = NSOpenPanel()
                        if panel.runModal() == .OK, let url = panel.url {
                            let bp = backupPassphrase
                            backupPassphrase = ""
                            Task { await store.verifyHistory(url,password:bp) }
                        }
                    }.disabled(backupPassphrase.count < 8)
                    Text("导出前请发完待发项目。迁移备份包含聊天、书信、共享记录和可用附件。请在未配对的空资料库恢复，随后重新配对。原设备会话不会启用。").font(.caption)
                    Text("系统通知只提示有新消息，始终隐藏消息正文。").font(.caption)
                }
                Button(aurumText(store.language, "导出个人明文归档（永不受一年纪念书限制）…", "Export personal plaintext archive…")) {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "aurum-iv-personal-archive.json"
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { await store.exportPersonalData(to: url) }
                    }
                }
            }

            // Technical diagnostics strictly collapsed by default (Chapter 4.1 & 5.5)
            Section {
                DisclosureGroup("高级安全与系统诊断（仅排查问题时展开）", isExpanded: $showDiagnostics) {
                    LabeledContent("客户端",value:AurumProductInfo.shortVersion + " (" + AurumProductInfo.buildNumber + ")")
                    LabeledContent("数据目录",value:store.dataDirectory.path)
                    LabeledContent("通信标识",value:store.identity?.vid ?? "—")
                    LabeledContent("设备标识",value:store.identity?.deviceId ?? "—")
                    LabeledContent("核心后端",value:store.activeCoreBackend)
                    Button("检查空间隔离") {
                        let ok=store.probeCrossModeIsolation().ok
                        store.showBannerInternal(ok ? "空间隔离检查通过" : "隔离检查异常，请暂停使用。")
                    }
                    Text(store.diagnosticsJSON)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(.vertical, 6)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item:$legacy) { item in LegacyInvitation(entry:item).environmentObject(store) }
        .navigationTitle(aurumText(store.language,"我的","Me"))
        .navigationSubtitle("个人资料与隐私")
        .confirmationDialog("确认解除当前唯一绑定？", isPresented: $showUnbindConfirm, titleVisibility: .visible) {
            Button(aurumText(store.language, "确认独立解除绑定", "Confirm independent unbind"), role: .destructive) {
                Task { await store.unbindRelationship() }
            }
            Button(aurumText(store.language, "取消", "Cancel"), role: .cancel) {}
        } message: {
            Text("解除绑定不需要对方批准。解绑后将停止新消息与旧关系未来书信投递，旧专属域名永久退役，但你仍可导出有权访问的个人历史数据。")
        }
    }
}

/// Scheduled quiet window. Messages still arrive; status banners stay hidden inside the window.
struct QuietHoursControls: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var start: String = "22:00"
    @State private var end: String = "08:00"

    var body: some View {
        Toggle(aurumText(store.language, "安静时段", "Quiet hours"), isOn: Binding(
            get: { store.quietPrefs.quietHours.enabled },
            set: { enabled in
                Task {
                    await store.updatePrefs(
                        quietHoursEnabled: enabled,
                        quietHoursStart: start,
                        quietHoursEnd: end
                    )
                }
            }
        ))
        .onAppear {
            start = store.quietPrefs.quietHours.start
            end = store.quietPrefs.quietHours.end
        }
        if store.quietPrefs.quietHours.enabled {
            TextField(aurumText(store.language, "开始（HH:mm）", "Start (HH:mm)"), text: $start)
                .onSubmit { saveClocks() }
            TextField(aurumText(store.language, "结束（HH:mm）", "End (HH:mm)"), text: $end)
                .onSubmit { saveClocks() }
            Text("时段内不弹出状态横幅。消息、信件仍会收下。跨午夜（如 22:00–08:00）有效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func saveClocks() {
        Task {
            await store.updatePrefs(
                quietHoursEnabled: true,
                quietHoursStart: start,
                quietHoursEnd: end
            )
        }
    }
}

struct LegacyInvitation: View {
    @EnvironmentObject private var store:AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var acceptCode = ""
    @State private var acceptToken = ""
    @State private var sending:Bool
    init(entry:PairingEntry) { _sending=State(initialValue:entry != .receive) }
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack { Text(aurumText(store.language, "两个人的连接", "Connection for two")).font(.title); Spacer(); Button(aurumText(store.language, "关闭", "Close")) { dismiss() } }
                Picker(aurumText(store.language, "操作", "Action"),selection:$sending) {
                    Text(aurumText(store.language, "邀请对方", "Invite partner")).tag(true)
                    Text(aurumText(store.language, "接受邀请", "Accept invitation")).tag(false)
                }.pickerStyle(.segmented)
                Text("只把邀请交给本人。配对后，请通过可信渠道逐组核对安全码。")
            if sending {
            Button(aurumText(store.language, "生成邀请码", "Generate invite code")) {
                Task { await store.createInvite(ttlHours: 24) }
            }
            .buttonStyle(.borderedProminent)
            .tint(AurumColors.accent(for: scheme))

            if let inv = store.latestInvite {
                VStack(alignment: .leading, spacing: 4) {
                    Text("最新邀请码：\(inv.inviteCode ?? "")")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    Text("邀请密语：\(inv.inviteToken ?? "")")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button(aurumText(store.language, "复制邀请信息", "Copy invite details")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            "code=\(inv.inviteCode ?? "") token=\(inv.inviteToken ?? "")",
                            forType: .string
                        )
                    }
                }
            }

            if let pending = store.bindingStatus.pendingInvites, !pending.isEmpty {
                ForEach(pending) { inv in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("待确认邀请 \(inv.inviteCode ?? inv.inviteId)").font(.callout)
                            Text(inv.status == "accepted" ? "对方已接受" : "等待对方接受").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if inv.status == "accepted" {
                            Button(aurumText(store.language, "确认配对", "Confirm pairing")) {
                                Task { await store.confirmInvite(inviteId: inv.inviteId, expectedInviteeVid: inv.inviteeVid) }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }

            } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("接受对方邀请").font(.subheadline.weight(.medium))
                HStack {
                    TextField(aurumText(store.language, "邀请码", "Invite code"), text: $acceptCode)
                    TextField("邀请密语", text: $acceptToken)
                    Button(aurumText(store.language, "接受", "Accept")) {
                        let c = acceptCode
                        let t = acceptToken
                        Task { await store.acceptInvite(code: c, token: t) }
                    }
                    .disabled(acceptCode.isEmpty || acceptToken.isEmpty)
                }
            }
            }
            }.padding(24)
        }.frame(width:500,height:460)
         .onChange(of:store.isBound) { if $0 { dismiss() } }
    }
}
