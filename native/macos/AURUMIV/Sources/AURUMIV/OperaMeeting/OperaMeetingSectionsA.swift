import AURUMCore
import AppKit
import SwiftUI

// MARK: - 1. Meeting Overview

struct OperaMeetingOverviewSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var sessionTitle = ""
    @State private var inviteId = ""
    @State private var selectedHostId = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "快速会议操作", "Quick Meeting Actions")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField(aurumText(store.language, "会议 ID / 邀请名", "Meeting ID / invite"), text: $inviteId)
                            .textFieldStyle(.roundedBorder)
                        Button(aurumText(store.language, "邀请", "Invite")) {
                            store.ensureOperaRelationActive()
                            let id = inviteId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let res = store.invokeOpera(id.isEmpty ? "meet invite" : "meet invite \(id)")
                            report(res, false)
                        }
                        Button(aurumText(store.language, "加入", "Join")) {
                            store.ensureOperaRelationActive()
                            let id = inviteId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let res = store.invokeOpera(id.isEmpty ? "meet join" : "meet join \(id)")
                            report(res, false)
                        }
                        Button(aurumText(store.language, "离开", "Leave")) {
                            let res = store.invokeOpera("meet leave")
                            report(res, false)
                        }
                    }
                    Divider()
                    HStack {
                        TextField(aurumText(store.language, "新会议主题", "New meeting title"), text: $sessionTitle)
                            .textFieldStyle(.roundedBorder)
                        Picker(aurumText(store.language, "主持人", "Host"), selection: $selectedHostId) {
                            Text(aurumText(store.language, "选择主持人", "Select host")).tag("")
                            ForEach(engine.state.participants) { p in
                                Text(p.displayName).tag(p.id)
                            }
                        }
                        .frame(maxWidth: 180)
                        Button(aurumText(store.language, "创建会议", "Create Meeting")) {
                            do {
                                let hostId: String
                                if !selectedHostId.isEmpty {
                                    hostId = selectedHostId
                                } else if let first = engine.state.participants.first(where: { $0.isolation == .ordinary }) {
                                    hostId = first.id
                                } else {
                                    let created = try engine.registerParticipant(displayName: aurumText(store.language, "本机主持人", "Local Host"), role: "host")
                                    hostId = created.id
                                }
                                let title = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                let s = try engine.createSession(title: title.isEmpty ? aurumText(store.language, "工作会议", "Workspace Meeting") : title, hostParticipantId: hostId)
                                sessionTitle = ""
                                report("\(aurumText(store.language, "已创建会议", "Created meeting")): \(s.title)", false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "会议列表与状态", "Meetings & Status")) {
                VStack(alignment: .leading, spacing: 8) {
                    if engine.state.sessions.isEmpty {
                        Text(aurumText(store.language, "暂无本地会议记录，点击上方「创建会议」开始。", "No meetings yet. Create a meeting above to begin."))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.state.sessions) { s in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.title).font(.headline)
                                    Text("ID: \(s.id) · \(s.isFrozen ? aurumText(store.language, "已冻结", "Frozen") : aurumText(store.language, "活跃", "Active"))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(s.isFrozen ? aurumText(store.language, "解冻", "Unfreeze") : aurumText(store.language, "冻结", "Freeze")) {
                                    do {
                                        try engine.setSessionFrozen(s.id, frozen: !s.isFrozen)
                                        report(aurumText(store.language, "已更新会议状态", "Updated meeting status"), false)
                                    } catch {
                                        report(error.localizedDescription, true)
                                    }
                                }
                                Button(aurumText(store.language, "设为当前", "Select")) {
                                    engine.selectSession(s.id)
                                }
                                .disabled(engine.state.activeSessionId == s.id)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "运行摘要", "Runtime Summary")) {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(aurumText(store.language, "参会成员数", "Participants"), value: "\(engine.state.participants.count)")
                    LabeledContent(aurumText(store.language, "活跃音视频轨道", "Active Media Tracks"), value: "\(engine.state.tracks.filter { $0.state == .published }.count)")
                    LabeledContent(aurumText(store.language, "提案数", "Proposals"), value: "\(engine.state.proposals.count)")
                    LabeledContent(aurumText(store.language, "决策评审数", "Decision Reviews"), value: "\(engine.state.reviews.count)")
                    LabeledContent(aurumText(store.language, "共享纪要数", "Shared Notes"), value: "\(engine.state.sharedNotes.count)")
                }
                .padding(8)
            }
        }
    }
}

