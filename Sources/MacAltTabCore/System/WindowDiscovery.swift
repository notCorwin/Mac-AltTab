import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct DiscoveredWindows: @unchecked Sendable {
    public let windows: [WindowInfo]
    public let axElements: [CGWindowID: AXUIElement]
    public let activeWindowID: CGWindowID?
    public let rejectedWindowIDs: Set<CGWindowID>
    public let onScreenWindowIDs: Set<CGWindowID>
    public let stageManagerOffStageWindowIDs: Set<CGWindowID>

    public init(
        windows: [WindowInfo],
        axElements: [CGWindowID: AXUIElement],
        activeWindowID: CGWindowID?,
        rejectedWindowIDs: Set<CGWindowID> = [],
        onScreenWindowIDs: Set<CGWindowID> = [],
        stageManagerOffStageWindowIDs: Set<CGWindowID> = []
    ) {
        self.windows = windows
        self.axElements = axElements
        self.activeWindowID = activeWindowID
        self.rejectedWindowIDs = rejectedWindowIDs
        self.onScreenWindowIDs = onScreenWindowIDs
        self.stageManagerOffStageWindowIDs = stageManagerOffStageWindowIDs
    }
}

/// Discovers switchable user windows across all running regular apps, minimized windows, and Spaces.
public final class WindowDiscovery: @unchecked Sendable {
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    private struct AppSnapshot: Sendable {
        let pid: pid_t
        let localizedName: String?
        let bundleIdentifier: String?
        let isHidden: Bool
    }

    private struct SelfWindowSnapshot: Sendable {
        let wid: CGWindowID
        let appName: String
        let bundleIdentifier: String?
        let title: String
        let frame: CGRect
        let isMiniaturized: Bool
        let isHidden: Bool
        let isOnActiveSpace: Bool
        let isFullscreen: Bool
    }

    private struct DiscoveryEnv: Sendable {
        let apps: [AppSnapshot]
        let selfWindows: [SelfWindowSnapshot]
        let selfActiveWindowID: CGWindowID?
        let screenSizes: [CGSize]
        let frontPID: pid_t?
    }

    private struct CGRecord: Sendable {
        let wid: CGWindowID
        let pid: pid_t
        let layer: Int
        let alpha: Double
        let bounds: CGRect
        let name: String
        let zOrder: Int
    }

    private struct AppAXResult: @unchecked Sendable {
        var windows: [WindowInfo] = []
        var axElements: [CGWindowID: AXUIElement] = [:]
        var zOrders: [CGWindowID: Int] = [:]
        var seenIDs: Set<CGWindowID> = []
        var rejectedIDs: Set<CGWindowID> = []
        var stageManagerOffStageIDs: Set<CGWindowID> = []
    }

    private final class ConcurrentResults: @unchecked Sendable {
        var slots: [AppAXResult]
        init(count: Int) { self.slots = Array(repeating: AppAXResult(), count: count) }
    }

