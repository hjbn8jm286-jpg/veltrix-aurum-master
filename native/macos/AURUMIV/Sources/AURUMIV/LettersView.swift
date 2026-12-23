import AppKit
import AURUMCore
import SwiftUI

/// Native SwiftUI Letters View — Powered by V-Mail Private (Chapter 5.2).
/// Zero WebView, zero redirect to public V-Mail.
struct LettersView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme

    @State private var selectedLetterId: String?
    @State private var searchText: String = ""
    @State private var showComposeSheet: Bool = false
    @State private var showCapsuleSheet: Bool = false

    private var filteredLetters: [AurumLetter] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.letters }
        return store.letters.filter { l in
            ((l.title ?? "") + " " + (l.body ?? "")).lowercased().contains(q)
        }
    }

    private var selectedLetter: AurumLetter? {
        filteredLetters.first(where: { $0.id == selectedLetterId }) ?? filteredLetters.first
    }

    var body: some View {
        HSplitView {
            // Left column: native letter list
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "envelope.badge.shield.half.filled")
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Text(aurumText(store.language, "私人书信", "Private letters"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(AurumColors.card(for: scheme))

                Divider()

                if filteredLetters.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "envelope.open")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(aurumText(store.language, "还没有私人书信", "No private letters yet"))
                            .font(.headline)
                        Text(aurumText(store.language, "无需填写收件人，默认通过独立私人邮件域寄给当前唯一连接对象。", "No recipient needed — letters go directly to your bound partner."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filteredLetters, selection: $selectedLetterId) { letter in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(letter.title ?? "私人书信")
                                    .font(.headline)
                                    .lineLimit(1)
                                Spacer()
                                if letter.isCapsule == true {
                                    Label(
                                        letter.stationery == "time_capsule" ? "时间胶囊" : "未来书信",
                                        systemImage: letter.stationery == "time_capsule" ? "lock.rectangle.on.rectangle" : "clock"
                                    )
                                    .font(.caption2)
                                    .foregroundStyle(AurumColors.accent(for: scheme))
                                }
                            }
                            Text(letter.locked == true ? "尚未到达预定送达时间（定时投递）" : (letter.body ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Text(letter.createdAt?.prefix(16).replacingOccurrences(of: "T", with: " ") ?? "")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .tag(letter.id)
                    }
                }
            }
            .frame(minWidth: 260, idealWidth: 310, maxWidth: 380)

            // Right column: native letter reader
            if let letter = selectedLetter {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(letter.title ?? "私人书信")
                                    .font(.system(.title, design: .serif).weight(.semibold))
                                HStack(spacing: 8) {
                                    Text(letter.senderName ?? (letter.direction == "out" ? "我" : store.peerDisplayName))
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                Task {
                                    await store.saveLetterToMemory(
                                        title: letter.title ?? "珍藏书信",
                                        body: letter.body ?? ""
                                    )
                                }
                            } label: {
                                Label(aurumText(store.language, "保存至 Memory", "Save to Memory"), systemImage: "bookmark")
                            }
                            .disabled(letter.locked == true)

                            Button {
                                exportLetter(letter)
                            } label: {
                                Label(aurumText(store.language, "导出", "Export"), systemImage: "square.and.arrow.up")
                            }
                            .disabled(letter.locked == true)
                        }

                        Divider()

                        if letter.locked == true {
                            VStack(spacing: 10) {
                                Image(systemName: letter.stationery == "time_capsule" ? "lock.rectangle.on.rectangle" : "clock.badge.checkmark")
                                    .font(.largeTitle)
                                    .foregroundStyle(AurumColors.accent(for: scheme))
                                Text(letter.stationery == "time_capsule" ? "时间胶囊尚未解锁" : "未来书信定时投递中")
                                    .font(.headline)
                                Text("预定解锁/送达：\(letter.unlockAt ?? "未指定")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(AurumTimeCapsule.defaultHonestyNote)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        } else {
                            Text(letter.body ?? "")
                                .font(.system(.body, design: .serif))
                                .lineSpacing(6)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(28)
                }
                .background(AurumColors.canvas(for: scheme))
            } else {
                VStack(spacing: 12) {
                    Text(aurumText(store.language, "选择一封书信阅读，或点击右上角写一封信。", "Select a letter to read, or write a new one."))
                        .foregroundStyle(.secondary)
                    if let pairDom = store.aurumDomain?.vmailPrivateDomain {
                        Text("\(aurumText(store.language, "专属加密域", "Encrypted pair domain"))：\(pairDom)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let addr = store.aurumDomain?.myVmailAddress {
                        Text("\(aurumText(store.language, "匿名私人信箱", "Opaque private mailbox"))：\(addr)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AurumColors.canvas(for: scheme))
            }
        }
        .navigationTitle(aurumText(store.language, "书信", "Letters"))
        .navigationSubtitle(store.aurumDomain?.myVmailAddress ?? aurumText(store.language, "只寄给当前唯一连接的人", "Only to your one connected person"))
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索私人书信")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await store.syncCartaLetters() }
                } label: {
                    Label(aurumText(store.language, "同步加密书信", "Sync encrypted letters"), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!store.isBound)
                Button {
                    showCapsuleSheet = true
                } label: {
                    Label(aurumText(store.language, "时间胶囊", "Time capsule"), systemImage: "lock.rectangle.on.rectangle")
                }
                .disabled(!store.isBound)
                Button {
                    showComposeSheet = true
                } label: {
                    Label(aurumText(store.language, "写一封信", "Write a letter"), systemImage: "square.and.pencil")
                }
                .disabled(!store.isBound)
            }
        }
        .sheet(isPresented: $showComposeSheet) {
            ComposeLetterSheet().environmentObject(store)
        }
        .sheet(isPresented: $showCapsuleSheet) {
            CreateTimeCapsuleSheet().environmentObject(store)
        }
        .onAppear {
            store.reloadTimeCapsules()
            store.mergeCapsulesIntoLetters()
        }
    }

    private func exportLetter(_ letter: AurumLetter) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(letter.title ?? "AURUM-Letter").md"
        if panel.runModal() == .OK, let url = panel.url {
            let content = "# \(letter.title ?? "私人书信")\n\n\(letter.body ?? "")\n"
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

private struct CreateTimeCapsuleSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""
    @State private var message: String = ""
    @State private var unlockDate: Date = Date().addingTimeInterval(86400 * 30)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(aurumText(store.language, "创建时间胶囊", "Create time capsule")).font(.title3.weight(.semibold))
                    Text("密封给未来的你们 · \(store.peerDisplayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(aurumText(store.language, "取消", "Cancel")) { dismiss() }
            }

            TextField(aurumText(store.language, "标题", "Title"), text: $title)
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $message)
                .font(.system(.body, design: .serif))
                .frame(minHeight: 180)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

            DatePicker("解锁时刻", selection: $unlockDate, in: Date()...)
            Text(AurumTimeCapsule.defaultHonestyNote)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(aurumText(store.language, "密封时间胶囊", "Seal time capsule")) {
                    Task {
                        let ok = await store.createTimeCapsule(
                            title: title,
                            message: message,
                            unlockAt: unlockDate
                        )
                        if ok { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.isBound)
            }
        }
        .padding(20)
        .frame(width: 560, height: 460)
    }
}

private struct ComposeLetterSheet: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var stationery: String = "ivory_parchment"
    @State private var scheduleFuture: Bool = false
    @State private var deliverDate: Date = Date().addingTimeInterval(86400)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(aurumText(store.language, "撰写私人书信", "Write a private letter")).font(.title3.weight(.semibold))
                    Text(aurumText(
                        store.language,
                        "默认收件人：\(store.peerDisplayName) · 仅限当前独立私人邮件域（禁止抄送、密送与群发）",
                        "To: \(store.peerDisplayName) · this private mailbox only (no copies, blind copies, or groups)"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(aurumText(store.language, "取消", "Cancel")) { dismiss() }
            }

            TextField(aurumText(store.language, "书信标题", "Letter subject"), text: $title)
                .textFieldStyle(.roundedBorder)

            Picker(aurumText(store.language, "信纸样式", "Stationery"), selection: $stationery) {
                Text(aurumText(store.language, "古典象牙白", "Classic Ivory")).tag("ivory_parchment")
                Text(aurumText(store.language, "曜石深墨", "Obsidian Ink")).tag("obsidian_folio")
                Text(aurumText(store.language, "古典金边", "Gilded Classic")).tag("gold_seal")
            }
            .pickerStyle(.segmented)

            TextEditor(text: $bodyText)
                .font(.system(.body, design: .serif))
                .frame(minHeight: 220)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

            Toggle(aurumText(store.language, "设定为未来书信（定时投递）", "Schedule as future letter"), isOn: $scheduleFuture)
            if scheduleFuture {
                DatePicker("预计送达时间", selection: $deliverDate, in: Date()...)
                Text(aurumText(store.language, "说明：未来书信采用服务端/客户端定时投递机制，并非密码学时间锁。", "Note: Scheduled delivery uses timed dispatch, not a cryptographic time-lock."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button(aurumText(store.language, "存草稿", "Save draft")) {
                    Task {
                        await store.saveLetterDraft(title: title.isEmpty ? "草稿" : title, body: bodyText)
                        dismiss()
                    }
                }
                .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button(aurumText(store.language, "寄出", "Send")) {
                    let iso = scheduleFuture ? ISO8601DateFormatter().string(from: deliverDate) : nil
                    Task {
                        await store.sendLetter(
                            title: title.isEmpty ? "私人书信" : title,
                            body: bodyText,
                            stationery: stationery,
                            deliverAtISO: iso
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 520)
    }
}
