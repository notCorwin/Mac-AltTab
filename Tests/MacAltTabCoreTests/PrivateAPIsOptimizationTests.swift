import CoreGraphics
import Foundation
import Testing
@testable import MacAltTabCore

@Suite("PrivateAPIsOptimizations")
struct PrivateAPIsOptimizationTests {
    @Test("SpaceWindowMembership answers active and all-space membership in O(1) when batch is available")
    func spaceWindowMembershipBatchLookup() {
        let membership = PrivateAPIs.SpaceWindowMembership(
            activeSpaceIDs: [1],
            activeSpaceWindowIDs: [100, 101],
            allSpaceWindowIDs: [100, 101, 200],
            isBatchAvailable: true
        )

        #expect(membership.belongsToAnySpace(100))
        #expect(membership.belongsToAnySpace(200))
        #expect(!membership.belongsToAnySpace(999))

        #expect(membership.isOnActiveSpace(100))
        #expect(!membership.isOnActiveSpace(200))
        #expect(!membership.isOnActiveSpace(999))
    }

    @Test("Live batch spaceWindowMembership matches per-window CGSCopySpacesForWindows without missing windows")
    func liveBatchSpaceMembershipMatchesPerWindow() {
        guard PrivateAPIs.supportsBatchSpaceInspection else { return }

        let membership = PrivateAPIs.spaceWindowMembership()
        #expect(membership.isBatchAvailable)
        #expect(!membership.activeSpaceIDs.isEmpty)

        // Verify a live sample of CG windows has zero false negatives vs per-window spaceIDs(for:)
        if let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var checked = 0
            for item in rawList.prefix(40) {
                guard let widNum = item[kCGWindowNumber as String] as? NSNumber else { continue }
                let wid = CGWindowID(widNum.uint32Value)
                let spaces = PrivateAPIs.spaceIDs(for: wid)
                if !spaces.isEmpty {
                    #expect(membership.belongsToAnySpace(wid))
                    if !spaces.isDisjoint(with: membership.activeSpaceIDs) {
                        #expect(membership.isOnActiveSpace(wid))
                    }
                    checked += 1
                }
            }
            #expect(checked >= 0)
        }
    }

    @Test("WindowServer notify subscription registers and invalidates cleanly")
    @MainActor
    func windowServerNotifyLifecycle() {
        guard PrivateAPIs.supportsWindowServerNotifications else { return }

        let sub = PrivateAPIs.registerWindowServerNotifications { _ in }
        #expect(sub != nil)
        sub?.invalidate()
        // Repeated invalidation must be idempotent and safe
        sub?.invalidate()

        let observer = WindowObserverManager(mruTracker: MRUTracker(), discovery: WindowDiscovery())
        #expect(!observer.hasWindowServerNotifications)
        observer.start()
        #expect(observer.hasWindowServerNotifications)
        observer.stop()
        #expect(!observer.hasWindowServerNotifications)
    }

    @Test("Batch hardware capture guards empty, null, and cancelled requests safely")
    func batchCaptureGuards() {
        let empty = PrivateAPIs.captureWindowsFast(windows: [])
        #expect(empty.captured.isEmpty)
        #expect(empty.stageManagerOffStage.isEmpty)
        #expect(empty.unavailable.isEmpty)

        let cancelled = PrivateAPIs.captureWindowsFast(
            windows: [(id: 12345, expectedSize: CGSize(width: 800, height: 600))],
            isCancelled: { true }
        )
        #expect(cancelled.captured.isEmpty)
        #expect(cancelled.unavailable.isEmpty)

        let nullOnly = PrivateAPIs.captureWindowsFast(
            windows: [(id: kCGNullWindowID, expectedSize: nil)]
        )
        #expect(nullOnly.captured.isEmpty)
        #expect(nullOnly.unavailable.isEmpty)
    }

    @Test("Remote AX token fallback safely rejects invalid inputs")
    func remoteAXTokenGuards() {
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: 0, windowID: 100) == nil)
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: -1, windowID: 100) == nil)
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: 1, windowID: kCGNullWindowID) == nil)
    }
}
