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

    @Test("HotkeyInterceptor defaults to enabled with Command + Tab")
    @MainActor
    func hotkeyInterceptorDefaults() {
        let interceptor = HotkeyInterceptor()
        #expect(interceptor.isEnabled == true)
        #expect(interceptor.triggerModifier == .command)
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

    @Test("SwitcherLayout balances columns across visible rows and preserves maxCols when scrolling")
    func switcherLayoutBalancedRows() {
        let wideVisible = CGRect(x: 0, y: 0, width: 1920, height: 1080) // maxCols = 6 for .regular
        let expectedWide: [(Int, Int, [Int])] = [
            (1, 1, [1]),
            (6, 6, [6]),
            (7, 4, [4, 3]),
            (8, 4, [4, 4]),
            (9, 5, [5, 4]),
            (10, 5, [5, 5]),
            (11, 6, [6, 5]),
            (12, 6, [6, 6]),
            (13, 5, [5, 5, 3]),
            (14, 5, [5, 5, 4]),
            (15, 5, [5, 5, 5]),
            (16, 6, [6, 6, 4]),
            (18, 6, [6, 6, 6]),
            (19, 6, [6, 6, 6, 1]), // > maxVisibleRows -> keep maxCols for scrolling
            (24, 6, [6, 6, 6, 6])
        ]

        for (count, expectedCols, expectedRowCounts) in expectedWide {
            let cols = SwitcherLayout.computeColumns(itemCount: count, visibleFrame: wideVisible, cardSize: .regular)
            #expect(cols == expectedCols)
            let rowCounts = SwitcherLayout.rowRanges(itemCount: count, columns: cols).map(\.count)
            #expect(rowCounts == expectedRowCounts)
        }

        // 14" MacBook Pro logical width (1512px) fits maxCols = 5 for .regular
        let laptopVisible = CGRect(x: 0, y: 0, width: 1512, height: 900)
        #expect(SwitcherLayout.computeColumns(itemCount: 5, visibleFrame: laptopVisible, cardSize: .regular) == 5)
        #expect(SwitcherLayout.computeColumns(itemCount: 6, visibleFrame: laptopVisible, cardSize: .regular) == 3)
        #expect(SwitcherLayout.computeColumns(itemCount: 7, visibleFrame: laptopVisible, cardSize: .regular) == 4)
        #expect(SwitcherLayout.computeColumns(itemCount: 16, visibleFrame: laptopVisible, cardSize: .regular) == 5)
        #expect(SwitcherLayout.rowRanges(itemCount: 0, columns: 4).isEmpty)
    }

    @Test("PointerHoverGate suppresses hover during keyboard selection until pointer intentionally moves")
    func pointerHoverGateBehavior() {
        var gate = PointerHoverGate(activationDistance: 2.0)
        #expect(!gate.isHoverActive)

        // Panel opens or keyboard selects while pointer rests at (100, 100)
        gate.suppress(at: CGPoint(x: 100, y: 100))
        #expect(!gate.isHoverActive)

        // Sub-threshold sensor jitter keeps hover suppressed
        let jitterActive = gate.recordPointerMove(to: CGPoint(x: 101, y: 101))
        #expect(!jitterActive)
        #expect(!gate.isHoverActive)

        // Intentional pointer movement activates hover feedback
        let movedActive = gate.recordPointerMove(to: CGPoint(x: 103, y: 100))
        #expect(movedActive)
        #expect(gate.isHoverActive)

        // Subsequent keyboard navigation suppresses hover again from new cursor position
        gate.suppress(at: CGPoint(x: 103, y: 100))
        #expect(!gate.isHoverActive)
        let afterKeyJitter = gate.recordPointerMove(to: CGPoint(x: 103.5, y: 100.5))
        #expect(!afterKeyJitter)

        gate.reset()
        #expect(!gate.isHoverActive)
    }

    @Test("Hover updates on SwitcherViewModel never alter keyboard selection")
    @MainActor
    func hoverDoesNotChangeSelection() {
        let vm = SwitcherViewModel()
        vm.selectedIndex = 1

        vm.setHovered(windowID: 30, isHovering: true)
        #expect(vm.selectedIndex == 1)
        #expect(vm.hoveredWindowID == 30)

        // Out-of-order enter on card 40 followed by exit on card 30 preserves card 40
        vm.setHovered(windowID: 40, isHovering: true)
        vm.setHovered(windowID: 30, isHovering: false)
        #expect(vm.hoveredWindowID == 40)
        #expect(vm.selectedIndex == 1)

        vm.isPointerHoverActive = true
        vm.clearHoverState()
        #expect(vm.hoveredWindowID == nil)
        #expect(!vm.isPointerHoverActive)
        #expect(vm.selectedIndex == 1)
    }

    @Test("Reconciling windows mid-session preserves the currently selected window ID")
    func reconcilePreservesSelection() {
        var session = SwitcherSession()
        let initial = sampleWindows(4) // ids: 1, 2, 3, 4
        _ = session.begin(windows: initial, direction: .forward) // selects id 2 (index 1)
        _ = session.cycle(.forward) // selects id 3 (index 2)
        #expect(session.selectedWindow?.id == 3)

        // Background AX refresh inserts a new window at index 0 and drops id 1
        let updated = [
            WindowInfo(id: 99, pid: 200, appName: "NewApp", title: "Fresh"),
            initial[1],
            WindowInfo(id: 3, pid: 103, appName: "App 3", title: "Updated Title 3"),
            initial[3]
        ]
        session.reconcile(windows: updated)
        #expect(session.isActive)
        #expect(session.selectedWindow?.id == 3)
        #expect(session.selectedWindow?.title == "Updated Title 3")
        #expect(session.selectedIndex == 2)

        // If selected window disappears, index clamps cleanly
        session.reconcile(windows: [updated[0], updated[1]])
        #expect(session.isActive)
        #expect(session.selectedIndex == 1)

        // Empty list resets the session
        session.reconcile(windows: [])
        #expect(!session.isActive)
    }
}
