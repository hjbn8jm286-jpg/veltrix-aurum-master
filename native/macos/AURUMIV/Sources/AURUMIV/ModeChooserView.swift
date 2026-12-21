import AURUMCore
import SwiftUI

/// First-screen VITA / OPERA product mode selection (CONFLUENTIA).
struct ModeChooserView: View {
    @EnvironmentObject private var store: AurumAppStore
    @Environment(\.colorScheme) private var scheme
    @State private var entering: AurumProductMode?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    AurumColors.canvas(for: scheme),
                    AurumColors.card(for: scheme).opacity(0.85),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 28) {
                VStack(spacing: 8) {
                    Text("AURUM IV")
                        .font(.system(size: 42, weight: .semibold, design: .serif))
                        .tracking(6)
                        .foregroundStyle(AurumColors.accent(for: scheme))
                    Text("\(AurumProductInfo.releaseName)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text("选择空间")
                        .font(.title3.weight(.medium))
                    Text("私人与专业隔离 · 独立保险库与密钥 · 禁止跨模式隐式访问")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }

                HStack(spacing: 20) {
                    modeCard(.vita)
                    modeCard(.opera)
                }

                Toggle(isOn: Binding(
                    get: { store.rememberProductMode },
                    set: {
                        store.rememberProductMode = $0
                        store.persistProductModePrefs()
                    }
                )) {
                    Text("记住上次选择（仍可随时返回本页）")
                        .font(.caption)
                }
                .toggleStyle(.checkbox)
                .frame(maxWidth: 420)

                Text("production_clearance=false · live_market=0")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .padding(32)
        }
    }

    private func modeCard(_ mode: AurumProductMode) -> some View {
        Button {
            entering = mode
            Task {
                await store.enterProductMode(mode)
                entering = nil
            }
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                Text(mode.enTitle)
                    .font(.system(.title, design: .serif).weight(.semibold))
                    .tracking(2)
                Text(mode.zhTitle)
                    .font(.headline)
                Text(mode.tagline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if entering == mode {
                    ProgressView()
                } else {
                    Text(mode == .vita ? "进入私人空间" : "进入专业空间")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AurumColors.accent(for: scheme))
                }
            }
            .padding(22)
            .frame(width: 280, height: 210, alignment: .leading)
            .background(AurumColors.card(for: scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AurumColors.accent(for: scheme).opacity(0.45), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(entering != nil)
        .accessibilityIdentifier("mode-\(mode.rawValue)")
    }
}
