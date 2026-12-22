import SwiftUI

/// Embed this scene from an iOS App target (Xcode). Library target has no @main
/// so the same sources compile as a SwiftPM module for UI tests.
public struct AURUMIVRootScene: Scene {
    @Environment(\.scenePhase) private var phase
    @StateObject private var store = AppStore()

    public init() { Task { @MainActor in CallWake.shared.start() } }

    public var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(store.colorScheme)
        }
        .onChange(of:phase) { next in
            if next == .active {
                store.resumeVault()
                CallWake.shared.restoreIfNeeded()
            }
            if next == .background { store.nativeRelay.enteredBackground() }
        }
        .backgroundTask(.appRefresh(AurumZeroPythonRelay.refreshID)) {
            await store.refreshMailbox()
        }
    }
}