// MARK: - 2. Capture & Annotation

struct OperaMeetingCaptureSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var cropX = "0.05"
    @State private var cropY = "0.05"
    @State private var cropW = "0.90"
    @State private var cropH = "0.90"
    @State private var strokeHex = "#C9A86A"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "画面采集、拉直与裁剪", "Capture, Straighten & Crop")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button(aurumText(store.language, "旋转 90°", "Rotate 90°")) {
                            engine.updateCaptureState { $0.quarterTurns = ($0.quarterTurns + 1) % 4 }
                            report(aurumText(store.language, "已旋转画面方向", "Rotated capture orientation"), false)
                        }
                        Toggle(aurumText(store.language, "水平镜像", "Mirror"), isOn: Binding(
                            get: { engine.state.captureState.mirrored },
                            set: { v in engine.updateCaptureState { $0.mirrored = v } }
                        ))
                        Toggle(aurumText(store.language, "文字清晰增强", "Text Clarity"), isOn: Binding(
                            get: { engine.state.captureState.textClarity },
                            set: { v in engine.updateCaptureState { $0.textClarity = v } }
                        ))
                        Toggle(aurumText(store.language, "锐化", "Sharpen"), isOn: Binding(
                            get: { engine.state.captureState.sharpening },
                            set: { v in engine.updateCaptureState { $0.sharpening = v } }
                        ))
                    }
                    HStack(spacing: 10) {
                        Button(aurumText(store.language, "应用四角透视拉直", "Apply 4-Corner Straighten")) {
                            engine.updateCaptureState {
                                $0.straightenCorners = [
                                    CapturePoint(x: 0.04, y: 0.04),
                                    CapturePoint(x: 0.96, y: 0.04),
                                    CapturePoint(x: 0.96, y: 0.96),
                                    CapturePoint(x: 0.04, y: 0.96),
                                ]
                            }
                            report(aurumText(store.language, "已启用四角透视拉直", "Applied 4-corner perspective straighten"), false)
                        }
                        Button(aurumText(store.language, "清除拉直", "Clear Straighten")) {
                            engine.updateCaptureState { $0.straightenCorners = [] }
                        }
                    }
                    HStack(spacing: 8) {
                        Text(aurumText(store.language, "裁剪区域 (0–1)", "Crop Region (0–1)"))
                        TextField("X", text: $cropX).frame(width: 56).textFieldStyle(.roundedBorder)
                        TextField("Y", text: $cropY).frame(width: 56).textFieldStyle(.roundedBorder)
                        TextField("W", text: $cropW).frame(width: 56).textFieldStyle(.roundedBorder)
                        TextField("H", text: $cropH).frame(width: 56).textFieldStyle(.roundedBorder)
                        Button(aurumText(store.language, "应用裁剪", "Apply Crop")) {
                            let rect = CaptureCropRect(
                                x: Double(cropX) ?? 0.05,
                                y: Double(cropY) ?? 0.05,
                                width: Double(cropW) ?? 0.90,
                                height: Double(cropH) ?? 0.90
                            )
                            engine.updateCaptureState { $0.cropRect = rect }
                            report(aurumText(store.language, "已更新裁剪区域", "Updated crop region"), false)
                        }
                        Button(aurumText(store.language, "重置裁剪", "Reset Crop")) {
                            engine.updateCaptureState { $0.cropRect = nil }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "标注图层", "Annotation Layer")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField(aurumText(store.language, "画笔颜色", "Stroke Color"), text: $strokeHex)
                            .frame(width: 110)
                            .textFieldStyle(.roundedBorder)
                        Button(aurumText(store.language, "添加高亮标注", "Add Highlight Stroke")) {
                            let stroke = CaptureAnnotationStroke(
                                points: [CapturePoint(x: 0.15, y: 0.25), CapturePoint(x: 0.85, y: 0.25)],
                                colorHex: strokeHex
                            )
                            engine.updateCaptureState { $0.annotations.append(stroke) }
                            report(aurumText(store.language, "已添加标注笔画", "Added annotation stroke"), false)
                        }
                        Button(aurumText(store.language, "撤销上一笔", "Undo Stroke")) {
                            engine.updateCaptureState { if !$0.annotations.isEmpty { $0.annotations.removeLast() } }
                        }
                        Button(aurumText(store.language, "清空标注", "Clear Annotations")) {
                            engine.updateCaptureState { $0.annotations.removeAll() }
                        }
                    }
                    LabeledContent(aurumText(store.language, "当前旋转次数", "Quarter Turns"), value: "\(engine.state.captureState.quarterTurns)")
                    LabeledContent(aurumText(store.language, "透视拉直点", "Straighten Corners"), value: "\(engine.state.captureState.straightenCorners.count)")
                    LabeledContent(aurumText(store.language, "标注笔画数", "Annotation Strokes"), value: "\(engine.state.captureState.annotations.count)")
                }
                .padding(8)
            }
        }
    }
}

