import AURUMCore
import SwiftUI

/// Root shell: mode chooser → VITA (4 tabs) or OPERA workspace.
struct RootView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var route = InternetCall.shared

    var body: some View {
        ZStack {
            if store.isLocked {
                lockOverlay
            } else if store.needsModeChooser || store.productMode == nil {
                ModeChooserView()
            } else if store.isBooting {
                bootingView
            } else if store.productMode == .opera {
                OperaWorkspaceView()
            } else {
                vitaShell
            }

            if !store.isLocked, let banner = store.statusBanner {
                VStack {
                    Spacer()
                    Text(banner)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(AurumColors.accent(for: scheme).opacity(0.45), lineWidth: 1))
                        .padding(.bottom, 18)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of:route.incoming) { value in
            if value != nil { NSApp.requestUserAttention(.criticalRequest); openWindow(id:"relay-settings") }
        }
        .onChange(of:route.current) { value in
            if value != nil { openWindow(id:"call-window") }
        }
        .onChange(of:store.bindingStatus.binding?.relationshipId) { _ in
            Task { await route.disconnect() }
        }
        .alert("提示", isPresented: Binding(
            get: { !store.isLocked && store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private var vitaShell: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 260)
        } detail: {
            detailStage
        }
        .tint(AurumColors.accent(for: scheme))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("AURUM · VITA")
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .tracking(2.5)
                    .foregroundStyle(AurumColors.accent(for: scheme))
                Text("亿万人海，唯一连接")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            List(AurumMainTab.allCases, selection: Binding<AurumMainTab?>(
                get: { store.selectedTab },
                set: { if let v = $0 { store.selectedTab = v } }
            )) { tab in
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tab.enTitle).font(.body.weight(.medium))
                        Text(tab.zhTitle).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: tab.systemImage)
                        .foregroundStyle(store.selectedTab == tab ? AurumColors.accent(for: scheme) : .secondary)
                }
                .padding(.vertical, 4)
                .tag(tab)
                .accessibilityIdentifier("tab-\(tab.rawValue)")
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 8) {
                Circle()
                    .fill(store.isBound ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(store.isBound ? store.peerDisplayName : "未建立唯一连接")
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Button {
                    store.returnToModeChooser()
                } label: {
                    Image(systemName: "rectangle.2.swap")
                }
                .buttonStyle(.borderless)
                .help("返回 VITA / OPERA 模式选择")
                Button {
                    let next: AurumAppearanceMode = (store.appearanceMode == .dark) ? .light : .dark
                    store.appearanceMode = next
                    Task { await store.updatePrefs(mode: next.rawValue) }
                } label: {
                    Image(systemName: store.appearanceMode == .dark ? "sun.max" : "moon")
                }
                .buttonStyle(.borderless)
                .help("切换深浅色模式")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var detailStage: some View {
        switch store.selectedTab {
        case .chat:
            ChatView()
        case .letters:
            LettersView()
        case .memory:
            MemoryView()
        case .me:
            MeView()
        }
    }

    private var bootingView: some View {
        VStack(spacing: 14) {
            Text(store.productMode == .opera ? "AURUM · OPERA" : "AURUM · VITA")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .tracking(4)
                .foregroundStyle(AurumColors.accent(for: scheme))
            Text(store.productMode == .opera
                 ? "Professional bilateral encrypted workspace."
                 : "Among billions, one connection.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ProgressView("正在初始化端到端加密核心…")
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AurumColors.canvas(for: scheme))
    }

    private var lockOverlay: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 44))
                .foregroundStyle(AurumColors.accent(for: scheme))
            Text("AURUM IV 已锁定")
                .font(.title2.weight(.semibold))
            Text(store.productMode == .opera
                 ? "请验证身份以解锁专业工作空间"
                 : "请使用触控 ID 或 macOS 密码解锁私人通信空间")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("验证身份并解锁") {
                Task { await store.unlockWithBiometrics() }
            }
            .buttonStyle(.borderedProminent)
            .tint(AurumColors.accent(for: scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AurumColors.canvas(for: scheme))
    }
}
