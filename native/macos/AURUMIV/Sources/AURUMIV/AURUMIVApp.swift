import AppKit
import AURUMCore
import SwiftUI
import UserNotifications

/// AURUM IV — NATIVITAS: True Native macOS Application (SwiftUI + AppKit + PDFKit + AVFoundation).
/// Pure native presentation layer communicating via stdio JSON-RPC IPC (no embedded browser, no localhost HTTP UI).
@main
struct AURUMIVApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = AurumAppStore.shared

    var body: some Scene {
        WindowGroup("AURUM IV") {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(store.preferredColorScheme)
                .frame(minWidth: 900, minHeight: 620)
                .task {
                    if store.isBooting && store.identity == nil {
                        await store.boot()
                    }
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("AURUM") {
                Button("聊天 (Chat)") { store.selectedTab = .chat }
                    .keyboardShortcut("1", modifiers: .command)
                Button("书信 (Letters)") { store.selectedTab = .letters }
                    .keyboardShortcut("2", modifiers: .command)
                Button("回忆 (Memory)") { store.selectedTab = .memory }
                    .keyboardShortcut("3", modifiers: .command)
                Button("我的 (Me)") { store.selectedTab = .me }
                    .keyboardShortcut("4", modifiers: .command)
                Divider()
                Button("立即同步") {
                    Task { await store.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)
                Button("锁定 AURUM IV") {
                    store.lockApp()
                }
                .keyboardShortcut("l", modifiers: .command)
            }
        }

        // Dedicated native AVFoundation 1:1 private call window
        Window("AURUM IV · 私人通话", id: "call-window") {
            CallWindowView()
                .environmentObject(store)
                .preferredColorScheme(store.preferredColorScheme)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 780, height: 540)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
            if let _ = Bundle.main.bundleIdentifier {
            UNUserNotificationCenter.current().delegate = self
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Task { @MainActor in
            AurumAppStore.shared.shutdown()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Privacy guardrail: private message contents are never exposed in system notification banners.
        completionHandler([.banner, .sound])
    }
}
