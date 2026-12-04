import SwiftUI
import WebKit

/// Native macOS application window for AURUM IV (4-tab Master Productization UI).
/// Independent AURUM IV.app entry (Dock / menu / Keychain / notifications), not a user-launched browser tab.
struct ContentView: View {
    @StateObject private var bridge = RuntimeBridge.shared

    var body: some View {
        ZStack {
            Color(red: 0.043, green: 0.043, blue: 0.051)
                .ignoresSafeArea()
            if let url = bridge.uiURL {
                LocalWebView(url: url)
            } else if let err = bridge.lastError {
                VStack(spacing: 12) {
                    Text("AURUM IV")
                        .font(.title2)
                        .foregroundStyle(Color(red: 0.788, green: 0.659, blue: 0.416))
                    Text(err)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                }
            } else {
                VStack(spacing: 14) {
                    Text("AURUM IV")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Color(red: 0.788, green: 0.659, blue: 0.416))
                    ProgressView("正在启动加密通信内核…")
                        .tint(Color(red: 0.788, green: 0.659, blue: 0.416))
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .preferredColorScheme(.dark)
    }
}

struct LocalWebView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.preferences.isElementFullscreenEnabled = true
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.setValue(false, forKey: "drawsBackground")
        view.load(URLRequest(url: url))
        return view
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {
        if nsView.url != url {
            nsView.load(URLRequest(url: url))
        }
    }
}
