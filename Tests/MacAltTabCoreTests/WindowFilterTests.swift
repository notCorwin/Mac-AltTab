import AppKit
import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("WindowFilter")
struct WindowFilterTests {
    @Test("Accepts normal standard application windows including own settings window")
    func acceptsStandardWindow() {
        let candidate = WindowFilter.Candidate(
            windowID: 42,
            pid: 500,
            ownerBundleID: "com.apple.Safari",
            isRegularApp: true,
            layer: 0,
            alpha: 1.0,
            bounds: CGRect(x: 100, y: 100, width: 1200, height: 800),
            axRole: "AXWindow",
            axSubrole: "AXStandardWindow"
        )
        #expect(WindowFilter.shouldInclude(candidate))

        let ownSettingsWin = WindowFilter.Candidate(
            windowID: 88,
            pid: 999,
            ownerBundleID: "com.local.MacAltTab",
            isRegularApp: true,
            layer: 0,
            alpha: 1.0,
            bounds: CGRect(x: 200, y: 200, width: 520, height: 580),
            axRole: "AXWindow",
            axSubrole: "AXStandardWindow"
        )
        #expect(WindowFilter.shouldInclude(ownSettingsWin, excludedWindowIDs: [1]))
    }

    @Test("Excludes switcher panel window IDs, system chrome, non-zero layers, tiny helpers, and popovers")
    func excludesInvalidCandidates() {
        let excludedHudWin = WindowFilter.Candidate(
            windowID: 1, pid: 999, ownerBundleID: "com.local.MacAltTab",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 300)
        )
        #expect(!WindowFilter.shouldInclude(excludedHudWin, excludedWindowIDs: [1]))

