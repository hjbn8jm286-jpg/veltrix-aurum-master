import SwiftUI
import UserNotifications

/// AURUM IV Aeternum — native macOS shell.
/// Hosts the local device runtime in a real NSApplication window (not Safari/Chrome).
@main
struct AURUMIVApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 960, minHeight: 640)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("AURUM") {
                Button("Verify Safety Number…") { NotificationCenter.default.post(name: .aurumShowSafety, object: nil) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Quiet Space Preferences…") { NotificationCenter.default.post(name: .aurumShowQuiet, object: nil) }
                Divider()
                Button("Security Center") { NotificationCenter.default.post(name: .aurumShowSecurity, object: nil) }
            }
        }
    }
}

extension Notification.Name {
    static let aurumShowSafety = Notification.Name("aurum.showSafety")
    static let aurumShowQuiet = Notification.Name("aurum.showQuiet")
    static let aurumShowSecurity = Notification.Name("aurum.showSecurity")
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        RuntimeBridge.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        RuntimeBridge.shared.stop()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Never show private message bodies in banners by default.
        completionHandler([.banner, .sound])
    }
}
