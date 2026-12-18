import AppKit
import AppLifecycle
import MacAltTabCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate instances; if already running, bring up the existing instance's Settings window
        if SingleInstance.notifyExistingInstanceIfRunning(notification: .macAltTabReopenSettings) {
            NSApp.terminate(nil)
            return
        }

        // Run silently in the background (no Dock or menu bar icon)
        WindowPresentation.setActivationPolicy(.accessory)

        let coordinator = AppCoordinator()
        self.coordinator = coordinator
        coordinator.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator?.preferencesWindow.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }
}

if CommandLine.arguments.contains("--version") || CommandLine.arguments.contains("-v") {
    print("Mac AltTab \(AppVersion.current)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
