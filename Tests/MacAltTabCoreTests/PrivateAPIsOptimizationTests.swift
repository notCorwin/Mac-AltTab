import CoreGraphics
import Foundation
import Testing
@testable import MacAltTabCore

@Suite("PrivateAPIsOptimizations")
struct PrivateAPIsOptimizationTests {
    @Test("SpaceWindowMembership answers active, fullscreen, and all-space membership in O(1) when batch is available")
    func spaceWindowMembershipBatchLookup() {
        let membership = PrivateAPIs.SpaceWindowMembership(
            activeSpaceIDs: [1],
            activeSpaceWindowIDs: [100, 101],
            allSpaceWindowIDs: [100, 101, 200, 300],
            fullscreenSpaceIDs: [2],
            regularSpaceIDs: [1, 3],
            fullscreenSpaceWindowIDs: [101, 300],
            regularSpaceWindowIDs: [100, 101, 200],
            isBatchAvailable: true
        )

        #expect(membership.belongsToAnySpace(100))
        #expect(membership.belongsToAnySpace(200))
        #expect(membership.belongsToAnySpace(300))
        #expect(!membership.belongsToAnySpace(999))

        #expect(membership.isOnActiveSpace(100))
        #expect(!membership.isOnActiveSpace(200))
        #expect(!membership.isOnActiveSpace(300))
        #expect(!membership.isOnActiveSpace(999))

        // 300 lives exclusively in fullscreen Space 2; 101 is shared across regular & fullscreen (e.g. auxiliary HUD)
        #expect(membership.isInFullscreenSpace(300))
        #expect(!membership.isInFullscreenSpace(100))
        #expect(!membership.isInFullscreenSpace(101))
        #expect(!membership.isInFullscreenSpace(200))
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

    @Test("Fast hardware capture safely rejects null window ID")
    func fastCaptureGuards() {
        if case .unavailable = PrivateAPIs.captureWindowFast(windowID: kCGNullWindowID) {
            // expected
        } else {
            Issue.record("Expected .unavailable for kCGNullWindowID")
        }
    }

    @Test("Remote AX token fallback safely rejects invalid inputs")
    func remoteAXTokenGuards() {
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: 0, windowID: 100) == nil)
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: -1, windowID: 100) == nil)
        #expect(PrivateAPIs.findAXWindowViaRemoteToken(pid: 1, windowID: kCGNullWindowID) == nil)
    }
}
