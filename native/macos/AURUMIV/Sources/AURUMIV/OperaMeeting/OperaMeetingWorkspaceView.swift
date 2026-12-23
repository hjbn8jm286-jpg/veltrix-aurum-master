import AURUMCore
import SwiftUI

enum OperaMeetingSection: String, CaseIterable, Identifiable, Hashable {
    case overview
    case capture
    case media
    case participants
    case handoff
    case proposals
    case review
    case sharedNotes
    case identity

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "rectangle.3.group"
        case .capture: return "viewfinder.rectangular"
        case .media: return "video.badge.waveform"
        case .participants: return "person.2.badge.key"
        case .handoff: return "arrow.left.arrow.right.circle"
        case .proposals: return "doc.badge.gearshape"
        case .review: return "checkmark.seal"
        case .sharedNotes: return "note.text"
        case .identity: return "key.icloud"
        }
    }

    func title(for language: AurumLanguage) -> String {
        switch self {
        case .overview:
            return aurumText(language, "会议总览", "Meeting Overview")
        case .capture:
            return aurumText(language, "画面采集与标注", "Capture & Annotation")
        case .media:
            return aurumText(language, "多轨音视频", "Multi-Track Audio & Video")
        case .participants:
            return aurumText(language, "参会权限与离会即撤", "Participants & Permissions")
        case .handoff:
            return aurumText(language, "会话交接与回滚", "Meeting Handoff & Rollback")
        case .proposals:
            return aurumText(language, "提案与安全门禁", "Proposals & Decisions")
        case .review:
            return aurumText(language, "决策评审与异议", "Decision Review & Objections")
        case .sharedNotes:
            return aurumText(language, "可撤销共享纪要", "Shared Meeting Notes")
        case .identity:
            return aurumText(language, "本机身份与连接", "Local Identity & Connections")
        }
    }
}

struct OperaMeetingWorkspaceView: View {
    @EnvironmentObject private var store: AurumAppStore
    @ObservedObject private var engine: OperaMeetingEngine
    @Environment(\.colorScheme) private var scheme
    @State private var selectedSection: OperaMeetingSection = .overview
    @State private var statusBanner: String = ""
    @State private var isErrorBanner: Bool = false

    init(engine: OperaMeetingEngine) {
        self.engine = engine
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()
            sectionTabs
            if !statusBanner.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isErrorBanner ? Color.red : AurumColors.accent(for: scheme))
                    Text(statusBanner)
                        .font(.callout)
                        .textSelection(.enabled)
                    Spacer()
                    Button(aurumText(store.language, "关闭", "Dismiss")) {
                        statusBanner = ""
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(AurumColors.card(for: scheme))
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedSection {
                    case .overview:
                        OperaMeetingOverviewSection(engine: engine, report: reportStatus)
                    case .capture:
                        OperaMeetingCaptureSection(engine: engine, report: reportStatus)
                    case .media:
                        OperaMeetingMediaSection(engine: engine, report: reportStatus)
                    case .participants:
                        OperaMeetingParticipantsSection(engine: engine, report: reportStatus)
                    case .handoff:
                        OperaMeetingHandoffSection(engine: engine, report: reportStatus)
                    case .proposals:
                        OperaMeetingProposalsSection(engine: engine, report: reportStatus)
                    case .review:
                        OperaMeetingReviewSection(engine: engine, report: reportStatus)
                    case .sharedNotes:
                        OperaMeetingNotesSection(engine: engine, report: reportStatus)
                    case .identity:
                        OperaMeetingIdentitySection(engine: engine, report: reportStatus)
                    }
                }
                .padding(20)
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(aurumText(store.language, "会议工作台", "Meeting Workspace"))
                    .font(.system(.title2, design: .serif).bold())
                Text(aurumText(store.language, "原生纯 Swift 会议引擎 · 个人空间硬隔离 · 诚实连接状态", "Native Swift meeting engine · Hard personal-space isolation · Honest connection status"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                statusPill(
                    label: engine.state.remoteMediaConfig.isRemoteConfigured
                        ? aurumText(store.language, "远程媒体已配置", "Remote media configured")
                        : aurumText(store.language, "远程媒体未配置", "Remote media not configured"),
                    active: engine.state.remoteMediaConfig.isRemoteConfigured
                )
                statusPill(
                    label: engine.identityBridge.remotePeerConfigured()
                        ? aurumText(store.language, "双机已配对", "Second Mac paired")
                        : aurumText(store.language, "等待第二台 Mac", "Awaiting second Mac"),
                    active: engine.identityBridge.remotePeerConfigured()
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var sectionTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(OperaMeetingSection.allCases) { section in
                    Button {
                        selectedSection = section
                    } label: {
                        Label(section.title(for: store.language), systemImage: section.symbol)
                            .font(.callout.weight(selectedSection == section ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(selectedSection == section ? AurumColors.accent(for: scheme).opacity(0.18) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(selectedSection == section ? AurumColors.accent(for: scheme) : Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private func statusPill(label: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(active ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(AurumColors.card(for: scheme)))
        .overlay(Capsule().stroke(Color.secondary.opacity(0.25), lineWidth: 1))
    }

    private func reportStatus(_ message: String, isError: Bool) {
        statusBanner = message
        isErrorBanner = isError
    }
}

