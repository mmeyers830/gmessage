import AppKit
import CoreSpotlight
import Foundation

@MainActor
public final class GMessageAppDelegate: NSObject, NSApplicationDelegate {
    public weak var appState: AppState?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Enforce single running instance — if another GMessage is already open, activate it and exit cleanly
        // (Skipped when GMESSAGE_DATA_DIR is set for isolated local testing/demo runs.)
        let isIsolatedDataDir = !(ProcessInfo.processInfo.environment["GMESSAGE_DATA_DIR"] ?? "").isEmpty
        if !isIsolatedDataDir, let bundleID = Bundle.main.bundleIdentifier {
            let currentPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
            if let existing = others.first {
                existing.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
                return
            }
        }
        NSApp.setActivationPolicy(.regular)
        appState?.syncDockBadge()
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in
            await NotificationService.shared.refreshAuthorizationStatus()
            OTPAutoFillService.shared.refreshAccessibilityStatus()
            appState?.syncDockBadge()
            appState?.handleAppDidBecomeActive()
        }
    }

    public func applicationDidResignActive(_ notification: Notification) {
        appState?.handleAppDidResignActive()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.keepRunningInMenuBar ?? true)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            appState?.bringMainWindowToFront()
        }
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        appState?.shutdown()
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            appState?.handleIncomingURL(url)
        }
        appState?.bringMainWindowToFront()
    }

    public func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        if userActivity.activityType == CSSearchableItemActionType,
           let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
           id.hasPrefix("gmessage:conversation:") {
            let convId = String(id.dropFirst("gmessage:conversation:".count))
            appState?.selectConversation(convId)
            appState?.bringMainWindowToFront()
            return true
        }
        return false
    }
}