// MARK: - 3. Multi-Track Audio & Video

struct OperaMeetingMediaSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var selectedParticipantId = ""
    @State private var selectedKind: MeetingTrackKind = .camera
    @State private var serverURL = ""
    @State private var apiKeyLabel = ""
    @State private var roomPrefix = "opera-meet"
    @State private var hasCreds = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "多轨音视频发布（摄像头 / 屏幕 / 麦克风）", "Multi-Track Publishing (Camera / Screen / Microphone)")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Picker(aurumText(store.language, "参会人", "Participant"), selection: $selectedParticipantId) {
                            Text(aurumText(store.language, "选择参会人", "Select participant")).tag("")
                            ForEach(engine.state.participants) { p in
                                Text(p.displayName).tag(p.id)
                            }
                        }
                        Picker(aurumText(store.language, "轨道类型", "Track"), selection: $selectedKind) {
                            Text(aurumText(store.language, "摄像头", "Camera")).tag(MeetingTrackKind.camera)
                            Text(aurumText(store.language, "屏幕共享", "Screen")).tag(MeetingTrackKind.screen)
                            Text(aurumText(store.language, "麦克风", "Microphone")).tag(MeetingTrackKind.microphone)
                        }
                        Button(aurumText(store.language, "发布轨道", "Publish Track")) {
                            guard let meetingId = engine.state.activeSessionId else {
                                report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                                return
                            }
                            do {
                                let track = try engine.publishTrack(meetingId: meetingId, participantId: selectedParticipantId, kind: selectedKind)
                                report("\(aurumText(store.language, "已发布轨道", "Published track")): \(track.kind.rawValue)", false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }

                    if engine.state.tracks.isEmpty {
                        Text(aurumText(store.language, "当前没有已发布的音视频轨道。", "No published audio/video tracks yet."))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.state.tracks) { track in
                            HStack {
                                Text("\(track.kind.rawValue) · \(track.state.rawValue)")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Button(aurumText(store.language, "静音", "Mute")) {
                                    _ = try? engine.setTrackState(trackId: track.id, newState: .muted)
                                }
                                Button(aurumText(store.language, "恢复", "Resume")) {
                                    _ = try? engine.setTrackState(trackId: track.id, newState: .published)
                                }
                                Button(aurumText(store.language, "停止", "Stop")) {
                                    _ = try? engine.setTrackState(trackId: track.id, newState: .stopped)
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "远程实时媒体服务器配置", "Remote Live Media Server Configuration")) {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(
                        aurumText(store.language, "连接状态", "Connection Status"),
                        value: engine.state.remoteMediaConfig.isRemoteConfigured
                            ? aurumText(store.language, "已配置远程服务器", "Remote server configured")
                            : aurumText(store.language, "未配置（不会伪装已连接）", "Not configured")
                    )
                    TextField(aurumText(store.language, "服务器地址 (wss://...)", "Server URL (wss://...)"), text: $serverURL)
                        .textFieldStyle(.roundedBorder)
                    TextField(aurumText(store.language, "凭据标签", "Credential Label"), text: $apiKeyLabel)
                        .textFieldStyle(.roundedBorder)
                    TextField(aurumText(store.language, "房间前缀", "Room Prefix"), text: $roomPrefix)
                        .textFieldStyle(.roundedBorder)
                    Toggle(aurumText(store.language, "已在钥匙串写入凭据", "Credentials Stored in Keychain"), isOn: $hasCreds)
                    Button(aurumText(store.language, "保存媒体配置", "Save Media Configuration")) {
                        engine.updateRemoteMediaConfig(RemoteMediaServerConfig(
                            serverURL: serverURL,
                            apiKeyLabel: apiKeyLabel,
                            roomPrefix: roomPrefix,
                            hasCredentialsConfigured: hasCreds
                        ))
                        report(aurumText(store.language, "已保存远程媒体配置", "Saved remote media configuration"), false)
                    }
                }
                .padding(8)
                .onAppear {
                    serverURL = engine.state.remoteMediaConfig.serverURL
                    apiKeyLabel = engine.state.remoteMediaConfig.apiKeyLabel
                    roomPrefix = engine.state.remoteMediaConfig.roomPrefix
                    hasCreds = engine.state.remoteMediaConfig.hasCredentialsConfigured
                }
            }
        }
    }
}

