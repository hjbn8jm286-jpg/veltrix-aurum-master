import AURUMCore
import SwiftUI

// MARK: - 6. Proposals & Decisions

struct OperaMeetingProposalsSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var authorId = ""
    @State private var title = ""
    @State private var summary = ""
    @State private var evidence = ""
    @State private var safetyOK = true
    @State private var regressionOK = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "提交会议提案（带证据与安全门禁）", "Submit Proposal with Evidence & Safety Gates")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker(aurumText(store.language, "提案人", "Author"), selection: $authorId) {
                            Text(aurumText(store.language, "选择提案人", "Select author")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        TextField(aurumText(store.language, "提案标题", "Proposal title"), text: $title).textFieldStyle(.roundedBorder)
                    }
                    TextField(aurumText(store.language, "提案摘要", "Summary"), text: $summary).textFieldStyle(.roundedBorder)
                    TextField(aurumText(store.language, "证据说明", "Evidence note"), text: $evidence).textFieldStyle(.roundedBorder)
                    HStack {
                        Toggle(aurumText(store.language, "安全门禁通过", "Safety Gate Passed"), isOn: $safetyOK)
                        Toggle(aurumText(store.language, "回归检查通过", "Regression Check Passed"), isOn: $regressionOK)
                        Spacer()
                        Button(aurumText(store.language, "提交提案", "Submit Proposal")) {
                            guard let meetingId = engine.state.activeSessionId else {
                                report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                                return
                            }
                            do {
                                let ev = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
                                let p = try engine.createProposal(
                                    meetingId: meetingId,
                                    authorId: authorId,
                                    title: title,
                                    summary: summary,
                                    evidenceNotes: ev.isEmpty ? [] : [ev]
                                )
                                title = ""; summary = ""; evidence = ""
                                report("\(aurumText(store.language, "已提交提案", "Submitted proposal")): \(p.title)", false)
                            } catch {
                                report(error.localizedDescription, true)
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "提案列表", "Proposals")) {
                VStack(alignment: .leading, spacing: 8) {
                    if engine.state.proposals.isEmpty {
                        Text(aurumText(store.language, "暂无提案。", "No proposals yet.")).foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.state.proposals) { p in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.title).font(.callout.weight(.semibold))
                                    Text("\(p.status.rawValue) · \(aurumText(store.language, "证据数", "Evidence")): \(p.evidenceNotes.count)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(aurumText(store.language, "运行门禁", "Run Gates")) {
                                    do {
                                        _ = try engine.evaluateProposalGates(proposalId: p.id, safetyOK: safetyOK, regressionOK: regressionOK, score: 1.0)
                                        report(aurumText(store.language, "门禁校验通过", "Safety and regression gates passed"), false)
                                    } catch {
                                        report(error.localizedDescription, true)
                                    }
                                }
                                Button(aurumText(store.language, "采纳", "Accept")) {
                                    do {
                                        _ = try engine.acceptProposal(proposalId: p.id, approverId: p.authorId)
                                        report(aurumText(store.language, "已采纳提案", "Proposal accepted"), false)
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

// MARK: - 7. Decision Review & Objections

struct OperaMeetingReviewSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var decisionBody = ""
    @State private var reviewerId = ""
    @State private var objectionBody = ""
    @State private var outcome: DecisionReviewOutcome = .upheld
    @State private var amendmentText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "记录会议决策", "Record Meeting Decision")) {
                HStack {
                    TextField(aurumText(store.language, "决策内容", "Decision text"), text: $decisionBody)
                        .textFieldStyle(.roundedBorder)
                    Button(aurumText(store.language, "写入哈希链", "Record Decision")) {
                        guard let meetingId = engine.state.activeSessionId else {
                            report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                            return
                        }
                        do {
                            let d = try engine.recordDecision(meetingId: meetingId, body: decisionBody)
                            decisionBody = ""
                            report("\(aurumText(store.language, "已记录决策", "Recorded decision")) (SHA-256: \(d.sha256.prefix(12)))", false)
                        } catch {
                            report(error.localizedDescription, true)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "多视角评审、异议与防篡改校验", "Multi-Perspective Review, Objections & Hash Verification")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker(aurumText(store.language, "评审人", "Reviewer"), selection: $reviewerId) {
                            Text(aurumText(store.language, "选择评审人", "Select reviewer")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        TextField(aurumText(store.language, "异议或反证说明", "Objection or counter-evidence"), text: $objectionBody)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Picker(aurumText(store.language, "评审结论", "Outcome"), selection: $outcome) {
                            Text(aurumText(store.language, "维持原判", "Upheld")).tag(DecisionReviewOutcome.upheld)
                            Text(aurumText(store.language, "修订通过", "Amended")).tag(DecisionReviewOutcome.amended)
                            Text(aurumText(store.language, "退回重议", "Remanded")).tag(DecisionReviewOutcome.remanded)
                            Text(aurumText(store.language, "撤销决策", "Revoked")).tag(DecisionReviewOutcome.revoked)
                        }
                        if outcome == .amended {
                            TextField(aurumText(store.language, "修订文本", "Amendment text"), text: $amendmentText)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    ForEach(engine.state.decisions) { d in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.body).font(.callout.weight(.medium))
                                Text("SHA-256: \(d.sha256.prefix(16))…").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(aurumText(store.language, "发起评审", "Open Review")) {
                                do {
                                    let r = try engine.openDecisionReview(decisionId: d.id, openerId: reviewerId, rightsOK: true)
                                    report("\(aurumText(store.language, "已开启决策评审", "Opened decision review")): \(r.id)", false)
                                } catch {
                                    report(error.localizedDescription, true)
                                }
                            }
                        }
                    }

                    ForEach(engine.state.reviews) { rev in
                        HStack {
                            Text("\(rev.id) · \(rev.status) · \(aurumText(store.language, "异议/反证", "Entries")): \(rev.counterEvidence.count)")
                                .font(.caption)
                            Spacer()
                            if rev.status == "open" {
                                Button(aurumText(store.language, "记录异议", "Add Objection")) {
                                    do {
                                        _ = try engine.attachCounterEvidence(
                                            reviewId: rev.id,
                                            participantId: reviewerId,
                                            body: objectionBody.isEmpty ? "Recorded objection" : objectionBody,
                                            isObjection: true,
                                            rightsOK: true
                                        )
                                        objectionBody = ""
                                        report(aurumText(store.language, "已记录异议并写入哈希链", "Recorded objection in hash chain"), false)
                                    } catch {
                                        report(error.localizedDescription, true)
                                    }
                                }
                                Button(aurumText(store.language, "结束评审", "Close Review")) {
                                    do {
                                        _ = try engine.closeDecisionReview(
                                            reviewId: rev.id,
                                            closerId: reviewerId,
                                            outcome: outcome,
                                            rightsOK: true,
                                            quorumOK: true,
                                            auditOK: true,
                                            amendment: amendmentText
                                        )
                                        report(aurumText(store.language, "评审已关闭且哈希链完整", "Review closed with verified hash chain"), false)
                                    } catch {
                                        report(error.localizedDescription, true)
                                    }
                                }
                            }
                            Button(aurumText(store.language, "校验哈希链", "Verify Chain")) {
                                do {
                                    try engine.verifyDecisionReviewChain(reviewId: rev.id)
                                    report(aurumText(store.language, "哈希链完整性校验通过", "Hash chain integrity verified"), false)
                                } catch {
                                    report(error.localizedDescription, true)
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

// MARK: - 8. Shared Meeting Notes

struct OperaMeetingNotesSection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var ownerId = ""
    @State private var recipientId = ""
    @State private var noteTitle = ""
    @State private var noteBody = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "创建可撤销共享纪要", "Create Revocable Shared Note")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker(aurumText(store.language, "创建者", "Owner"), selection: $ownerId) {
                            Text(aurumText(store.language, "选择创建者", "Select owner")).tag("")
                            ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                        }
                        TextField(aurumText(store.language, "纪要标题", "Note title"), text: $noteTitle).textFieldStyle(.roundedBorder)
                    }
                    TextField(aurumText(store.language, "纪要正文（禁止包含私钥或凭据）", "Note content (no keys or credentials)"), text: $noteBody)
                        .textFieldStyle(.roundedBorder)
                    Button(aurumText(store.language, "保存共享纪要", "Create Shared Note")) {
                        guard let meetingId = engine.state.activeSessionId else {
                            report(aurumText(store.language, "请先创建或选择会议", "Create or select a meeting first"), true)
                            return
                        }
                        do {
                            let n = try engine.createSharedNote(
                                meetingId: meetingId,
                                ownerId: ownerId,
                                title: noteTitle,
                                body: noteBody,
                                rightsOK: true
                            )
                            noteTitle = ""; noteBody = ""
                            report("\(aurumText(store.language, "已创建共享纪要", "Created shared note")): \(n.title)", false)
                        } catch {
                            report(error.localizedDescription, true)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "授权与撤销访问", "Access Grants & Revocation")) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(aurumText(store.language, "授权接收人", "Recipient"), selection: $recipientId) {
                        Text(aurumText(store.language, "选择接收人", "Select recipient")).tag("")
                        ForEach(engine.state.participants) { p in Text(p.displayName).tag(p.id) }
                    }
                    ForEach(engine.state.sharedNotes) { note in
                        HStack {
                            Text(note.title).font(.callout.weight(.medium))
                            Spacer()
                            Button(aurumText(store.language, "授予阅读权限", "Grant Read")) {
                                do {
                                    let g = try engine.grantSharedNoteAccess(noteId: note.id, ownerId: note.ownerId, recipientId: recipientId, ownerConfirmed: true)
                                    report("\(aurumText(store.language, "已授予共享权限", "Granted note access")): \(g.id)", false)
                                } catch {
                                    report(error.localizedDescription, true)
                                }
                            }
                        }
                    }
                    ForEach(engine.state.sharedNoteGrants) { grant in
                        HStack {
                            Text("\(grant.id) · \(grant.revoked ? aurumText(store.language, "已撤销", "Revoked") : aurumText(store.language, "有效", "Active"))")
                                .font(.caption)
                            Spacer()
                            if !grant.revoked {
                                Button(aurumText(store.language, "立即撤销", "Revoke Now")) {
                                    do {
                                        try engine.revokeSharedNoteAccess(grantId: grant.id, ownerId: grant.ownerId, ownerConfirmed: true)
                                        report(aurumText(store.language, "已立即撤销共享访问", "Revoked shared note access"), false)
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

// MARK: - 9. Local Identity & Connections

struct OperaMeetingIdentitySection: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject var engine: OperaMeetingEngine
    let report: (String, Bool) -> Void

    @State private var peerId = ""
    @State private var peerEndpoint = ""
    @State private var peerPublicKey = ""

    var body: some View {
        let status = engine.identityBridge.status()
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(aurumText(store.language, "本机 Ed25519 身份（macOS 钥匙串）", "Local Ed25519 Identity (macOS Keychain)")) {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(aurumText(store.language, "本机节点", "Local Node"), value: status.nodeId)
                    LabeledContent(aurumText(store.language, "公钥指纹", "Key Fingerprint"), value: status.fingerprint)
                    LabeledContent(
                        aurumText(store.language, "密钥存储位置", "Key Storage"),
                        value: status.storageKind == .macosKeychain
                            ? aurumText(store.language, "macOS 钥匙串", "macOS Keychain")
                            : aurumText(store.language, "本机受限文件回退", "Local Fallback File")
                    )
                    Button(aurumText(store.language, "执行本机签名自检", "Run Local Signature Self-Check")) {
                        do {
                            let evt = try engine.identityBridge.createSignedEvent(kind: "self_check", payload: ["node": status.nodeId])
                            _ = try engine.identityBridge.verifyAndAcceptEvent(evt)
                            report(aurumText(store.language, "本机 Ed25519 签名与防重放校验通过", "Local Ed25519 signature and replay check passed"), false)
                        } catch {
                            report(error.localizedDescription, true)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(aurumText(store.language, "双机签名事件桥接", "Dual-Node Signed Event Bridge")) {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(
                        aurumText(store.language, "第二台 Mac 状态", "Second Mac Status"),
                        value: engine.identityBridge.remotePeerConfigured()
                            ? aurumText(store.language, "已配对远程节点", "Remote peer paired")
                            : aurumText(store.language, "等待第二台 Mac（未配对）", "Awaiting second Mac")
                    )
                    TextField(aurumText(store.language, "对端节点 ID", "Peer Node ID"), text: $peerId).textFieldStyle(.roundedBorder)
                    TextField(aurumText(store.language, "对端地址 (https://...)", "Peer Endpoint (https://...)"), text: $peerEndpoint).textFieldStyle(.roundedBorder)
                    TextField(aurumText(store.language, "对端 Ed25519 公钥 (Base64)", "Peer Ed25519 Public Key (Base64)"), text: $peerPublicKey).textFieldStyle(.roundedBorder)
                    Button(aurumText(store.language, "配对远程节点", "Pair Remote Peer")) {
                        do {
                            let peer = try engine.identityBridge.pairPeer(peerId: peerId, endpointURL: peerEndpoint, publicKeyBase64: peerPublicKey)
                            report("\(aurumText(store.language, "已配对节点", "Paired peer")): \(peer.id)", false)
                        } catch {
                            report(error.localizedDescription, true)
                        }
                    }
                    LabeledContent(aurumText(store.language, "已验签事件数", "Verified Events"), value: "\(engine.identityBridge.recentVerifiedEvents().count)")
                }
                .padding(8)
            }
        }
    }
}