    private static let batchedWindowAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXMinimizedAttribute,
        "AXFullScreen",
        kAXPositionAttribute,
        kAXSizeAttribute
    ]

    public init() {}

    /// Returns whether an in-process AppKit `NSWindow` is a standard user-facing window
    /// (such as Settings) eligible to appear in the switcher, excluding HUD `NSPanel`s and system chrome.
    @MainActor
    public static func isSwitchableSelfWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.windowNumber > 0
            && window.level == .normal
            && window.styleMask.contains(.titled)
            && window.canBecomeMain
    }

    /// Fast, non-blocking synchronous reconciliation using WindowServer CGWindowList + a cached
    /// AX snapshot. Performs ZERO cross-process AX IPC calls.
    @MainActor
    public func fastReconcile(
        cached: DiscoveredWindows?,
        includeMinimized: Bool = true,
        includeHidden: Bool = false,
        includeFullscreen: Bool = false,
        includeAllSpaces: Bool = true,
        mruHeadWindowID: CGWindowID? = nil
    ) -> DiscoveredWindows {
        performFastReconcile(
            cached: cached,
            env: captureEnvironment(),
            includeMinimized: includeMinimized,
            includeHidden: includeHidden,
            includeFullscreen: includeFullscreen,
            includeAllSpaces: includeAllSpaces,
            mruHeadWindowID: mruHeadWindowID
        )
    }

    /// Off-main-thread variant of `fastReconcile`, used for speculative pre-reconciliation.
    @MainActor
    public func fastReconcileAsync(
        cached: DiscoveredWindows?,
        includeMinimized: Bool = true,
        includeHidden: Bool = false,
        includeFullscreen: Bool = false,
        includeAllSpaces: Bool = true,
        mruHeadWindowID: CGWindowID? = nil
    ) async -> DiscoveredWindows {
        let env = captureEnvironment()
        return await Task.detached(priority: .userInitiated) { [self] in
            self.performFastReconcile(
                cached: cached,
                env: env,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces,
                mruHeadWindowID: mruHeadWindowID
            )
        }.value
    }

    /// Runs full CG + parallel batched AX discovery completely off the main thread.
    @MainActor
    public func discoverAsync(
        includeMinimized: Bool = true,
        includeHidden: Bool = false,
        includeFullscreen: Bool = false,
        includeAllSpaces: Bool = true
    ) async -> DiscoveredWindows {
        let env = captureEnvironment()
        return await Task.detached(priority: .userInitiated) { [self] in
            self.performFullDiscover(
                env: env,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces
            )
        }.value
    }

    public func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        guard pid != selfPID else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.06)

        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, attr as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXUIElementGetTypeID(),
               let wid = PrivateAPIs.windowID(for: unsafeDowncast(ref, to: AXUIElement.self)) {
                return wid
            }
        }
        return nil
    }

    /// Detects whether a window's WindowServer `CGWindowBounds` represents a shrunken 3D-tilted
    /// macOS Stage Manager sidebar strip miniature rather than an on-stage window.
    public static func isStageManagerStripBounds(
        _ cgBounds: CGRect,
        logicalSize: CGSize?,
        stripRects: [CGRect]
    ) -> Bool {
        guard !stripRects.isEmpty, cgBounds.width > 1, cgBounds.height > 1 else { return false }
        if stripRects.contains(where: {
            abs(cgBounds.minX - $0.minX) <= 4 && abs(cgBounds.minY - $0.minY) <= 4
                && abs(cgBounds.width - $0.width) <= 4 && abs(cgBounds.height - $0.height) <= 4
        }) {
            return true
        }
        if let logicalSize, logicalSize.width >= 100, logicalSize.height >= 80 {
            return cgBounds.width < logicalSize.width * 0.55 || cgBounds.height < logicalSize.height * 0.55
        }
        return false
    }

    // MARK: - MainActor Snapshots

    @MainActor
    private func captureEnvironment() -> DiscoveryEnv {
        let (selfWindows, selfActiveID) = snapshotSelfWindows()
        let apps = snapshotRegularApps(includeSelf: !selfWindows.isEmpty)
        return DiscoveryEnv(
            apps: apps,
            selfWindows: selfWindows,
            selfActiveWindowID: selfActiveID,
            screenSizes: NSScreen.screens.map(\.frame.size),
            frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
    }

    @MainActor
    private func snapshotSelfWindows() -> (windows: [SelfWindowSnapshot], activeWindowID: CGWindowID?) {
        guard let app = NSApp else { return ([], nil) }

        let currentApp = NSRunningApplication.current
        let appName = currentApp.localizedName
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "Mac AltTab"
        let bundleID = currentApp.bundleIdentifier ?? Bundle.main.bundleIdentifier
        let isHidden = app.isHidden
        let isRegular = app.activationPolicy() == .regular
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let activeNSWindow = app.keyWindow ?? app.mainWindow
        let spaceMembership: PrivateAPIs.SpaceWindowMembership? = (PrivateAPIs.supportsSpaceInspection && isHidden && isRegular)
            ? PrivateAPIs.spaceWindowMembership()
            : nil

        var snapshots: [SelfWindowSnapshot] = []
        var activeID: CGWindowID?

        for win in app.windows where Self.isSwitchableSelfWindow(win) {
            let wid = CGWindowID(win.windowNumber)
            // Exclude closed resident windows (isReleasedWhenClosed == false) while keeping Cmd+H hidden windows.
            if !win.isVisible && !win.isMiniaturized {
                guard isHidden && isRegular else { continue }
                if let spaceMembership, !spaceMembership.belongsToAnySpace(wid) { continue }
            }

            let nsFrame = win.frame
            let cgFrame = primaryHeight > 0
                ? CGRect(x: nsFrame.origin.x, y: primaryHeight - nsFrame.maxY, width: nsFrame.width, height: nsFrame.height)
                : nsFrame

            snapshots.append(SelfWindowSnapshot(
                wid: wid,
                appName: appName,
                bundleIdentifier: bundleID,
                title: win.title,
                frame: cgFrame,
                isMiniaturized: win.isMiniaturized,
                isHidden: isHidden,
                isOnActiveSpace: win.isOnActiveSpace,
                isFullscreen: win.styleMask.contains(.fullScreen)
            ))

            if win === activeNSWindow && !win.isMiniaturized && !isHidden {
                activeID = wid
            }
        }
        return (snapshots, activeID)
    }

    @MainActor
    private func snapshotRegularApps(includeSelf: Bool) -> [AppSnapshot] {
        var result: [AppSnapshot] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated else { return nil }
            let isSelf = app.processIdentifier == selfPID
            guard app.activationPolicy == .regular || (isSelf && includeSelf) else { return nil }
            return AppSnapshot(
                pid: app.processIdentifier,
                localizedName: app.localizedName,
                bundleIdentifier: app.bundleIdentifier,
                isHidden: app.isHidden
            )
        }
        if includeSelf && !result.contains(where: { $0.pid == selfPID }) {
            let current = NSRunningApplication.current
            result.append(AppSnapshot(
                pid: selfPID,
                localizedName: current.localizedName,
                bundleIdentifier: current.bundleIdentifier ?? Bundle.main.bundleIdentifier,
                isHidden: NSApp?.isHidden ?? current.isHidden
            ))
        }
        return result
    }

    // MARK: - WindowServer & Merge Helpers

    private func readCGWindowList(
        appByPID: [pid_t: AppSnapshot]
    ) -> (cgByID: [CGWindowID: CGRecord], cgRecordsInOrder: [CGRecord], onScreenIDs: Set<CGWindowID>, stageManagerStripRects: [CGRect]) {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return ([:], [], [], [])
        }

        var cgByID: [CGWindowID: CGRecord] = [:]
        var cgRecordsInOrder: [CGRecord] = []
        var onScreenIDs = Set<CGWindowID>()
        var stageManagerStripRects: [CGRect] = []
        cgByID.reserveCapacity(min(rawList.count, 128))
        cgRecordsInOrder.reserveCapacity(min(rawList.count, 128))

        let ownerPIDKey = kCGWindowOwnerPID as String
        let ownerNameKey = kCGWindowOwnerName as String
        let numberKey = kCGWindowNumber as String
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let nameKey = kCGWindowName as String
        let boundsKey = kCGWindowBounds as String
        let onScreenKey = kCGWindowIsOnscreen as String

        for (idx, dict) in rawList.enumerated() {
            guard let pid = (dict[ownerPIDKey] as? NSNumber)?.int32Value else { continue }
            let isOnScreen = (dict[onScreenKey] as? NSNumber)?.boolValue ?? false
            let layer = (dict[layerKey] as? NSNumber)?.intValue ?? -1

            if appByPID[pid] == nil {
                // Capture live Stage Manager sidebar strip item rects owned by WindowManager
                if isOnScreen, layer == 0,
                   (dict[ownerNameKey] as? String) == "WindowManager",
                   let boundsDict = dict[boundsKey] as? NSDictionary {
                    var stripBounds = CGRect.zero
                    if CGRectMakeWithDictionaryRepresentation(boundsDict, &stripBounds),
                       stripBounds.width > 10, stripBounds.height > 10,
                       stripBounds.width <= 400, stripBounds.height <= 400 {
                        stageManagerStripRects.append(stripBounds)
                    }
                }
                continue
            }

            guard let widVal = (dict[numberKey] as? NSNumber)?.int64Value, widVal > 0 else { continue }
            let wid = CGWindowID(widVal)
            if isOnScreen { onScreenIDs.insert(wid) }

            var bounds = CGRect.zero
            if let boundsDict = dict[boundsKey] as? NSDictionary {
                CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds)
            }

            let record = CGRecord(
                wid: wid,
                pid: pid,
                layer: layer,
                alpha: (dict[alphaKey] as? NSNumber)?.doubleValue ?? 1.0,
                bounds: bounds,
                name: (dict[nameKey] as? String) ?? "",
                zOrder: idx
            )
            cgByID[wid] = record
            cgRecordsInOrder.append(record)
        }

        return (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects)
    }

    private static func isFullscreenBounds(_ bounds: CGRect, screenSizes: [CGSize]) -> Bool {
        screenSizes.contains { abs(bounds.width - $0.width) < 4 && abs(bounds.height - $0.height) < 4 }
    }

    private static func sortByZOrder(_ windows: Dictionary<CGWindowID, WindowInfo>.Values, zOrderByID: [CGWindowID: Int]) -> [WindowInfo] {
        windows.sorted { lhs, rhs in
            let lz = zOrderByID[lhs.id] ?? Int.max
            let rz = zOrderByID[rhs.id] ?? Int.max
            return lz != rz ? lz < rz : lhs.id < rhs.id
        }
    }

    private func mergeSelfWindows(
        _ selfWindows: [SelfWindowSnapshot],
        cgByID: [CGWindowID: CGRecord],
        onScreenIDs: Set<CGWindowID>,
        stageManagerStripRects: [CGRect],
        screenSizes: [CGSize],
        spaceMembership: PrivateAPIs.SpaceWindowMembership?,
        includeMinimized: Bool,
        includeHidden: Bool,
        includeFullscreen: Bool,
        includeAllSpaces: Bool,
        windowByID: inout [CGWindowID: WindowInfo],
        zOrderByID: inout [CGWindowID: Int],
        stageManagerOffStageIDs: inout Set<CGWindowID>
    ) {
        for selfWin in selfWindows {
            let cg = cgByID[selfWin.wid]
            let isOnScreen = onScreenIDs.contains(selfWin.wid)
            let isMinimized = selfWin.isMiniaturized && !isOnScreen
            if isMinimized && !includeMinimized { continue }
            if selfWin.isHidden && !includeHidden { continue }

            let onActiveSpace: Bool
            if isOnScreen {
                onActiveSpace = true
            } else if let spaceMembership, !spaceMembership.activeSpaceIDs.isEmpty {
                onActiveSpace = spaceMembership.isOnActiveSpace(selfWin.wid)
            } else {
                onActiveSpace = selfWin.isOnActiveSpace
            }

            let isStageManagerStrip = isOnScreen && cg.map {
                Self.isStageManagerStripBounds($0.bounds, logicalSize: selfWin.frame.size, stripRects: stageManagerStripRects)
            } ?? false
            let bounds = (!isStageManagerStrip && (cg?.bounds.width ?? 0) > 1 && (cg?.bounds.height ?? 0) > 1)
                ? (cg?.bounds ?? selfWin.frame)
                : selfWin.frame
            let isFullscreen = selfWin.isFullscreen
                || (spaceMembership?.isInFullscreenSpace(selfWin.wid) ?? Self.isFullscreenBounds(bounds, screenSizes: screenSizes))

            let candidate = WindowFilter.Candidate(
                windowID: selfWin.wid,
                pid: selfPID,
                ownerBundleID: selfWin.bundleIdentifier,
                isRegularApp: true,
                layer: cg?.layer ?? 0,
                alpha: cg?.alpha ?? 1.0,
                bounds: bounds,
                axRole: "AXWindow",
                axSubrole: "AXStandardWindow",
                isMinimized: isMinimized,
                isHidden: selfWin.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces
            ) else {
                continue
            }

            if isStageManagerStrip { stageManagerOffStageIDs.insert(selfWin.wid) }
            windowByID[selfWin.wid] = WindowInfo(
                id: selfWin.wid,
                pid: selfPID,
                appName: selfWin.appName,
                bundleIdentifier: selfWin.bundleIdentifier,
                title: selfWin.title.isEmpty ? (cg?.name ?? "") : selfWin.title,
                frame: bounds,
                isMinimized: isMinimized,
                isHidden: selfWin.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            zOrderByID[selfWin.wid] = cg?.zOrder ?? Int.max
        }
    }

    /// Merges external CGWindowList windows that are not yet in `windowByID`
    /// (used for newly opened windows during fastReconcile and off-Space windows during full discovery).
    private func mergeExternalCGWindows(
        cgRecordsInOrder: [CGRecord],
        appByPID: [pid_t: AppSnapshot],
        onScreenIDs: Set<CGWindowID>,
        stageManagerStripRects: [CGRect],
        screenSizes: [CGSize],
        spaceMembership: PrivateAPIs.SpaceWindowMembership?,
        includeMinimized: Bool,
        includeHidden: Bool,
        includeFullscreen: Bool,
        includeAllSpaces: Bool,
        skipIDs: Set<CGWindowID>,
        rejectActiveSpaceWithAX: Bool,
        skipUntiledHiddenOnActiveSpace: Bool,
        windowByID: inout [CGWindowID: WindowInfo],
        zOrderByID: inout [CGWindowID: Int],
        rejectedWindowIDs: inout Set<CGWindowID>,
        stageManagerOffStageIDs: inout Set<CGWindowID>
    ) {
        for cg in cgRecordsInOrder {
            guard cg.pid != selfPID,
                  windowByID[cg.wid] == nil,
                  !skipIDs.contains(cg.wid) else {
                continue
            }

            let isOnScreen = onScreenIDs.contains(cg.wid)
            if rejectActiveSpaceWithAX && isOnScreen {
                rejectedWindowIDs.insert(cg.wid)
                continue
            }

            guard let app = appByPID[cg.pid],
                  cg.bounds.width >= 120, cg.bounds.height >= 80 else {
                continue
            }

            if app.isHidden && !includeHidden { continue }

            var onActiveSpace = isOnScreen
            if !isOnScreen {
                if let spaceMembership {
                    guard spaceMembership.belongsToAnySpace(cg.wid) else { continue }
                    if !spaceMembership.activeSpaceIDs.isEmpty {
                        onActiveSpace = spaceMembership.isOnActiveSpace(cg.wid)
                        if rejectActiveSpaceWithAX && onActiveSpace {
                            rejectedWindowIDs.insert(cg.wid)
                            continue
                        }
                    }
                } else if cg.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
            }

            if skipUntiledHiddenOnActiveSpace && onActiveSpace && !isOnScreen && cg.name.isEmpty {
                continue
            }

            let isFullscreen = spaceMembership?.isInFullscreenSpace(cg.wid)
                ?? Self.isFullscreenBounds(cg.bounds, screenSizes: screenSizes)

            let candidate = WindowFilter.Candidate(
                windowID: cg.wid,
                pid: cg.pid,
                ownerBundleID: app.bundleIdentifier,
                isRegularApp: true,
                layer: cg.layer,
                alpha: cg.alpha,
                bounds: cg.bounds,
                axRole: nil,
                axSubrole: nil,
                isMinimized: false,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces
            ) else {
                continue
            }

            if isOnScreen && Self.isStageManagerStripBounds(cg.bounds, logicalSize: nil, stripRects: stageManagerStripRects) {
                stageManagerOffStageIDs.insert(cg.wid)
            }

            windowByID[cg.wid] = WindowInfo(
                id: cg.wid,
                pid: cg.pid,
                appName: app.localizedName ?? app.bundleIdentifier ?? "App",
                bundleIdentifier: app.bundleIdentifier,
                title: cg.name,
                frame: cg.bounds,
                isMinimized: false,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            zOrderByID[cg.wid] = cg.zOrder
        }
    }

    private func resolveSelfActiveWindowID(
        selfActiveWindowID: CGWindowID?,
        windowByID: [CGWindowID: WindowInfo],
        sortedByZ: [WindowInfo],
        onScreenIDs: Set<CGWindowID>
    ) -> CGWindowID? {
        if let selfActiveWindowID, windowByID[selfActiveWindowID] != nil {
            return selfActiveWindowID
        }
        return sortedByZ.first(where: { $0.pid == selfPID && onScreenIDs.contains($0.id) })?.id
            ?? sortedByZ.first(where: { $0.pid == selfPID })?.id
    }

    // MARK: - Core Implementations

    private func performFastReconcile(
        cached: DiscoveredWindows?,
        env: DiscoveryEnv,
        includeMinimized: Bool,
        includeHidden: Bool,
        includeFullscreen: Bool,
        includeAllSpaces: Bool,
        mruHeadWindowID: CGWindowID?
    ) -> DiscoveredWindows {
        let appByPID = Dictionary(uniqueKeysWithValues: env.apps.map { ($0.pid, $0) })
        let (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects) = readCGWindowList(appByPID: appByPID)
        let spaceMembership = PrivateAPIs.supportsSpaceInspection ? PrivateAPIs.spaceWindowMembership() : nil
        var rejectedIDs = cached?.rejectedWindowIDs ?? []

        var windowByID: [CGWindowID: WindowInfo] = [:]
        var axElementsByID: [CGWindowID: AXUIElement] = [:]
        var zOrderByID: [CGWindowID: Int] = [:]
        var stageManagerOffStageIDs = Set<CGWindowID>()

        mergeSelfWindows(
            env.selfWindows, cgByID: cgByID, onScreenIDs: onScreenIDs,
            stageManagerStripRects: stageManagerStripRects, screenSizes: env.screenSizes,
            spaceMembership: spaceMembership,
            includeMinimized: includeMinimized, includeHidden: includeHidden,
            includeFullscreen: includeFullscreen, includeAllSpaces: includeAllSpaces,
            windowByID: &windowByID, zOrderByID: &zOrderByID, stageManagerOffStageIDs: &stageManagerOffStageIDs
        )

        // Reconcile cached external windows against live CGWindowList & Space membership
        if let cached {
            for oldWin in cached.windows {
                guard oldWin.pid != selfPID, let app = appByPID[oldWin.pid], let cg = cgByID[oldWin.id] else { continue }

                let isOnScreen = onScreenIDs.contains(oldWin.id)
                let isMinimized = oldWin.isMinimized && !isOnScreen
                if isMinimized && !includeMinimized { continue }
                if app.isHidden && !includeHidden { continue }

                let isStageManagerStrip = isOnScreen && Self.isStageManagerStripBounds(
                    cg.bounds, logicalSize: oldWin.frame.size, stripRects: stageManagerStripRects
                )
                let bounds = (!isStageManagerStrip && cg.bounds.width > 1 && cg.bounds.height > 1) ? cg.bounds : oldWin.frame
                let isFullscreen: Bool
                if let spaceMembership, spaceMembership.isBatchAvailable {
                    isFullscreen = spaceMembership.isInFullscreenSpace(oldWin.id)
                        || (oldWin.isFullscreen && Self.isFullscreenBounds(bounds, screenSizes: env.screenSizes))
                } else {
                    isFullscreen = oldWin.isFullscreen || Self.isFullscreenBounds(bounds, screenSizes: env.screenSizes)
                }
                if isFullscreen && !includeFullscreen { continue }

                let onActiveSpace: Bool
                if isOnScreen {
                    onActiveSpace = true
                } else if let spaceMembership {
                    if !isMinimized && !app.isHidden && !spaceMembership.belongsToAnySpace(oldWin.id) { continue }
                    onActiveSpace = !spaceMembership.activeSpaceIDs.isEmpty
                        ? spaceMembership.isOnActiveSpace(oldWin.id)
                        : (!isMinimized && !app.isHidden && isFullscreen)
                } else {
                    onActiveSpace = !isMinimized && !app.isHidden && isFullscreen
                }

                if !includeAllSpaces && !onActiveSpace && !isMinimized && !app.isHidden && !isFullscreen { continue }

                if isStageManagerStrip { stageManagerOffStageIDs.insert(oldWin.id) }

                windowByID[oldWin.id] = WindowInfo(
                    id: oldWin.id,
                    pid: oldWin.pid,
                    appName: app.localizedName ?? oldWin.appName,
                    bundleIdentifier: app.bundleIdentifier ?? oldWin.bundleIdentifier,
                    title: !cg.name.isEmpty ? cg.name : oldWin.title,
                    frame: bounds,
                    isMinimized: isMinimized,
                    isHidden: app.isHidden,
                    isOnActiveSpace: onActiveSpace,
                    isFullscreen: isFullscreen
                )
                if let axEl = cached.axElements[oldWin.id] { axElementsByID[oldWin.id] = axEl }
                zOrderByID[oldWin.id] = cg.zOrder
            }
        }

        // Pick up any newly opened external windows from live CGWindowList
        mergeExternalCGWindows(
            cgRecordsInOrder: cgRecordsInOrder, appByPID: appByPID, onScreenIDs: onScreenIDs,
            stageManagerStripRects: stageManagerStripRects, screenSizes: env.screenSizes,
            spaceMembership: spaceMembership,
            includeMinimized: includeMinimized, includeHidden: includeHidden,
            includeFullscreen: includeFullscreen, includeAllSpaces: includeAllSpaces,
            skipIDs: rejectedIDs, rejectActiveSpaceWithAX: false, skipUntiledHiddenOnActiveSpace: cached != nil,
            windowByID: &windowByID, zOrderByID: &zOrderByID,
            rejectedWindowIDs: &rejectedIDs, stageManagerOffStageIDs: &stageManagerOffStageIDs
        )

        let sortedByZ = Self.sortByZOrder(windowByID.values, zOrderByID: zOrderByID)
        let activeID: CGWindowID? = {
            guard let frontPID = env.frontPID else { return nil }
            if frontPID == selfPID {
                return resolveSelfActiveWindowID(
                    selfActiveWindowID: env.selfActiveWindowID, windowByID: windowByID,
                    sortedByZ: sortedByZ, onScreenIDs: onScreenIDs
                )
            }
            if let headID = mruHeadWindowID, let headWin = windowByID[headID], headWin.pid == frontPID, !headWin.isMinimized {
                return headID
            }
            return sortedByZ.first(where: { $0.pid == frontPID && onScreenIDs.contains($0.id) })?.id
                ?? sortedByZ.first(where: { $0.pid == frontPID })?.id
        }()

        return DiscoveredWindows(
            windows: sortedByZ,
            axElements: axElementsByID,
            activeWindowID: activeID,
            rejectedWindowIDs: rejectedIDs,
            onScreenWindowIDs: onScreenIDs,
            stageManagerOffStageWindowIDs: stageManagerOffStageIDs
        )
    }

    private func performFullDiscover(
        env: DiscoveryEnv,
        includeMinimized: Bool,
        includeHidden: Bool,
        includeFullscreen: Bool,
        includeAllSpaces: Bool
    ) -> DiscoveredWindows {
        let appByPID = Dictionary(uniqueKeysWithValues: env.apps.map { ($0.pid, $0) })
        let (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects) = readCGWindowList(appByPID: appByPID)
        let hasAX = AXIsProcessTrusted()
        let spaceMembership = PrivateAPIs.supportsSpaceInspection ? PrivateAPIs.spaceWindowMembership() : nil

        var axElementsByID: [CGWindowID: AXUIElement] = [:]
        var windowByID: [CGWindowID: WindowInfo] = [:]
        var zOrderByID: [CGWindowID: Int] = [:]
        var seenAXWindowIDs = Set<CGWindowID>()
        var rejectedWindowIDs = Set<CGWindowID>()
        var stageManagerOffStageIDs = Set<CGWindowID>()

        mergeSelfWindows(
            env.selfWindows, cgByID: cgByID, onScreenIDs: onScreenIDs,
            stageManagerStripRects: stageManagerStripRects, screenSizes: env.screenSizes,
            spaceMembership: spaceMembership,
            includeMinimized: includeMinimized, includeHidden: includeHidden,
            includeFullscreen: includeFullscreen, includeAllSpaces: includeAllSpaces,
            windowByID: &windowByID, zOrderByID: &zOrderByID, stageManagerOffStageIDs: &stageManagerOffStageIDs
        )

        let externalApps = env.apps.filter { $0.pid != selfPID }
        if hasAX && !externalApps.isEmpty {
            let results = ConcurrentResults(count: externalApps.count)
            DispatchQueue.concurrentPerform(iterations: externalApps.count) { idx in
                results.slots[idx] = Self.queryAXWindows(
                    for: externalApps[idx], cgByID: cgByID, onScreenIDs: onScreenIDs,
                    stageManagerStripRects: stageManagerStripRects, spaceMembership: spaceMembership,
                    includeMinimized: includeMinimized, includeHidden: includeHidden,
                    includeFullscreen: includeFullscreen, includeAllSpaces: includeAllSpaces
                )
            }
            for res in results.slots {
                seenAXWindowIDs.formUnion(res.seenIDs)
                rejectedWindowIDs.formUnion(res.rejectedIDs)
                stageManagerOffStageIDs.formUnion(res.stageManagerOffStageIDs)
                for win in res.windows { windowByID[win.id] = win }
                axElementsByID.merge(res.axElements) { _, new in new }
                zOrderByID.merge(res.zOrders) { _, new in new }
            }
        }

        if includeAllSpaces || includeFullscreen || includeHidden || !hasAX {
            mergeExternalCGWindows(
                cgRecordsInOrder: cgRecordsInOrder, appByPID: appByPID, onScreenIDs: onScreenIDs,
                stageManagerStripRects: stageManagerStripRects, screenSizes: env.screenSizes,
                spaceMembership: spaceMembership,
                includeMinimized: includeMinimized, includeHidden: includeHidden,
                includeFullscreen: includeFullscreen, includeAllSpaces: includeAllSpaces,
                skipIDs: seenAXWindowIDs, rejectActiveSpaceWithAX: hasAX, skipUntiledHiddenOnActiveSpace: false,
                windowByID: &windowByID, zOrderByID: &zOrderByID,
                rejectedWindowIDs: &rejectedWindowIDs, stageManagerOffStageIDs: &stageManagerOffStageIDs
            )
        }

        let sortedByZ = Self.sortByZOrder(windowByID.values, zOrderByID: zOrderByID)
        let activeID: CGWindowID? = {
            guard let frontPID = env.frontPID else { return nil }
            if frontPID == selfPID {
                return resolveSelfActiveWindowID(
                    selfActiveWindowID: env.selfActiveWindowID, windowByID: windowByID,
                    sortedByZ: sortedByZ, onScreenIDs: onScreenIDs
                )
            }
            return hasAX ? focusedWindowID(for: frontPID) : nil
        }()

        return DiscoveredWindows(
            windows: sortedByZ,
            axElements: axElementsByID,
            activeWindowID: activeID,
            rejectedWindowIDs: rejectedWindowIDs,
            onScreenWindowIDs: onScreenIDs,
            stageManagerOffStageWindowIDs: stageManagerOffStageIDs
        )
    }

    private static func queryAXWindows(
        for app: AppSnapshot,
        cgByID: [CGWindowID: CGRecord],
        onScreenIDs: Set<CGWindowID>,
        stageManagerStripRects: [CGRect],
        spaceMembership: PrivateAPIs.SpaceWindowMembership?,
        includeMinimized: Bool,
        includeHidden: Bool,
        includeFullscreen: Bool,
        includeAllSpaces: Bool
    ) -> AppAXResult {
        var result = AppAXResult()
        let appEl = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.06)

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else {
            return result
        }

        let attrArray = batchedWindowAttributes as CFArray
        for axWin in axWindows {
            guard let wid = PrivateAPIs.windowID(for: axWin) else { continue }
            result.seenIDs.insert(wid)

            AXUIElementSetMessagingTimeout(axWin, 0.06)
            let attrs = readBatchedAttributes(axWin, attrArray: attrArray)
            let cg = cgByID[wid]
            let hasAXFrame = attrs.frame.width > 1 && attrs.frame.height > 1
            let bounds = hasAXFrame ? attrs.frame : (cg?.bounds ?? .zero)

            if let cg, onScreenIDs.contains(wid),
               isStageManagerStripBounds(cg.bounds, logicalSize: hasAXFrame ? attrs.frame.size : nil, stripRects: stageManagerStripRects) {
                result.stageManagerOffStageIDs.insert(wid)
            }

            let isFullscreen = attrs.isFullscreen || (spaceMembership?.isInFullscreenSpace(wid) ?? false)

            let onActiveSpace: Bool
            if let spaceMembership, !spaceMembership.activeSpaceIDs.isEmpty {
                onActiveSpace = spaceMembership.isOnActiveSpace(wid)
            } else {
                onActiveSpace = onScreenIDs.contains(wid) || (!attrs.isMinimized && !app.isHidden && isFullscreen)
            }

            let candidate = WindowFilter.Candidate(
                windowID: wid,
                pid: app.pid,
                ownerBundleID: app.bundleIdentifier,
                isRegularApp: true,
                layer: cg?.layer ?? 0,
                alpha: cg?.alpha ?? 1.0,
                bounds: bounds,
                axRole: attrs.role,
                axSubrole: attrs.subrole,
                isMinimized: attrs.isMinimized,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces
            ) else {
                if !WindowFilter.shouldInclude(
                    candidate,
                    includeMinimized: true,
                    includeHidden: true,
                    includeFullscreen: true,
                    includeAllSpaces: true
                ) {
                    result.rejectedIDs.insert(wid)
                }
                continue
            }

            result.windows.append(WindowInfo(
                id: wid,
                pid: app.pid,
                appName: app.localizedName ?? app.bundleIdentifier ?? "App",
                bundleIdentifier: app.bundleIdentifier,
                title: attrs.title.isEmpty ? (cg?.name ?? "") : attrs.title,
                frame: bounds,
                isMinimized: attrs.isMinimized,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            ))
            result.axElements[wid] = axWin
            result.zOrders[wid] = cg?.zOrder ?? Int.max
        }
        return result
    }

    // MARK: - Batched AX Attribute Helpers

    private struct BatchedWindowAttributes {
        let role: String?
        let subrole: String?
        let title: String
        let isMinimized: Bool
        let isFullscreen: Bool
        let frame: CGRect
    }

    private static func readBatchedAttributes(_ element: AXUIElement, attrArray: CFArray) -> BatchedWindowAttributes {
        var valuesRef: CFArray?
        if AXUIElementCopyMultipleAttributeValues(element, attrArray, [], &valuesRef) == .success,
           let values = valuesRef as? [Any], values.count == 7 {
            return BatchedWindowAttributes(
                role: values[0] as? String,
                subrole: values[1] as? String,
                title: (values[2] as? String) ?? "",
                isMinimized: (values[3] as? NSNumber)?.boolValue ?? false,
                isFullscreen: (values[4] as? NSNumber)?.boolValue ?? false,
                frame: CGRect(
                    origin: decodeAXPoint(values[5] as AnyObject),
                    size: decodeAXSize(values[6] as AnyObject)
                )
            )
        }

        let origin = (copyAXAttribute(element, kAXPositionAttribute) as AnyObject?).map(decodeAXPoint) ?? .zero
        let size = (copyAXAttribute(element, kAXSizeAttribute) as AnyObject?).map(decodeAXSize) ?? .zero
        return BatchedWindowAttributes(
            role: copyAXAttribute(element, kAXRoleAttribute),
            subrole: copyAXAttribute(element, kAXSubroleAttribute),
            title: copyAXAttribute(element, kAXTitleAttribute) ?? "",
            isMinimized: (copyAXAttribute(element, kAXMinimizedAttribute) as NSNumber?)?.boolValue ?? false,
            isFullscreen: (copyAXAttribute(element, "AXFullScreen") as NSNumber?)?.boolValue ?? false,
            frame: CGRect(origin: origin, size: size)
        )
    }

    private static func copyAXAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func decodeAXPoint(_ obj: AnyObject) -> CGPoint {
        var pt = CGPoint.zero
        if CFGetTypeID(obj) == AXValueGetTypeID() {
            let axVal = unsafeDowncast(obj, to: AXValue.self)
            if AXValueGetType(axVal) == .cgPoint { AXValueGetValue(axVal, .cgPoint, &pt) }
        }
        return pt
    }

    private static func decodeAXSize(_ obj: AnyObject) -> CGSize {
        var sz = CGSize.zero
        if CFGetTypeID(obj) == AXValueGetTypeID() {
            let axVal = unsafeDowncast(obj, to: AXValue.self)
            if AXValueGetType(axVal) == .cgSize { AXValueGetValue(axVal, .cgSize, &sz) }
        }
        return sz
    }
}
