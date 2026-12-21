import SwiftUI

struct ModeChooserView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ZStack {
            AurumTheme.obsidian.ignoresSafeArea()
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Text("AURUM IV")
                        .font(.largeTitle.weight(.semibold))
                        .foregroundStyle(AurumTheme.gold)
                    Text(AurumIOSProductInfo.releaseName)
                        .font(.caption.monospaced())
                        .foregroundStyle(AurumTheme.ivory.opacity(0.6))
                    Text("选择空间")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(AurumTheme.ivory)
                    Text(store.language == .en
                        ? "VITA and OPERA stay separate, matching the Mac five-column layout."
                        : "私人与专业隔离，与 Mac 五栏一致。")
                        .font(.footnote)
                        .foregroundStyle(AurumTheme.ivory.opacity(0.65))
                        .multilineTextAlignment(.center)
                }
                ForEach(AurumIOSProductMode.allCases) { mode in
                    Button {
                        store.enterProductMode(mode)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(mode.enTitle)
                                .font(.title2.weight(.semibold))
                            Text(mode.zhTitle).font(.headline)
                            Text(mode.tagline)
                                .font(.caption)
                                .foregroundStyle(AurumTheme.ivory.opacity(0.7))
                        }
                        .foregroundStyle(AurumTheme.ivory)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                        .background(AurumTheme.ink)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(AurumTheme.gold.opacity(0.5), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                }
                Text("production_clearance=false")
                    .font(.caption2.monospaced())
                    .foregroundStyle(AurumTheme.ivory.opacity(0.4))
            }
            .padding(24)
        }
    }
}
