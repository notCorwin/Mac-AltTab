import Carbon
import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("SwitcherSession & HotkeyEventEvaluator")
struct SwitcherSessionTests {
    private func sampleWindows(_ count: Int) -> [WindowInfo] {
        (1...count).map { i in
            WindowInfo(id: CGWindowID(i), pid: pid_t(100 + i), appName: "App \(i)", title: "Window \(i)")
        }
    }

    @Test("Windows Alt+Tab forward start selects previous MRU window (index 1)")
    func forwardStartAndCycle() {
        var session = SwitcherSession()
        let windows = sampleWindows(4)

        let initial = session.begin(windows: windows, direction: .forward)
        #expect(initial?.id == 2)
        #expect(session.selectedIndex == 1)

        #expect(session.cycle(.forward)?.id == 3)
        #expect(session.cycle(.forward)?.id == 4)
        #expect(session.cycle(.forward)?.id == 1) // wrap around
        #expect(session.cycle(.backward)?.id == 4)

        let committed = session.commit()
        #expect(committed?.id == 4)
        #expect(!session.isActive)
    }

    @Test("Backward start (Cmd+Shift+Tab) selects last window")
    func backwardStart() {
        var session = SwitcherSession()
        let initial = session.begin(windows: sampleWindows(3), direction: .backward)
        #expect(initial?.id == 3)
    }

    @Test("2D grid navigation moves cleanly across rows and wraps")
    func gridNavigation() {
        var session = SwitcherSession()
        _ = session.begin(windows: sampleWindows(5), direction: .forward) // index 1 (row 0, col 1)
        // Grid with 3 columns:
        // [0, 1, 2]
        // [3, 4]
        #expect(session.navigate(.down, columns: 3)?.id == 5)  // index 4
        #expect(session.navigate(.down, columns: 3)?.id == 2)  // wrap to index 1
        #expect(session.navigate(.right, columns: 3)?.id == 3) // index 2
        #expect(session.navigate(.up, columns: 3)?.id == 3)    // col 2 has only 1 row -> stays at index 2
        #expect(session.navigate(.left, columns: 3)?.id == 2)  // index 1
    }

    @Test("Removing a window adjusts selection cleanly")
    func removeWindowMidSession() {
        var session = SwitcherSession()
        _ = session.begin(windows: sampleWindows(3), direction: .forward) // selected index 1 (id 2)
        session.removeWindow(id: 2)
        #expect(session.windows.map(\.id) == [1, 3])
        #expect(session.selectedIndex == 1)
        #expect(session.selectedWindow?.id == 3)
    }

    @Test("Hotkey evaluator intercepts Cmd+Tab, Cmd+Shift+Tab, Esc, arrows, and Cmd release")
    func hotkeyEvaluator() {
        let forward = HotkeyEventEvaluator.evaluate(
            eventType: .keyDown,
            keyCode: Int64(kVK_Tab),
            flags: .maskCommand,
            triggerModifier: .command,
            isSwitcherActive: false,
            isEnabled: true
        )
        #expect(forward.action == .triggerOrCycle(.forward))
        #expect(forward.consumeEvent == true)

        let backward = HotkeyEventEvaluator.evaluate(
            eventType: .keyDown,
            keyCode: Int64(kVK_Tab),
            flags: [.maskCommand, .maskShift],
            triggerModifier: .command,
            isSwitcherActive: true,
            isEnabled: true
        )
        #expect(backward.action == .triggerOrCycle(.backward))
        #expect(backward.consumeEvent == true)

        // Conflicting modifier (Cmd+Option+Tab) should NOT be intercepted
        let conflict = HotkeyEventEvaluator.evaluate(
            eventType: .keyDown,
            keyCode: Int64(kVK_Tab),
            flags: [.maskCommand, .maskAlternate],
            triggerModifier: .command,
            isSwitcherActive: false,
            isEnabled: true
        )
        #expect(conflict.action == nil)
        #expect(conflict.consumeEvent == false)

        // Releasing Command commits without swallowing flagsChanged
        let release = HotkeyEventEvaluator.evaluate(
            eventType: .flagsChanged,
            keyCode: 0,
            flags: [],
            triggerModifier: .command,
            isSwitcherActive: true,
            isEnabled: true
        )
        #expect(release.action == .commit)
        #expect(release.consumeEvent == false)

        // Escape cancels while active
        let esc = HotkeyEventEvaluator.evaluate(
            eventType: .keyDown,
            keyCode: Int64(kVK_Escape),
            flags: .maskCommand,
            triggerModifier: .command,
            isSwitcherActive: true,
            isEnabled: true
        )
        #expect(esc.action == .cancel)
        #expect(esc.consumeEvent == true)
    }

    @Test("SwitcherLayout always centers panel deterministically inside visible screen bounds")
    func switcherLayoutCentering() {
        let visible = CGRect(x: 0, y: 40, width: 1512, height: 900)
        for count in [1, 3, 6, 12, 24] {
            let cols = SwitcherLayout.computeColumns(itemCount: count, visibleFrame: visible, cardSize: .regular)
            let size = SwitcherLayout.panelSize(
                itemCount: count,
                columns: cols,
                cardSize: .regular,
                showThumbnails: true,
                visibleFrame: visible
            )
            let frame = SwitcherLayout.centeredFrame(size: size, in: visible)

            #expect(frame.minX >= visible.minX)
            #expect(frame.maxX <= visible.maxX)
            #expect(frame.minY >= visible.minY)
            #expect(frame.maxY <= visible.maxY)
            #expect(abs(frame.midX - visible.midX) <= 1.0)
            #expect(abs(frame.midY - visible.midY) <= 1.0)
        }
    }
}
