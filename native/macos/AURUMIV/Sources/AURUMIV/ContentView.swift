import SwiftUI
import WebKit

/// Native window chrome + embedded local UI served by the host-bridge runtime.
/// This is an independent .app entry (Dock / menu / notifications), not a user-launched browser tab.
struct ContentView: View {
    @StateObject private var bridge = RuntimeBridge.shared
    @State private var space: Space = .messages

    enum Space: String, CaseIterable, Identifiable {
        case messages = "Messages"
        case letters = "Letters"
        case memories = "Memories"
        case constellation = "Constellation"
        case timeCapsule = "Time Capsule"
        case quiet = "Quiet Space"
        case sovereign = "Sovereign Connection"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationSplitView {
            List(Space.allCases, selection: $space) { item in
                Text(item.rawValue)
                    .tag(item)
                    .foregroundStyle(Color(red: 0.961, green: 0.945, blue: 0.910))
            }
            .navigationTitle("AURUM IV")
            .listStyle(.sidebar)
        } detail: {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.04, blue: 0.05), Color(red: 0.09, green: 0.08, blue: 0.07)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                if let url = bridge.uiURL {
                    LocalWebView(url: url)
                        .clipShape(RoundedRectangle(cornerRadius: 0))
                } else if let err = bridge.lastError {
                    Text(err).foregroundStyle(.red).padding()
                } else {
                    ProgressView("Starting Aeternum runtime…")
                        .tint(Color(red: 0.79, green: 0.66, blue: 0.42))
                }
            }
        }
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
