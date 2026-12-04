import SwiftUI

/// Embed this scene from an iOS App target (Xcode). Library target has no @main
/// so the same sources compile as a SwiftPM module for UI tests.
public struct AURUMIVRootScene: Scene {
    @StateObject private var store = AppStore()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(store.colorScheme)
        }
    }
}
