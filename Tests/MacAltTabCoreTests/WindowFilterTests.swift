import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("WindowFilter")
struct WindowFilterTests {
    @Test("Accepts normal standard application windows")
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
        #expect(WindowFilter.shouldInclude(candidate, selfPID: 999))
    }

    @Test("Excludes self process, system chrome, non-zero layers, tiny helpers, and popovers")
    func excludesInvalidCandidates() {
        let selfWin = WindowFilter.Candidate(
            windowID: 1, pid: 999, ownerBundleID: "com.local.MacAltTab",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 300)
        )
        #expect(!WindowFilter.shouldInclude(selfWin, selfPID: 999))

        let dockWin = WindowFilter.Candidate(
            windowID: 2, pid: 10, ownerBundleID: "com.apple.dock",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1200, height: 80)
        )
        #expect(!WindowFilter.shouldInclude(dockWin, selfPID: 999))

        let floatingLayer = WindowFilter.Candidate(
            windowID: 3, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 3, bounds: CGRect(x: 0, y: 0, width: 500, height: 300)
        )
        #expect(!WindowFilter.shouldInclude(floatingLayer, selfPID: 999))

        let tinyWindow = WindowFilter.Candidate(
            windowID: 4, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 10, height: 10)
        )
        #expect(!WindowFilter.shouldInclude(tinyWindow, selfPID: 999))

        let sheetSubrole = WindowFilter.Candidate(
            windowID: 5, pid: 500, ownerBundleID: "com.apple.Safari",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 500, height: 300),
            axRole: "AXWindow", axSubrole: "AXSystemDialog"
        )
        #expect(!WindowFilter.shouldInclude(sheetSubrole, selfPID: 999))
    }

    @Test("Respects includeMinimized and includeAllSpaces flags")
    func respectsFeatureToggles() {
        let minimized = WindowFilter.Candidate(
            windowID: 6, pid: 500, ownerBundleID: "com.apple.Notes",
            isRegularApp: true, layer: 0, bounds: .zero, isMinimized: true, isOnActiveSpace: false
        )
        #expect(WindowFilter.shouldInclude(minimized, selfPID: 999, includeMinimized: true))
        #expect(!WindowFilter.shouldInclude(minimized, selfPID: 999, includeMinimized: false))

        let offSpace = WindowFilter.Candidate(
            windowID: 7, pid: 500, ownerBundleID: "com.apple.Notes",
            isRegularApp: true, layer: 0, bounds: CGRect(x: 0, y: 0, width: 900, height: 600),
            isMinimized: false, isOnActiveSpace: false
        )
        #expect(WindowFilter.shouldInclude(offSpace, selfPID: 999, includeAllSpaces: true))
        #expect(!WindowFilter.shouldInclude(offSpace, selfPID: 999, includeAllSpaces: false))
    }
}