        let dockWin = WindowFilter.Candidate(
            windowID: 2, pid: 10, ownerBundleID: "com.apple.dock",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1200, height: 80)
        )
        #expect(!WindowFilter.shouldInclude(dockWin))

        let floatingLayer = WindowFilter.Candidate(
            windowID: 3, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 3, bounds: CGRect(x: 0, y: 0, width: 500, height: 300)
        )
        #expect(!WindowFilter.shouldInclude(floatingLayer))

        let tinyWindow = WindowFilter.Candidate(
            windowID: 4, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 10, height: 10)
        )
        #expect(!WindowFilter.shouldInclude(tinyWindow))

        let sheetSubrole = WindowFilter.Candidate(
            windowID: 5, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 300),
            axRole: "AXWindow", axSubrole: "AXSystemDialog"
        )
        #expect(!WindowFilter.shouldInclude(sheetSubrole))
    }

    @Test("Respects includeAllSpaces, includeFullscreen, includeMinimized, and includeHidden flags")
    func respectsFeatureToggles() {
        let minimized = WindowFilter.Candidate(
            windowID: 6, pid: 500, ownerBundleID: "com.apple.Notes",
            isRegularApp: true, layer: 0, bounds: .zero, isMinimized: true, isOnActiveSpace: false
        )
        #expect(WindowFilter.shouldInclude(minimized, includeMinimized: true, includeAllSpaces: false))
        #expect(!WindowFilter.shouldInclude(minimized, includeMinimized: false, includeAllSpaces: true))

        let hidden = WindowFilter.Candidate(
            windowID: 7, pid: 500, ownerBundleID: "com.apple.Notes",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 900, height: 600),
            isMinimized: false, isHidden: true, isOnActiveSpace: false
        )
        #expect(!WindowFilter.shouldInclude(hidden))
        #expect(WindowFilter.shouldInclude(hidden, includeHidden: true, includeAllSpaces: false))
        #expect(!WindowFilter.shouldInclude(hidden, includeHidden: false, includeAllSpaces: true))

        let offSpaceRegular = WindowFilter.Candidate(
            windowID: 8, pid: 500, ownerBundleID: "com.apple.Notes",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 900, height: 600),
            isMinimized: false, isOnActiveSpace: false, isFullscreen: false
        )
        #expect(WindowFilter.shouldInclude(offSpaceRegular, includeFullscreen: false, includeAllSpaces: true))
        #expect(!WindowFilter.shouldInclude(offSpaceRegular, includeFullscreen: true, includeAllSpaces: false))

        let offSpaceFullscreen = WindowFilter.Candidate(
            windowID: 9, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 43, width: 1710, height: 1069),
            isMinimized: false, isOnActiveSpace: false, isFullscreen: true
        )
        #expect(!WindowFilter.shouldInclude(offSpaceFullscreen))
        #expect(WindowFilter.shouldInclude(offSpaceFullscreen, includeFullscreen: true, includeAllSpaces: false))
        #expect(!WindowFilter.shouldInclude(offSpaceFullscreen, includeFullscreen: false, includeAllSpaces: true))

        let activeSpaceFullscreen = WindowFilter.Candidate(
            windowID: 10, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 43, width: 1710, height: 1069),
            isMinimized: false, isOnActiveSpace: true, isFullscreen: true
        )
        #expect(!WindowFilter.shouldInclude(activeSpaceFullscreen))
        #expect(WindowFilter.shouldInclude(activeSpaceFullscreen, includeFullscreen: true, includeAllSpaces: false))
        #expect(!WindowFilter.shouldInclude(activeSpaceFullscreen, includeFullscreen: false, includeAllSpaces: true))
    }

    @Test("AppPreferences uses expected window scope defaults")
    @MainActor
    func preferencesDefaultScopeValues() {
        let suiteName = "MacAltTab.Tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults)
        #expect(prefs.includeAllSpaces == true)
        #expect(prefs.includeMinimized == true)
        #expect(prefs.includeHidden == false)
        #expect(prefs.includeFullscreen == false)
    }

    @Test("Identifies switchable in-process standard NSWindows while rejecting HUD panels and floating chrome")
    @MainActor
    func classifiesSelfWindows() {
        _ = NSApplication.shared

        let settingsLikeWindow = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 520, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        settingsLikeWindow.title = "Mac AltTab 设置"
        settingsLikeWindow.level = .normal
        settingsLikeWindow.isReleasedWhenClosed = false
        settingsLikeWindow.orderBack(nil)

        let hudPanel = NSPanel(
            contentRect: NSRect(x: -4000, y: -4000, width: 420, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hudPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        hudPanel.isReleasedWhenClosed = false
        hudPanel.orderBack(nil)

        let floatingWindow = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        floatingWindow.level = .floating
        floatingWindow.isReleasedWhenClosed = false
        floatingWindow.orderBack(nil)

        defer {
            settingsLikeWindow.orderOut(nil)
            hudPanel.orderOut(nil)
            floatingWindow.orderOut(nil)
        }

        #expect(WindowDiscovery.isSwitchableSelfWindow(settingsLikeWindow))
        #expect(!WindowDiscovery.isSwitchableSelfWindow(hudPanel))
        #expect(!WindowDiscovery.isSwitchableSelfWindow(floatingWindow))
    }

    @Test("WindowDiscovery discovers visible in-process standard window and hides it after close")
    @MainActor
    func discoversOwnVisibleStandardWindow() async {
        _ = NSApplication.shared

        let win = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 520, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Mac AltTab 设置"
        win.level = .normal
        win.isReleasedWhenClosed = false
        win.orderBack(nil)

        let hudPanel = NSPanel(
            contentRect: NSRect(x: -4000, y: -4000, width: 420, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hudPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        hudPanel.isReleasedWhenClosed = false
        hudPanel.orderBack(nil)

        defer {
            win.orderOut(nil)
            hudPanel.orderOut(nil)
        }

        let wid = CGWindowID(win.windowNumber)
        let hudWid = CGWindowID(hudPanel.windowNumber)
        let discovery = WindowDiscovery()

        let visibleResult = discovery.fastReconcile(cached: nil)
        #expect(visibleResult.windows.contains(where: { $0.id == wid && $0.title == "Mac AltTab 设置" }))
        #expect(!visibleResult.windows.contains(where: { $0.id == hudWid }))

        let fullResult = await discovery.discoverAsync()
        #expect(fullResult.windows.contains(where: { $0.id == wid && $0.title == "Mac AltTab 设置" }))
        #expect(!fullResult.windows.contains(where: { $0.id == hudWid }))

        win.orderOut(nil)
        let closedResult = discovery.fastReconcile(cached: fullResult)
        #expect(!closedResult.windows.contains(where: { $0.id == wid }))
    }
}
