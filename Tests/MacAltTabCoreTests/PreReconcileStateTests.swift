import AppKit
import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("PreReconcileState & Warmup")
struct PreReconcileStateTests {
    private func makeSnapshot(activeID: CGWindowID) -> DiscoveredWindows {
        let win = WindowInfo(
            id: activeID,
            pid: 42,
            appName: "TestApp",
            bundleIdentifier: "com.test.app",
            title: "Window \(activeID)",
            frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            isMinimized: false,
            isHidden: false,
            isOnActiveSpace: true,
            isFullscreen: false
        )
        return DiscoveredWindows(
            windows: [win],
            axElements: [:],
            activeWindowID: activeID,
            rejectedWindowIDs: [],
            onScreenWindowIDs: [activeID],
            stageManagerOffStageWindowIDs: []
        )
    }

    @Test("Resolves fresh, stale-while-revalidate on dirty/focus/age, fallback, and syncRequired cleanly")
    func preReconcileStateLifecycle() {
        var state = PreReconcileState()
        let baseNs: UInt64 = 10_000_000_000 // 10s

        // 1. Empty state with no fallback -> syncRequired
        if case .syncRequired = state.resolveForSession(nowNs: baseNs, fallbackCached: nil) {
            // expected
        } else {
            Issue.record("Expected syncRequired when no snapshot or fallback exists")
        }

        // 2. Empty state with fallback cachedSnapshot -> staleWhileRevalidate without trusting activeWindowID
        let fallback = makeSnapshot(activeID: 100)
        if case .staleWhileRevalidate(let snap, let trustActive) = state.resolveForSession(nowNs: baseNs, fallbackCached: fallback) {
            #expect(snap.activeWindowID == 100)
            #expect(!trustActive)
        } else {
            Issue.record("Expected staleWhileRevalidate from fallbackCached")
        }

        // 3. Stored fresh snapshot within 400ms -> fresh
        let snap1 = makeSnapshot(activeID: 200)
        state.store(snap1, capturedAtNs: baseNs)
        #expect(!state.shouldTriggerAsyncRefresh(nowNs: baseNs + 50_000_000, minIntervalMs: 120))
        if case .fresh(let resolved) = state.resolveForSession(nowNs: baseNs + 200_000_000, fallbackCached: fallback) {
            #expect(resolved.activeWindowID == 200)
        } else {
            Issue.record("Expected fresh hit within 400ms")
        }

        // 4. Marked dirty (e.g. onWindowsChanged) -> keeps snapshot for SWR instead of blocking on sync reconcile
        state.markDirty()
        #expect(state.shouldTriggerAsyncRefresh(nowNs: baseNs + 210_000_000, minIntervalMs: 120))
        if case .staleWhileRevalidate(let resolved, let trustActive) = state.resolveForSession(nowNs: baseNs + 210_000_000, fallbackCached: fallback) {
            #expect(resolved.activeWindowID == 200)
            #expect(!trustActive)
        } else {
            Issue.record("Expected staleWhileRevalidate after markDirty")
        }

        // 5. Re-storing clears dirty flag; subsequent focus change prevents old snapshot from overwriting MRU head
        let t2 = baseNs + 500_000_000
        state.store(makeSnapshot(activeID: 201), capturedAtNs: t2)
        state.recordFocusChange(atNs: t2 + 10_000_000)
        #expect(state.shouldTriggerAsyncRefresh(nowNs: t2 + 20_000_000, minIntervalMs: 120))
        if case .staleWhileRevalidate(let resolved, let trustActive) = state.resolveForSession(nowNs: t2 + 20_000_000, fallbackCached: fallback) {
            #expect(resolved.activeWindowID == 201)
            #expect(!trustActive)
        } else {
            Issue.record("Expected staleWhileRevalidate with trustActive=false when snapshot predates focus change")
        }

        // 6. Snapshot captured after focus change restores fresh hit
        let t3 = t2 + 50_000_000
        state.store(makeSnapshot(activeID: 202), capturedAtNs: t3)
        if case .fresh(let resolved) = state.resolveForSession(nowNs: t3 + 100_000_000, fallbackCached: fallback) {
            #expect(resolved.activeWindowID == 202)
        } else {
            Issue.record("Expected fresh hit after post-focus reconcile")
        }

        // 7. Older than 400ms but within 3000ms -> SWR while still trusting activeWindowID (no focus/window change)
        if case .staleWhileRevalidate(let resolved, let trustActive) = state.resolveForSession(nowNs: t3 + 1_200_000_000, fallbackCached: fallback) {
            #expect(resolved.activeWindowID == 202)
            #expect(trustActive)
        } else {
            Issue.record("Expected staleWhileRevalidate with trustActive=true for moderately aged clean snapshot")
        }
    }

    @Test("SwitcherPanelController keeps warmed SwiftUI grid mounted and prestages real layout while hidden")
    @MainActor
    func switcherPanelControllerWarmupAndPrestage() {
        let vm = SwitcherViewModel()
        let controller = SwitcherPanelController(viewModel: vm)

        controller.warmUp()
        #expect(!controller.isVisible)
        // Warmup must keep the multi-card view graph mounted so SwiftUI does not tear down windowGrid
        #expect(vm.items.count == 6)

        let dummyIcon = NSWorkspace.shared.icon(for: .application)
        let realItems = (1...8).map { idx in
            SwitcherWindowItem(
                info: WindowInfo(
                    id: CGWindowID(500 + idx),
                    pid: 99,
                    appName: "App \(idx)",
                    bundleIdentifier: nil,
                    title: "Doc \(idx)",
                    frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                    isMinimized: false,
                    isHidden: false,
                    isOnActiveSpace: true,
                    isFullscreen: false
                ),
                appIcon: dummyIcon,
                thumbnail: nil
            )
        }
        controller.prestageLayout(
            items: realItems,
            columns: 4,
            cardSize: .regular,
            showThumbnails: true,
            triggerSymbol: "⌘",
            screenTarget: .mainScreen
        )
        #expect(!controller.isVisible)
        #expect(vm.items.count == 8)
        #expect(vm.columns == 4)
    }
}
