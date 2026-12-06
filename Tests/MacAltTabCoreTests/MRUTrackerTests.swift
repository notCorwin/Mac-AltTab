import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("MRUTracker")
struct MRUTrackerTests {
    private func makeWindow(
        id: CGWindowID,
        pid: pid_t = 100,
        app: String = "Chrome",
        title: String = "Tab",
        minimized: Bool = false,
        hidden: Bool = false
    ) -> WindowInfo {
        WindowInfo(
            id: id,
            pid: pid,
            appName: app,
            title: title,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            isMinimized: minimized,
            isHidden: hidden
        )
    }

    @Test("Maintains window-level MRU order across same-app windows")
    func sameAppMultiWindowMRU() {
        let tracker = MRUTracker()
        let chromeA = makeWindow(id: 1, pid: 10, app: "Chrome", title: "Window A")
        let vscode = makeWindow(id: 2, pid: 20, app: "VS Code", title: "Project")
        let chromeB = makeWindow(id: 3, pid: 10, app: "Chrome", title: "Window B")

        tracker.recordFocus(windowID: chromeA.id)
        tracker.recordFocus(windowID: vscode.id)
        tracker.recordFocus(windowID: chromeB.id)

        let sorted = tracker.sort(windows: [chromeA, vscode, chromeB])
        #expect(sorted.map(\.id) == [3, 2, 1])
    }

    @Test("Places minimized and hidden windows at the end when minimizedAtEnd is true")
    func minimizedAtEnd() {
        let tracker = MRUTracker(initialOrder: [10, 20, 30])
        let w1 = makeWindow(id: 10, minimized: true)
        let w2 = makeWindow(id: 20, minimized: false)
        let w3 = makeWindow(id: 30, hidden: true)

        let sorted = tracker.sort(windows: [w1, w2, w3], minimizedAtEnd: true)
        #expect(sorted.map(\.id) == [20, 10, 30])

        let strictMRU = tracker.sort(windows: [w1, w2, w3], minimizedAtEnd: false)
        #expect(strictMRU.map(\.id) == [10, 20, 30])
    }

    @Test("Prunes closed windows and appends newly discovered windows in fallback order")
    func prunesAndAppends() {
        let tracker = MRUTracker(initialOrder: [99, 2, 1])
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        let w3 = makeWindow(id: 3)
        let w4 = makeWindow(id: 4)

        let sorted = tracker.sort(windows: [w3, w1, w4, w2])
        #expect(sorted.map(\.id) == [2, 1, 3, 4])
        #expect(tracker.snapshot == [2, 1, 3, 4])
    }

    @Test("Promotes activeWindowID to front during sort")
    func activeWindowPromoted() {
        let tracker = MRUTracker(initialOrder: [1, 2, 3])
        let windows = [makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3)]

        let sorted = tracker.sort(windows: windows, activeWindowID: 3)
        #expect(sorted.map(\.id) == [3, 1, 2])
    }
}
