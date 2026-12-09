import AppKit
import MacAltTabCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let benchIdx = args.firstIndex(of: "--benchmark-latency") {
            let outPath = (benchIdx + 1 < args.count) ? args[benchIdx + 1] : nil
            NSApp.setActivationPolicy(.prohibited)
            Task { @MainActor in
                _ = await LatencyBenchmark.run(outputPath: outPath)
                NSApp.terminate(nil)
            }
            return
        }

        // Prevent duplicate instances; if already running, bring up the existing instance's Settings window
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.count > 1 {
                DistributedNotificationCenter.default().postNotificationName(
                    .macAltTabReopenSettings,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSApp.terminate(nil)
                return
            }
        }

        // Run silently in the background (no Dock or menu bar icon)
        NSApp.setActivationPolicy(.accessory)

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