// MARK: - 4. Participants & Permissions

struct OperaMeetingParticipantsSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var name = ""
    @State private var isolation: MeetingIsolationClass = .ordinary
    @State private var selectedParticipantId = ""
    @State private var capability = "camera"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "注册参会成员", "Register Participant")) {
                HStack {
                    TextField(aurumText(store.language, "成员名称", "Display name"), text: $name)
                        .textFieldStyle(.roundedBorder)
                    Picker(aurumText(store.language, "隔离分类", "Isolation"), selection: $isolation) {
                        Text(aurumText(store.language, "普通工作成员", "Standard Workspace")).tag(MeetingIsolationClass.ordinary)
                        Text(aurumText(store.language, "个人空间受保护主体", "Protected Personal Space")).tag(MeetingIsolationClass.aurumVita)
                    }
                    .frame(maxWidth: 210)
                    Button(aurumText(store.language, "添加成员", "Add Participant")) {
                        do {
                            let p = try engine.registerParticipant(displayName: name, isolation: isolation)
                            name = ""
                            report("\(aurumText(store.language, "已添加成员", "Registered participant")): \(p.displayName)", false)
                        } catch {
                            report(error.localizedDescription, true)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "最小能力授权与离会即撤", "Least-Privilege Grants & Revoke on Leave")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Picker(aurumText(store.language, "成员", "Participant"), selection: $selectedParticipantId) {
                            Text(aurumText(store.language, "选择成员", "Select participant")).tag("")
                            ForEach(engine.state.participants) { p in
                                Text(p.displayName).tag(p.id)
                            }
                        }
                        Picker(aurumText(store.language, "能力", "Capability"), selection: $capability) {
                            ForEach(Array(OperaMeetingEngine.allowedMeetingCapabilities).sorted(), id: \.self) { cap in
                                Text(cap).tag(cap)
                            }
                        }
                        .frame(maxWidth: 150)
                        Button(aurumText(store.language, "授权", "Grant")) {
                            guard let meetingId = engine.state.activeSessionId else {
                                report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                                return
                            }
                            do {
                                _ = try engine.grantCapability(meetingId: meetingId, participantId: selectedParticipantId, capability: capability)
                                report(aurumText(store.language, "已授予最小权限", "Granted least-privilege capability"), false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }

                    ForEach(engine.state.participants) { p in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.displayName).font(.callout.weight(.semibold))
                                Text(p.isolation == .aurumVita
                                     ? aurumText(store.language, "个人空间硬隔离主体（禁止入会）", "Hard-isolated personal subject (blocked from meetings)")
                                     : (p.inMeeting ? aurumText(store.language, "在会中", "In meeting") : aurumText(store.language, "未入会", "Not in meeting")))
                                    .font(.caption)
                                    .foregroundStyle(p.isolation == .aurumVita ? .orange : .secondary)
                            }
                            Spacer()
                            Button(aurumText(store.language, "入会", "Join")) {
                                guard let meetingId = engine.state.activeSessionId else { return }
                                do {
                                    try engine.joinMeeting(meetingId: meetingId, participantId: p.id)
                                    report("\(p.displayName) \(aurumText(store.language, "已加入会议", "joined meeting"))", false)
                                } catch {
                                    report(error.localizedDescription, true)
                                }
                            }
                            Button(aurumText(store.language, "离会并撤销权限", "Leave & Revoke")) {
                                guard let meetingId = engine.state.activeSessionId else { return }
                                do {
                                    let res = try engine.leaveMeeting(meetingId: meetingId, participantId: p.id)
                                    report("\(aurumText(store.language, "已离会并自动撤销", "Left and revoked")): \(res.revokedGrants) grants, \(res.stoppedTracks) tracks", false)
                                } catch {
                                    report(error.localizedDescription, true)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - 5. Meeting Handoff & Rollback

struct OperaMeetingHandoffSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var inviteId = "meet-handoff-01"
    @State private var topic = ""
    @State private var participantId = ""
    @State private var fromId = ""
    @State private var toId = ""
    @State private var mode: HostHandoverMode = .whole

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "工作空间会议交接（Active + 个人空间不自动入会）", "Workspace Meeting Handoff (Active + Zero Auto-Join)")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField(aurumText(store.language, "邀请 ID", "Invite ID"), text: $inviteId).textFieldStyle(.roundedBorder)
                        TextField(aurumText(store.language, "议题", "Topic"), text: $topic).textFieldStyle(.roundedBorder)
                        Picker(aurumText(store.language, "参会人", "Participant"), selection: $participantId) {
                            Text(aurumText(store.language, "选择参会人", "Select participant")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        Button(aurumText(store.language, "执行交接", "Run Handoff")) {
                            do {
                                let rec = try engine.performOperaHandoff(
                                    inviteId: inviteId,
                                    topic: topic.isEmpty ? "Workspace Review" : topic,
                                    participantId: participantId,
                                    relationState: "Active",
                                    vitaAuto: 0,
                                    requestedGrants: ["files", "screen"]
                                )
                                report("\(aurumText(store.language, "交接成功", "Handoff active")): \(rec.inviteId)", false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }
                    ForEach(engine.state.handoffs) { h in
                        HStack {
                            Text("\(h.inviteId) · \(h.topic) · \(h.revoked ? aurumText(store.language, "已撤销", "Revoked") : aurumText(store.language, "有效", "Active"))")
                                .font(.caption)
                            Spacer()
                            if !h.revoked {
                                Button(aurumText(store.language, "离会撤销", "Revoke on Leave")) {
                                    try? engine.leaveOperaHandoff(inviteId: h.inviteId)
                                    report(aurumText(store.language, "已撤销交接授权", "Revoked handoff grants"), false)
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "主持人交接、零继承边界与回滚", "Host Handover, Zero-Inheritance Boundary & Rollback")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker(aurumText(store.language, "移交方", "From"), selection: $fromId) {
                            Text(aurumText(store.language, "选择移交方", "Select outgoing")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        Picker(aurumText(store.language, "接任方", "To"), selection: $toId) {
                            Text(aurumText(store.language, "选择接任方", "Select incoming")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        Picker(aurumText(store.language, "模式", "Mode"), selection: $mode) {
                            Text(aurumText(store.language, "整体交接", "Whole")).tag(HostHandoverMode.whole)
                            Text(aurumText(store.language, "部分交接", "Partial")).tag(HostHandoverMode.partial)
                        }
                        Button(aurumText(store.language, "发起交接", "Propose Handover")) {
                            guard let meetingId = engine.state.activeSessionId else {
                                report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                                return
                            }
                            do {
                                let c = try engine.proposeHandover(meetingId: meetingId, fromParticipantId: fromId, toParticipantId: toId, mode: mode)
                                _ = try engine.verifyHandoverProvenance(caseId: c.id, rightsOK: true, hasConflict: false)
                                _ = try engine.isolateHandoverPayload(caseId: c.id, payload: ["tasks": "active", "mission": "handoff"])
                                _ = try engine.switchHandover(caseId: c.id, approverId: fromId)
                                report("\(aurumText(store.language, "已完成受控交接", "Completed controlled handover")): \(c.id)", false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }

                    ForEach(engine.state.handovers) { h in
                        HStack {
                            Text("\(h.id) · \(h.status.rawValue)")
                                .font(.caption)
                            Spacer()
                            if h.status == .switched {
                                Button(aurumText(store.language, "回滚交接", "Rollback")) {
                                    do {
                                        _ = try engine.rollbackHandover(caseId: h.id)
                                        report(aurumText(store.language, "已回滚至原主持人", "Rolled back to previous host"), false)
                                    } catch {
                                        report(error.localizedDescription, true)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }
}

