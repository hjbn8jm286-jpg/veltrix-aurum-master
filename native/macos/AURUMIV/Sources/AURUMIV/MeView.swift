import AppKit
import AURUMCore
import SwiftUI

/// Native macOS Settings / Me View (Chapter 5.5).
/// Binding & AURUM DOMAIN, safety number, device management & revocation, quiet mode,
/// Touch ID app lock, theme/contrast, encrypted backup, independent unbind, and collapsed diagnostics.
struct MeView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme

    @State private var acceptCode: String = ""
    @State private var acceptToken: String = ""
    @State private var customAliasInput: String = ""
    @State private var backupPassphrase: String = ""
    @State private var showUnbindConfirm: Bool = false
    @State private var showDiagnostics: Bool = false
    @State private var peerBundlePaste: String = ""

    var body: some View {
        Form {
            Section("产品模式") {
                LabeledContent("发行版", value: "\(AurumProductInfo.releaseName) · \(AurumProductInfo.codeName)")
                LabeledContent("当前空间", value: store.productMode?.enTitle ?? "未选择")
                LabeledContent("保险库", value: store.dataDirectory.path)
                Button("返回 VITA / OPERA 模式选择") {
                    store.returnToModeChooser()
                }
                Button("跨模式隔离探测 (probe-cross)") {
                    let r = store.probeCrossModeIsolation()
                    store.showBannerInternal(r.detail)
                }
            }

            Section("个人身份") {
                LabeledContent("显示名称", value: store.identity?.displayName ?? "Traveler")
                LabeledContent("AURUM 通信 ID", value: store.identity?.vid ?? "—")
                LabeledContent("本机设备", value: "\(store.identity?.deviceLabel ?? "macOS") (\(store.identity?.deviceId ?? "—"))")
                LabeledContent("核心后端", value: store.activeCoreBackend)
            }

            Section("唯一连接与 AURUM DOMAIN 专属域名") {
                if store.isBound, let b = store.bindingStatus.binding {
                    LabeledContent("连接状态", value: "已建立 1:1 唯一连接")
                    LabeledContent("唯一连接对象", value: b.peerDisplayName ?? b.peerVid)
                    if let dom = store.aurumDomain {
                        LabeledContent("VOS 私有域", value: dom.vosPrivateUri ?? "—")
                        LabeledContent("V-Mail Private 地址", value: dom.myVmailAddress ?? "—")
                        LabeledContent("公网 DNS 状态", value: (dom.publicDnsDeployed == true) ? "已部署" : "本地私有模式（未部署公网 DNS）")
                        HStack {
                            TextField("提议双方确认的自定义别名", text: $customAliasInput)
                            Button("提议") {
                                let a = customAliasInput
                                customAliasInput = ""
                                Task { await store.proposeCustomDomainAlias(a) }
                            }
                            .disabled(customAliasInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if dom.pendingCustomAlias != nil {
                                Button("确认对方提议") {
                                    Task { await store.confirmCustomDomainAlias() }
                                }
                            }
                        }
                    }
                    if store.zeroPythonMode {
                        Button("复制回复配对码") {
                            Task {
                                if let code = await store.exportOwnIdentityBundleJSON() {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(code,forType:.string)
                                    store.statusBanner = "请通过可信渠道交给对方并核对安全码"
                                }
                            }
                        }
                    }
                    Button("解除唯一绑定（任意一方可独立退出）", role: .destructive) {
                        showUnbindConfirm = true
                    }
                } else {
                    LabeledContent("连接状态", value: "未绑定（当前无有效连接）")
                    if !store.zeroPythonMode {
                        Button("生成 1:1 邀请码") {
                            Task { await store.createInvite(ttlHours: 24) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AurumColors.accent(for: scheme))

                        if let inv = store.latestInvite {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("最新邀请码：\(inv.inviteCode ?? "")")
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                Text("邀请令牌：\(inv.inviteToken ?? "")")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                Button("复制邀请信息") {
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
                                        Text("状态：\(inv.status ?? "pending")").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if inv.status == "accepted" {
                                        Button("双方主动确认绑定") {
                                            Task { await store.confirmInvite(inviteId: inv.inviteId, expectedInviteeVid: inv.inviteeVid) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("接受对方邀请").font(.subheadline.weight(.medium))
                            HStack {
                                TextField("邀请码", text: $acceptCode)
                                TextField("邀请令牌", text: $acceptToken)
                                Button("接受") {
                                    let c = acceptCode
                                    let t = acceptToken
                                    Task { await store.acceptInvite(code: c, token: t) }
                                }
                                .disabled(acceptCode.isEmpty || acceptToken.isEmpty)
                            }
                        }

                    }
                    if store.zeroPythonMode {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text(aurumText(store.language, "无脚本核心身份包互绑（双方各粘贴一次）", "Identity-bundle bind without the script core (each side pastes once)"))
                                .font(.subheadline.weight(.medium))
                            Text("先由一方分享配对码，另一方导入后复制回复配对码发回。双方核对安全码后，由生成回复码的一方先发送消息。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("复制本机身份包") {
                                    Task {
                                        if let json = await store.exportOwnIdentityBundleJSON() {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(json, forType: .string)
                                            store.statusBanner = "本机身份包已复制"
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            TextEditor(text: $peerBundlePaste)
                                .font(.caption.monospaced())
                                .frame(minHeight: 72)
                            Button("粘贴对方身份包并绑定") {
                                let json = peerBundlePaste
                                peerBundlePaste = ""
                                Task { await store.bindWithPeerIdentityBundleJSON(json) }
                            }
                            .disabled(peerBundlePaste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }

            Section("安全验证与已授权设备") {
                if !store.safetyNumber.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("双方安全号码（60 位指纹）").font(.caption).foregroundStyle(.secondary)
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
                                Button("标记已核验") {
                                    Task { await store.markSafetyVerified() }
                                }
                            }
                        }
                    }
                } else {
                    Text("建立唯一绑定后显示双方安全号码。").font(.caption).foregroundStyle(.secondary)
                }

                ForEach(store.devices) { dev in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(dev.deviceLabel ?? dev.deviceId)
                            Text(dev.status ?? "active").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if dev.status == "active" && dev.deviceId != store.identity?.deviceId {
                            Button("撤销设备", role: .destructive) {
                                Task { await store.revokeDevice(dev.deviceId) }
                            }
                        }
                    }
                }
            }

            Section(aurumText(store.language, "免打扰、隐私、安全锁与显示", "Quiet, privacy, lock, and display")) {
                Picker(aurumText(store.language, "界面语言", "Language"), selection: Binding(
                    get: { store.language },
                    set: { store.setLanguage($0) }
                )) {
                    ForEach(AurumLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                Toggle("静谧免打扰模式", isOn: Binding(
                    get: { store.quietPrefs.quietMode },
                    set: { v in Task { await store.updatePrefs(quietMode: v) } }
                ))
                QuietHoursControls()
                Toggle("允许发送已读回执（默认关闭）", isOn: Binding(
                    get: { store.quietPrefs.readReceiptsEnabled },
                    set: { v in Task { await store.updatePrefs(readReceipts: v) } }
                ))
                Toggle("高对比度无障碍模式", isOn: Binding(
                    get: { store.highContrast },
                    set: { v in
                        store.highContrast = v
                        Task { await store.updatePrefs(highContrast: v) }
                    }
                ))
                Picker("外观主题", selection: Binding(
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
                Toggle("启用触控 ID / 系统密码应用锁（启动、失焦或系统空闲 5 分钟后锁定）", isOn: Binding(
                    get: { store.biometricLockEnabled },
                    set: { store.setBiometricLockEnabled($0) }
                ))
                HStack {
                    Text("立即锁定")
                    Spacer()
                    Button("锁定应用 (⌘L)") {
                        store.lockApp()
                    }
                }
            }

            Section("加密备份与数据主权") {
                HStack {
                    SecureField("设置备份加密口令（≥ 8 位）", text: $backupPassphrase)
                    Button("导出加密备份…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "aurum-iv-encrypted-backup.aurumbak"
                        if panel.runModal() == .OK, let url = panel.url {
                            let bp = backupPassphrase
                            backupPassphrase = ""
                            Task { await store.exportEncryptedBackup(passphrase: bp, to: url) }
                        }
                    }
                    .disabled(backupPassphrase.count < 8)
                    Button("恢复加密备份…") {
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
                    Button("只验证备份与附件…") {
                        let panel = NSOpenPanel()
                        if panel.runModal() == .OK, let url = panel.url {
                            let bp = backupPassphrase
                            backupPassphrase = ""
                            Task { await store.verifyHistory(url,password:bp) }
                        }
                    }.disabled(backupPassphrase.count < 8)
                    Text("导出前请发完待发项目。0.9.1 迁移备份包含聊天、书信、共享记录和可用附件。请在未配对的空资料库恢复，随后重新配对。原设备会话不会启用。").font(.caption)
                    Text("系统通知只提示有新消息，始终隐藏消息正文。").font(.caption)
                }
                Text(store.zeroPythonMode
                     ? "Zero-Python：AES-256-GCM 口令备份（Rust 核心）"
                     : "Hybrid：Scrypt + AES-256-GCM 口令备份（IPC）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button("导出个人明文归档（永不受一年纪念书限制）…") {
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
                    Text(store.diagnosticsJSON)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(.vertical, 6)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Me · 我的")
        .navigationSubtitle("个人资料、唯一绑定、专属域名与安全设置")
        .confirmationDialog("确认解除当前唯一绑定？", isPresented: $showUnbindConfirm, titleVisibility: .visible) {
            Button("确认独立解除绑定", role: .destructive) {
                Task { await store.unbindRelationship() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("解除绑定不需要对方批准。解绑后将停止新消息与旧关系未来书信投递，旧专属域名永久退役，但你仍可导出有权访问的个人历史数据。")
        }
    }
}

/// Scheduled quiet window. Messages still arrive; status banners stay hidden inside the window.
private struct QuietHoursControls: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var start: String = "22:00"
    @State private var end: String = "08:00"

    var body: some View {
        Toggle("安静时段", isOn: Binding(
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
            TextField("开始（HH:mm）", text: $start)
                .onSubmit { saveClocks() }
            TextField("结束（HH:mm）", text: $end)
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
