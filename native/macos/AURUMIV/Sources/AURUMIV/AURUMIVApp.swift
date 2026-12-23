import AppKit
import AURUMCore
import SwiftUI
import UserNotifications

/// AURUM IV — NATIVITAS: True Native macOS Application (SwiftUI + AppKit + PDFKit + AVFoundation).
/// Pure native presentation layer communicating via stdio JSON-RPC IPC (no embedded browser, no localhost HTTP UI).
///
/// Launch env (product / dual-instance demo):
/// - `AURUM_DATA_DIR` — isolated vault **base** (hosts modes/vita + modes/opera)
/// - `AURUM_MODE=vita|opera` — skip chooser and enter mode
/// - `AURUM_RELAY_URL` — shared HTTP relay (e.g. http://127.0.0.1:8790)
/// - `AURUM_PASSPHRASE` — vault passphrase override (skips shared Keychain; dual-demo safe)
/// - `AURUM_DISPLAY_NAME` — identity display name
/// - `AURUM_ZERO_PYTHON=1` — require embedded Rust for VITA unless hybrid is explicitly forced
@main
struct AURUMIVApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = AurumAppStore.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup("AURUM IV") {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(store.preferredColorScheme)
                .frame(minWidth: 900, minHeight: 620)
                .onReceive(Timer.publish(every:5,on:.main,in:.common).autoconnect()) { _ in
                    guard store.biometricLockEnabled, !store.isLocked, !store.isBooting, (store.identity != nil || store.operaEngine != nil) else { return }
                    let keyboard = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:.keyDown)
                    let pointer = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:.mouseMoved)
                    let click = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:.leftMouseDown)
                    let scroll = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:.scrollWheel)
                    if min(keyboard,pointer,click,scroll) >= 300 { store.lockApp() }
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { store.nativeRelay.becameActive() }
                    if phase == .background || phase == .inactive {
                        if store.biometricLockEnabled && !store.isBooting && (store.identity != nil || store.operaEngine != nil) {
                            store.lockApp()
                        }
                    }
                }
        }
        .defaultSize(width: 1100, height: 720)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("AURUM") {
                Button(aurumText(store.language, "切换空间", "Switch space")) { store.returnToModeChooser() }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                if store.productMode == .opera {
                    Button(aurumText(store.language, "工作", "Work")) { store.selectedOperaTab = .work }
                        .keyboardShortcut("1", modifiers: .command)
                    Button(aurumText(store.language, "文档", "Docs")) { store.selectedOperaTab = .docs }
                        .keyboardShortcut("2", modifiers: .command)
                    Button(aurumText(store.language, "任务", "Tasks")) { store.selectedOperaTab = .tasks }
                        .keyboardShortcut("3", modifiers: .command)
                    Button(aurumText(store.language, "会议", "Meet")) { store.selectedOperaTab = .meet }
                        .keyboardShortcut("4", modifiers: .command)
                    Button(aurumText(store.language, "我的", "Me")) { store.selectedOperaTab = .me }
                        .keyboardShortcut("5", modifiers: .command)
                } else {
                    Button(aurumText(store.language, "聊天", "Chat")) { store.selectedTab = .chat }
                        .keyboardShortcut("1", modifiers: .command)
                    Button(aurumText(store.language, "书信", "Letters")) { store.selectedTab = .letters }
                        .keyboardShortcut("2", modifiers: .command)
                    Button(aurumText(store.language, "回忆", "Memory")) { store.selectedTab = .memory }
                        .keyboardShortcut("3", modifiers: .command)
                    Button(aurumText(store.language, "我的", "Me")) { store.selectedTab = .me }
                        .keyboardShortcut("4", modifiers: .command)
                }
                Divider()
                Button(aurumText(store.language, "立即同步", "Sync now")) {
                    Task { await store.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)
                Button(aurumText(store.language, "锁定 AURUM IV", "Lock AURUM IV")) {
                    store.lockApp()
                }
                .keyboardShortcut("l", modifiers: .command)
            }
        }

        Window("AURUM IV · 互联网通话",id:"relay-settings") {
            RelayCallLobby().environmentObject(store)
                .disabled(store.isLocked || !store.isBound)
        }
        // Dedicated native AVFoundation 1:1 private call window
        Window("AURUM IV · 私人通话", id: "call-window") {
            CallWindowView()
                .environmentObject(store)
                .preferredColorScheme(store.preferredColorScheme)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 960, height: 640)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Bootstrap once per application, including launches with no restored window.
        Task { @MainActor in
            let store = AurumAppStore.shared
            store.loadProductModePrefs()
            if store.needsModeChooser || store.productMode == nil {
                store.isBooting = false
                return
            }
            if store.identity == nil {
                await store.enterProductMode(store.productMode ?? .vita)
            }
        }
        ContinuumPhysicalMacRunner.runIfConfigured()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Bring primary window on-screen (fixes off-screen / multi-space restore issues).
        DispatchQueue.main.async {
            if let win = NSApp.windows.first(where: { $0.isVisible || $0.canBecomeMain }) ?? NSApp.windows.first {
                if let screen = NSScreen.main {
                    let visible = screen.visibleFrame
                    var frame = win.frame
                    if frame.maxX < visible.minX + 40 || frame.minX > visible.maxX - 40
                        || frame.maxY < visible.minY + 40 || frame.minY > visible.maxY - 40 {
                        frame.size.width = min(frame.width, visible.width - 80)
                        frame.size.height = min(frame.height, visible.height - 80)
                        frame.origin.x = visible.midX - frame.width / 2
                        frame.origin.y = visible.midY - frame.height / 2
                        win.setFrame(frame, display: true)
                    }
                }
                win.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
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
