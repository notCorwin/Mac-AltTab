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
        let isVisible: Bool
        let isMiniaturized: Bool
        let isHidden: Bool
        let isOnActiveSpace: Bool
        let isFullscreen: Bool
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
        init(count: Int) {
            self.slots = Array(repeating: AppAXResult(), count: count)
        }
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
        guard !(window is NSPanel),
              window.windowNumber > 0,
              window.level == .normal,
              window.styleMask.contains(.titled),
              window.canBecomeMain else {
            return false
        }
        return true
    }

    /// Fast, non-blocking synchronous reconciliation using WindowServer CGWindowList + a cached
    /// AX snapshot. Performs ZERO cross-process AX IPC calls so the switcher HUD opens in ~2-4ms.
    @MainActor
    public func fastReconcile(
        cached: DiscoveredWindows?,
        includeMinimized: Bool = true,
        includeAllSpaces: Bool = true,
        mruHeadWindowID: CGWindowID? = nil
    ) -> DiscoveredWindows {
        let (selfWindows, selfActiveID) = snapshotSelfWindows()
        let apps = snapshotRegularApps(includeSelf: !selfWindows.isEmpty)
        let screenSizes = NSScreen.screens.map(\.frame.size)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return performFastReconcile(
            cached: cached,
            apps: apps,
            selfWindows: selfWindows,
            selfActiveWindowID: selfActiveID,
            screenSizes: screenSizes,
            frontPID: frontPID,
            includeMinimized: includeMinimized,
            includeAllSpaces: includeAllSpaces,
            mruHeadWindowID: mruHeadWindowID
        )
    }

    /// Off-main-thread variant of `fastReconcile`, used for speculative pre-reconciliation
    /// on trigger-modifier keydown so Cmd+Tab itself can reuse a fresh snapshot in <0.1ms.
    @MainActor
    public func fastReconcileAsync(
        cached: DiscoveredWindows?,
        includeMinimized: Bool = true,
        includeAllSpaces: Bool = true,
        mruHeadWindowID: CGWindowID? = nil
    ) async -> DiscoveredWindows {
        let (selfWindows, selfActiveID) = snapshotSelfWindows()
        let apps = snapshotRegularApps(includeSelf: !selfWindows.isEmpty)
        let screenSizes = NSScreen.screens.map(\.frame.size)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return await Task.detached(priority: .userInitiated) { [self] in
            self.performFastReconcile(
                cached: cached,
                apps: apps,
                selfWindows: selfWindows,
                selfActiveWindowID: selfActiveID,
                screenSizes: screenSizes,
                frontPID: frontPID,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces,
                mruHeadWindowID: mruHeadWindowID
            )
        }.value
    }

    /// Runs full CG + parallel batched AX discovery completely off the main thread.
    @MainActor
    public func discoverAsync(
        includeMinimized: Bool = true,
        includeAllSpaces: Bool = true
    ) async -> DiscoveredWindows {
        let (selfWindows, selfActiveID) = snapshotSelfWindows()
        let apps = snapshotRegularApps(includeSelf: !selfWindows.isEmpty)
        let screenSizes = NSScreen.screens.map(\.frame.size)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        return await Task.detached(priority: .userInitiated) { [self] in
            self.performFullDiscover(
                apps: apps,
                selfWindows: selfWindows,
                selfActiveWindowID: selfActiveID,
                screenSizes: screenSizes,
                frontPID: frontPID,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            )
        }.value
    }

    /// Discovers all valid switchable windows in WindowServer z-order (front-to-back fallback).
    @MainActor
    public func discover(
        includeMinimized: Bool = true,
        includeAllSpaces: Bool = true
    ) -> DiscoveredWindows {
        let (selfWindows, selfActiveID) = snapshotSelfWindows()
        let apps = snapshotRegularApps(includeSelf: !selfWindows.isEmpty)
        let screenSizes = NSScreen.screens.map(\.frame.size)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return performFullDiscover(
            apps: apps,
            selfWindows: selfWindows,
            selfActiveWindowID: selfActiveID,
            screenSizes: screenSizes,
            frontPID: frontPID,
            includeMinimized: includeMinimized,
            includeAllSpaces: includeAllSpaces
        )
    }

    /// Queries the currently focused window ID of the frontmost application.
    public func currentFocusedWindowID() -> CGWindowID? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        if frontApp.processIdentifier == selfPID {
            if Thread.isMainThread {
                return MainActor.assumeIsolated { self.snapshotSelfWindows().activeWindowID }
            }
            return nil
        }
        guard AXIsProcessTrusted() else { return nil }
        return focusedWindowID(for: frontApp.processIdentifier)
    }

    public func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        guard pid != selfPID else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.06)

        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedRef,
           CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let axWin = unsafeDowncast(focusedRef, to: AXUIElement.self)
            if let wid = PrivateAPIs.windowID(for: axWin) {
                return wid
            }
        }

        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let mainRef,
           CFGetTypeID(mainRef) == AXUIElementGetTypeID() {
            let axWin = unsafeDowncast(mainRef, to: AXUIElement.self)
            if let wid = PrivateAPIs.windowID(for: axWin) {
                return wid
            }
        }

        return nil
    }

    // MARK: - Core Implementations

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
        let hasSpaceAPI = PrivateAPIs.supportsSpaceInspection
        let spaceMembership: PrivateAPIs.SpaceWindowMembership? = (hasSpaceAPI && isHidden && isRegular)
            ? PrivateAPIs.spaceWindowMembership()
            : nil

        var snapshots: [SelfWindowSnapshot] = []
        var activeID: CGWindowID?

        for win in app.windows {
            guard Self.isSwitchableSelfWindow(win) else { continue }
            let wid = CGWindowID(win.windowNumber)

            // Exclude closed windows that remain resident in memory (isReleasedWhenClosed == false).
            // When the app itself is hidden via Cmd+H, open windows temporarily report isVisible == false
            // while remaining attached to their Space and keeping activationPolicy == .regular.
            if !win.isVisible && !win.isMiniaturized {
                guard isHidden && isRegular else { continue }
                if let spaceMembership, !spaceMembership.belongsToAnySpace(wid) {
                    continue
                }
            }

            let nsFrame = win.frame
            let cgFrame = primaryHeight > 0
                ? CGRect(
                    x: nsFrame.origin.x,
                    y: primaryHeight - nsFrame.maxY,
                    width: nsFrame.width,
                    height: nsFrame.height
                )
                : nsFrame

            snapshots.append(SelfWindowSnapshot(
                wid: wid,
                appName: appName,
                bundleIdentifier: bundleID,
                title: win.title,
                frame: cgFrame,
                isVisible: win.isVisible,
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
            let isSelf = app.processIdentifier == selfPID
            guard !app.isTerminated else { return nil }
            if isSelf {
                guard includeSelf || app.activationPolicy == .regular else { return nil }
            } else {
                guard app.activationPolicy == .regular else { return nil }
            }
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

    /// Detects whether a window's WindowServer `CGWindowBounds` represents a shrunken 3D-tilted
    /// macOS Stage Manager sidebar strip miniature rather than an on-stage window.
    public static func isStageManagerStripBounds(
        _ cgBounds: CGRect,
        logicalSize: CGSize?,
        stripRects: [CGRect]
    ) -> Bool {
        guard !stripRects.isEmpty, cgBounds.width > 1, cgBounds.height > 1 else {
            return false
        }
        // 1. Exact twin match against a live WindowManager Stage Manager strip item (visible or auto-hidden).
        for strip in stripRects {
            if abs(cgBounds.minX - strip.minX) <= 4
                && abs(cgBounds.minY - strip.minY) <= 4
                && abs(cgBounds.width - strip.width) <= 4
                && abs(cgBounds.height - strip.height) <= 4 {
                return true
            }
        }
        // 2. Stacked secondary window inside a Stage Manager strip group (shrunken far below logical AX size).
        if let logicalSize, logicalSize.width >= 100, logicalSize.height >= 80 {
            if cgBounds.width < logicalSize.width * 0.55 || cgBounds.height < logicalSize.height * 0.55 {
                return true
            }
        }
        return false
    }

    private func readCGWindowList(
        appByPID: [pid_t: AppSnapshot]
    ) -> (cgByID: [CGWindowID: CGRecord], cgRecordsInOrder: [CGRecord], onScreenIDs: Set<CGWindowID>, stageManagerStripRects: [CGRect]) {
        guard let rawArray = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) else {
            return ([:], [], [], [])
        }

        let count = CFArrayGetCount(rawArray)
        var cgByID: [CGWindowID: CGRecord] = [:]
        cgByID.reserveCapacity(min(count, 128))
        var cgRecordsInOrder: [CGRecord] = []
        cgRecordsInOrder.reserveCapacity(min(count, 128))
        var onScreenIDs = Set<CGWindowID>(minimumCapacity: 64)
        var stageManagerStripRects: [CGRect] = []

        let keyOwnerPID = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let keyOwnerName = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
        let keyNumber = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
        let keyLayer = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
        let keyAlpha = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
        let keyName = Unmanaged.passUnretained(kCGWindowName).toOpaque()
        let keyBounds = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let keyIsOnscreen = Unmanaged.passUnretained(kCGWindowIsOnscreen).toOpaque()

        for idx in 0..<count {
            guard let itemPtr = CFArrayGetValueAtIndex(rawArray, idx) else { continue }
            let dict = Unmanaged<CFDictionary>.fromOpaque(itemPtr).takeUnretainedValue()

            // Fast reject non-regular app windows BEFORE reading other attributes,
            // while still capturing live Stage Manager strip item rects owned by WindowManager.
            guard let pidPtr = CFDictionaryGetValue(dict, keyOwnerPID) else { continue }
            var pidVal: Int32 = 0
            let pidNum = Unmanaged<CFNumber>.fromOpaque(pidPtr).takeUnretainedValue()
            guard CFNumberGetValue(pidNum, .sInt32Type, &pidVal) else { continue }
            let pid = pid_t(pidVal)
            if appByPID[pid] == nil {
                if let onScreenPtr = CFDictionaryGetValue(dict, keyIsOnscreen),
                   CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(onScreenPtr).takeUnretainedValue()),
                   let layerPtr = CFDictionaryGetValue(dict, keyLayer) {
                    var layerVal: Int32 = -1
                    let layerNum = Unmanaged<CFNumber>.fromOpaque(layerPtr).takeUnretainedValue()
                    if CFNumberGetValue(layerNum, .sInt32Type, &layerVal),
                       layerVal == 0,
                       let ownerNamePtr = CFDictionaryGetValue(dict, keyOwnerName),
                       (Unmanaged<CFString>.fromOpaque(ownerNamePtr).takeUnretainedValue() as String) == "WindowManager",
                       let boundsPtr = CFDictionaryGetValue(dict, keyBounds) {
                        var stripBounds = CGRect.zero
                        let boundsDict = Unmanaged<CFDictionary>.fromOpaque(boundsPtr).takeUnretainedValue()
                        if CGRectMakeWithDictionaryRepresentation(boundsDict, &stripBounds),
                           stripBounds.width > 10, stripBounds.height > 10,
                           stripBounds.width <= 400, stripBounds.height <= 400 {
                            stageManagerStripRects.append(stripBounds)
                        }
                    }
                }
                continue
            }

            guard let widPtr = CFDictionaryGetValue(dict, keyNumber) else { continue }
            var widVal: Int64 = 0
            let widNum = Unmanaged<CFNumber>.fromOpaque(widPtr).takeUnretainedValue()
            guard CFNumberGetValue(widNum, .sInt64Type, &widVal), widVal > 0 else { continue }
            let wid = CGWindowID(widVal)

            if let onScreenPtr = CFDictionaryGetValue(dict, keyIsOnscreen) {
                let onScreenBool = Unmanaged<CFBoolean>.fromOpaque(onScreenPtr).takeUnretainedValue()
                if CFBooleanGetValue(onScreenBool) {
                    onScreenIDs.insert(wid)
                }
            }

            var layer: Int = -1
            if let layerPtr = CFDictionaryGetValue(dict, keyLayer) {
                var layerVal: Int32 = -1
                let layerNum = Unmanaged<CFNumber>.fromOpaque(layerPtr).takeUnretainedValue()
                if CFNumberGetValue(layerNum, .sInt32Type, &layerVal) {
                    layer = Int(layerVal)
                }
            }

            var alpha: Double = 1.0
            if let alphaPtr = CFDictionaryGetValue(dict, keyAlpha) {
                let alphaNum = Unmanaged<CFNumber>.fromOpaque(alphaPtr).takeUnretainedValue()
                _ = CFNumberGetValue(alphaNum, .doubleType, &alpha)
            }

            let name: String
            if let namePtr = CFDictionaryGetValue(dict, keyName) {
                name = Unmanaged<CFString>.fromOpaque(namePtr).takeUnretainedValue() as String
            } else {
                name = ""
            }

            var bounds = CGRect.zero
            if let boundsPtr = CFDictionaryGetValue(dict, keyBounds) {
                let boundsDict = Unmanaged<CFDictionary>.fromOpaque(boundsPtr).takeUnretainedValue()
                CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds)
            }

            let record = CGRecord(
                wid: wid,
                pid: pid,
                layer: layer,
                alpha: alpha,
                bounds: bounds,
                name: name,
                zOrder: idx
            )
            cgByID[wid] = record
            cgRecordsInOrder.append(record)
        }

        return (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects)
    }

    private func mergeSelfWindows(
        _ selfWindows: [SelfWindowSnapshot],
        cgByID: [CGWindowID: CGRecord],
        onScreenIDs: Set<CGWindowID>,
        stageManagerStripRects: [CGRect],
        screenSizes: [CGSize],
        spaceMembership: PrivateAPIs.SpaceWindowMembership?,
        includeMinimized: Bool,
        includeAllSpaces: Bool,
        windowByID: inout [CGWindowID: WindowInfo],
        zOrderByID: inout [CGWindowID: Int],
        stageManagerOffStageIDs: inout Set<CGWindowID>
    ) {
        for selfWin in selfWindows {
            let cg = cgByID[selfWin.wid]
            let isOnScreen = onScreenIDs.contains(selfWin.wid)
            let isMinimized = selfWin.isMiniaturized && !isOnScreen
            if isMinimized && !includeMinimized {
                continue
            }

            let onActiveSpace: Bool
            if isOnScreen {
                onActiveSpace = true
            } else if let spaceMembership, !spaceMembership.activeSpaceIDs.isEmpty {
                onActiveSpace = spaceMembership.isOnActiveSpace(selfWin.wid)
            } else {
                onActiveSpace = selfWin.isOnActiveSpace
            }

            let isStageManagerStrip: Bool
            if let cg, isOnScreen {
                isStageManagerStrip = Self.isStageManagerStripBounds(
                    cg.bounds,
                    logicalSize: selfWin.frame.size,
                    stripRects: stageManagerStripRects
                )
            } else {
                isStageManagerStrip = false
            }

            let bounds: CGRect
            if !isStageManagerStrip, let cg, cg.bounds.width > 1, cg.bounds.height > 1 {
                bounds = cg.bounds
            } else {
                bounds = selfWin.frame
            }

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
                isOnActiveSpace: onActiveSpace
            )

            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            ) else {
                continue
            }

            if isStageManagerStrip {
                stageManagerOffStageIDs.insert(selfWin.wid)
            }

            let title = selfWin.title.isEmpty ? (cg?.name ?? "") : selfWin.title
            let isFullscreen = selfWin.isFullscreen || screenSizes.contains { size in
                abs(bounds.width - size.width) < 4 && abs(bounds.height - size.height) < 4
            }

            windowByID[selfWin.wid] = WindowInfo(
                id: selfWin.wid,
                pid: selfPID,
                appName: selfWin.appName,
                bundleIdentifier: selfWin.bundleIdentifier,
                title: title,
                frame: bounds,
                isMinimized: isMinimized,
                isHidden: selfWin.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: isFullscreen
            )
            zOrderByID[selfWin.wid] = cg?.zOrder ?? Int.max
        }
    }

    private func performFastReconcile(
        cached: DiscoveredWindows?,
        apps: [AppSnapshot],
        selfWindows: [SelfWindowSnapshot],
        selfActiveWindowID: CGWindowID?,
        screenSizes: [CGSize],
        frontPID: pid_t?,
        includeMinimized: Bool,
        includeAllSpaces: Bool,
        mruHeadWindowID: CGWindowID?
    ) -> DiscoveredWindows {
        let appByPID: [pid_t: AppSnapshot] = Dictionary(uniqueKeysWithValues: apps.map { ($0.pid, $0) })
        let (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects) = readCGWindowList(appByPID: appByPID)

        let hasSpaceAPI = PrivateAPIs.supportsSpaceInspection
        let spaceMembership: PrivateAPIs.SpaceWindowMembership? = hasSpaceAPI
            ? PrivateAPIs.spaceWindowMembership()
            : nil
        let rejectedIDs = cached?.rejectedWindowIDs ?? []

        var windowByID: [CGWindowID: WindowInfo] = [:]
        var axElementsByID: [CGWindowID: AXUIElement] = [:]
        var zOrderByID: [CGWindowID: Int] = [:]
        var stageManagerOffStageIDs = Set<CGWindowID>()

        // 0. Always merge authoritative in-process AppKit windows (zero AX IPC)
        mergeSelfWindows(
            selfWindows,
            cgByID: cgByID,
            onScreenIDs: onScreenIDs,
            stageManagerStripRects: stageManagerStripRects,
            screenSizes: screenSizes,
            spaceMembership: spaceMembership,
            includeMinimized: includeMinimized,
            includeAllSpaces: includeAllSpaces,
            windowByID: &windowByID,
            zOrderByID: &zOrderByID,
            stageManagerOffStageIDs: &stageManagerOffStageIDs
        )

        // 1. Reconcile cached external windows against live CGWindowList & Space membership
        if let cached {
            for oldWin in cached.windows {
                guard oldWin.pid != selfPID else { continue }
                guard let app = appByPID[oldWin.pid] else { continue }
                guard let cg = cgByID[oldWin.id] else { continue }

                let isOnScreen = onScreenIDs.contains(oldWin.id)
                let isMinimized = oldWin.isMinimized && !isOnScreen
                if isMinimized && !includeMinimized {
                    continue
                }

                let onActiveSpace: Bool
                if isOnScreen {
                    // On-screen windows are guaranteed to belong to an active Space; skip SkyLight IPC.
                    onActiveSpace = true
                } else if let spaceMembership {
                    let inAnySpace = spaceMembership.belongsToAnySpace(oldWin.id)
                    if !isMinimized && !app.isHidden && !inAnySpace {
                        // Window was ordered out / closed since last AX snapshot
                        continue
                    }
                    if !spaceMembership.activeSpaceIDs.isEmpty {
                        onActiveSpace = spaceMembership.isOnActiveSpace(oldWin.id)
                    } else {
                        onActiveSpace = !isMinimized && !app.isHidden && oldWin.isFullscreen
                    }
                } else {
                    onActiveSpace = !isMinimized && !app.isHidden && oldWin.isFullscreen
                }

                if !includeAllSpaces && !onActiveSpace && !isMinimized && !app.isHidden {
                    continue
                }

                let isStageManagerStrip = isOnScreen && Self.isStageManagerStripBounds(
                    cg.bounds,
                    logicalSize: oldWin.frame.size,
                    stripRects: stageManagerStripRects
                )
                if isStageManagerStrip {
                    stageManagerOffStageIDs.insert(oldWin.id)
                }

                // Preserve the true unshrunken logical frame when a window is parked in the Stage Manager strip.
                let bounds = (!isStageManagerStrip && cg.bounds.width > 1 && cg.bounds.height > 1)
                    ? cg.bounds
                    : oldWin.frame
                let title = !cg.name.isEmpty ? cg.name : oldWin.title
                let isFullscreen = oldWin.isFullscreen || screenSizes.contains { size in
                    abs(bounds.width - size.width) < 4 && abs(bounds.height - size.height) < 4
                }

                windowByID[oldWin.id] = WindowInfo(
                    id: oldWin.id,
                    pid: oldWin.pid,
                    appName: app.localizedName ?? oldWin.appName,
                    bundleIdentifier: app.bundleIdentifier ?? oldWin.bundleIdentifier,
                    title: title,
                    frame: bounds,
                    isMinimized: isMinimized,
                    isHidden: app.isHidden,
                    isOnActiveSpace: onActiveSpace,
                    isFullscreen: isFullscreen
                )
                if let axEl = cached.axElements[oldWin.id] {
                    axElementsByID[oldWin.id] = axEl
                }
                zOrderByID[oldWin.id] = cg.zOrder
            }
        }

        // 2. Pick up any newly opened standard external windows from live CGWindowList
        for cg in cgRecordsInOrder {
            guard cg.pid != selfPID else { continue }
            guard windowByID[cg.wid] == nil else { continue }
            guard !rejectedIDs.contains(cg.wid) else { continue }
            guard let app = appByPID[cg.pid] else { continue }
            guard cg.bounds.width >= 120, cg.bounds.height >= 80 else { continue }

            let isOnScreen = onScreenIDs.contains(cg.wid)
            var onActiveSpace = isOnScreen
            if !isOnScreen {
                if let spaceMembership {
                    guard spaceMembership.belongsToAnySpace(cg.wid) else { continue }
                    if !spaceMembership.activeSpaceIDs.isEmpty {
                        onActiveSpace = spaceMembership.isOnActiveSpace(cg.wid)
                    }
                } else if cg.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
            }

            // If we already have a cached AX snapshot and this window is not on-screen on the active
            // space without a title, let the async AX refresh decide whether it's a real user window.
            if cached != nil && onActiveSpace && !isOnScreen && cg.name.isEmpty {
                continue
            }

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
                isOnActiveSpace: onActiveSpace
            )

            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            ) else {
                continue
            }

            let isStageManagerStrip = isOnScreen && Self.isStageManagerStripBounds(
                cg.bounds,
                logicalSize: nil,
                stripRects: stageManagerStripRects
            )
            if isStageManagerStrip {
                stageManagerOffStageIDs.insert(cg.wid)
            }

            let isFullscreen = screenSizes.contains { size in
                abs(cg.bounds.width - size.width) < 4 && abs(cg.bounds.height - size.height) < 4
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

        let sortedByZ = windowByID.values.sorted { lhs, rhs in
            let lz = zOrderByID[lhs.id] ?? Int.max
            let rz = zOrderByID[rhs.id] ?? Int.max
            if lz != rz { return lz < rz }
            return lhs.id < rhs.id
        }

        // Determine activeWindowID without any AX IPC:
        // For our own process, use the in-process AppKit key/main window snapshot;
        // for external apps, trust MRU head if it belongs to the frontmost app, otherwise use z-order.
        let activeID: CGWindowID?
        if let frontPID {
            if frontPID == selfPID {
                if let selfActiveID = selfActiveWindowID, windowByID[selfActiveID] != nil {
                    activeID = selfActiveID
                } else {
                    activeID = sortedByZ.first(where: { $0.pid == selfPID && onScreenIDs.contains($0.id) })?.id
                        ?? sortedByZ.first(where: { $0.pid == selfPID })?.id
                }
            } else if let headID = mruHeadWindowID,
                      let headWin = windowByID[headID],
                      headWin.pid == frontPID,
                      !headWin.isMinimized {
                activeID = headID
            } else {
                activeID = sortedByZ.first(where: { $0.pid == frontPID && onScreenIDs.contains($0.id) })?.id
                    ?? sortedByZ.first(where: { $0.pid == frontPID })?.id
            }
        } else {
            activeID = nil
        }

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
        apps: [AppSnapshot],
        selfWindows: [SelfWindowSnapshot],
        selfActiveWindowID: CGWindowID?,
        screenSizes: [CGSize],
        frontPID: pid_t?,
        includeMinimized: Bool,
        includeAllSpaces: Bool
    ) -> DiscoveredWindows {
        let appByPID: [pid_t: AppSnapshot] = Dictionary(uniqueKeysWithValues: apps.map { ($0.pid, $0) })
        let (cgByID, cgRecordsInOrder, onScreenIDs, stageManagerStripRects) = readCGWindowList(appByPID: appByPID)

        let hasAX = AXIsProcessTrusted()
        let hasSpaceAPI = PrivateAPIs.supportsSpaceInspection
        let spaceMembership: PrivateAPIs.SpaceWindowMembership? = hasSpaceAPI
            ? PrivateAPIs.spaceWindowMembership()
            : nil

        var axElementsByID: [CGWindowID: AXUIElement] = [:]
        var windowByID: [CGWindowID: WindowInfo] = [:]
        var zOrderByID: [CGWindowID: Int] = [:]
        var seenAXWindowIDs = Set<CGWindowID>()
        var rejectedWindowIDs = Set<CGWindowID>()
        var stageManagerOffStageIDs = Set<CGWindowID>()

        // 1. Merge authoritative in-process AppKit windows (never perform self-AX IPC)
        mergeSelfWindows(
            selfWindows,
            cgByID: cgByID,
            onScreenIDs: onScreenIDs,
            stageManagerStripRects: stageManagerStripRects,
            screenSizes: screenSizes,
            spaceMembership: spaceMembership,
            includeMinimized: includeMinimized,
            includeAllSpaces: includeAllSpaces,
            windowByID: &windowByID,
            zOrderByID: &zOrderByID,
            stageManagerOffStageIDs: &stageManagerOffStageIDs
        )

        // 2. Query Accessibility windows for all external regular apps in parallel using batched attribute reads
        let externalApps = apps.filter { $0.pid != selfPID }
        if hasAX && !externalApps.isEmpty {
            let results = ConcurrentResults(count: externalApps.count)

            DispatchQueue.concurrentPerform(iterations: externalApps.count) { idx in
                let app = externalApps[idx]
                results.slots[idx] = Self.queryAXWindows(
                    for: app,
                    cgByID: cgByID,
                    onScreenIDs: onScreenIDs,
                    stageManagerStripRects: stageManagerStripRects,
                    spaceMembership: spaceMembership,
                    includeMinimized: includeMinimized,
                    includeAllSpaces: includeAllSpaces
                )
            }

            for res in results.slots {
                seenAXWindowIDs.formUnion(res.seenIDs)
                rejectedWindowIDs.formUnion(res.rejectedIDs)
                stageManagerOffStageIDs.formUnion(res.stageManagerOffStageIDs)
                for win in res.windows {
                    windowByID[win.id] = win
                }
                for (wid, axEl) in res.axElements {
                    axElementsByID[wid] = axEl
                }
                for (wid, z) in res.zOrders {
                    zOrderByID[wid] = z
                }
            }
        }

        // 3. Merge real off-Space external windows from CGWindowList (not returned by AX on current Space).
        //    Crucially, filter out ordered-out / closed phantom NSWindows that belong to ZERO Spaces.
        if includeAllSpaces {
            for cg in cgRecordsInOrder {
                guard cg.pid != selfPID else { continue }
                guard windowByID[cg.wid] == nil else { continue }
                if seenAXWindowIDs.contains(cg.wid) { continue }
                if hasAX && onScreenIDs.contains(cg.wid) {
                    rejectedWindowIDs.insert(cg.wid)
                    continue
                }

                guard let app = appByPID[cg.pid] else { continue }
                guard cg.bounds.width >= 120, cg.bounds.height >= 80 else { continue }

                var onActiveSpace = onScreenIDs.contains(cg.wid)
                if let spaceMembership {
                    guard spaceMembership.belongsToAnySpace(cg.wid) else { continue }

                    if !spaceMembership.activeSpaceIDs.isEmpty {
                        onActiveSpace = spaceMembership.isOnActiveSpace(cg.wid)
                        if hasAX && onActiveSpace {
                            rejectedWindowIDs.insert(cg.wid)
                            continue
                        }
                    }
                } else if hasAX && cg.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }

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
                    isOnActiveSpace: onActiveSpace
                )

                guard WindowFilter.shouldInclude(
                    candidate,
                    includeMinimized: includeMinimized,
                    includeAllSpaces: includeAllSpaces
                ) else {
                    continue
                }

                let isFullscreen = screenSizes.contains { size in
                    abs(cg.bounds.width - size.width) < 4 && abs(cg.bounds.height - size.height) < 4
                }

                let appName = app.localizedName ?? app.bundleIdentifier ?? "App"
                let info = WindowInfo(
                    id: cg.wid,
                    pid: cg.pid,
                    appName: appName,
                    bundleIdentifier: app.bundleIdentifier,
                    title: cg.name,
                    frame: cg.bounds,
                    isMinimized: false,
                    isHidden: app.isHidden,
                    isOnActiveSpace: onActiveSpace,
                    isFullscreen: isFullscreen
                )

                if onScreenIDs.contains(cg.wid)
                    && Self.isStageManagerStripBounds(cg.bounds, logicalSize: nil, stripRects: stageManagerStripRects) {
                    stageManagerOffStageIDs.insert(cg.wid)
                }

                windowByID[cg.wid] = info
                zOrderByID[cg.wid] = cg.zOrder
            }
        }

        let sortedByZ = windowByID.values.sorted { lhs, rhs in
            let lz = zOrderByID[lhs.id] ?? Int.max
            let rz = zOrderByID[rhs.id] ?? Int.max
            if lz != rz { return lz < rz }
            return lhs.id < rhs.id
        }

        let activeID: CGWindowID? = {
            guard let frontPID else { return nil }
            if frontPID == selfPID {
                if let selfActiveID = selfActiveWindowID, windowByID[selfActiveID] != nil {
                    return selfActiveID
                }
                return sortedByZ.first(where: { $0.pid == selfPID && onScreenIDs.contains($0.id) })?.id
                    ?? sortedByZ.first(where: { $0.pid == selfPID })?.id
            }
            guard hasAX else { return nil }
            return focusedWindowID(for: frontPID)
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
        includeAllSpaces: Bool
    ) -> AppAXResult {
        var result = AppAXResult()
        let pid = app.pid
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.06)

        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let axWindows = value as? [AXUIElement] else {
            return result
        }

        let attrArray = Self.batchedWindowAttributes as CFArray
        for axWin in axWindows {
            guard let wid = PrivateAPIs.windowID(for: axWin) else { continue }
            result.seenIDs.insert(wid)

            AXUIElementSetMessagingTimeout(axWin, 0.06)
            let attrs = readBatchedAttributes(axWin, attrArray: attrArray)

            let cg = cgByID[wid]
            let layer = cg?.layer ?? 0
            let alpha = cg?.alpha ?? 1.0
            let bounds = (attrs.frame.width > 1 && attrs.frame.height > 1) ? attrs.frame : (cg?.bounds ?? .zero)
            if let cg,
               onScreenIDs.contains(wid),
               Self.isStageManagerStripBounds(
                   cg.bounds,
                   logicalSize: (attrs.frame.width > 1 && attrs.frame.height > 1) ? attrs.frame.size : nil,
                   stripRects: stageManagerStripRects
               ) {
                result.stageManagerOffStageIDs.insert(wid)
            }
            let onActiveSpace: Bool
            if let spaceMembership, !spaceMembership.activeSpaceIDs.isEmpty {
                onActiveSpace = spaceMembership.isOnActiveSpace(wid)
            } else {
                onActiveSpace = onScreenIDs.contains(wid) || (!attrs.isMinimized && !app.isHidden && attrs.isFullscreen)
            }

            let candidate = WindowFilter.Candidate(
                windowID: wid,
                pid: pid,
                ownerBundleID: app.bundleIdentifier,
                isRegularApp: true,
                layer: layer,
                alpha: alpha,
                bounds: bounds,
                axRole: attrs.role,
                axSubrole: attrs.subrole,
                isMinimized: attrs.isMinimized,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace
            )

            guard WindowFilter.shouldInclude(
                candidate,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            ) else {
                result.rejectedIDs.insert(wid)
                continue
            }

            let title = attrs.title.isEmpty ? (cg?.name ?? "") : attrs.title
            let appName = app.localizedName ?? app.bundleIdentifier ?? "App"

            let info = WindowInfo(
                id: wid,
                pid: pid,
                appName: appName,
                bundleIdentifier: app.bundleIdentifier,
                title: title,
                frame: bounds,
                isMinimized: attrs.isMinimized,
                isHidden: app.isHidden,
                isOnActiveSpace: onActiveSpace,
                isFullscreen: attrs.isFullscreen
            )

            result.windows.append(info)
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

    private static func readBatchedAttributes(
        _ element: AXUIElement,
        attrArray: CFArray
    ) -> BatchedWindowAttributes {
        var valuesRef: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attrArray, [], &valuesRef)

        if status == .success, let values = valuesRef as? [Any], values.count == 7 {
            let role = values[0] as? String
            let subrole = values[1] as? String
            let title = (values[2] as? String) ?? ""
            let isMinimized = (values[3] as? NSNumber)?.boolValue ?? false
            let isFullscreen = (values[4] as? NSNumber)?.boolValue ?? false

            var origin = CGPoint.zero
            let posObj = values[5] as AnyObject
            if CFGetTypeID(posObj) == AXValueGetTypeID() {
                let axVal = unsafeDowncast(posObj, to: AXValue.self)
                if AXValueGetType(axVal) == .cgPoint {
                    AXValueGetValue(axVal, .cgPoint, &origin)
                }
            }

            var size = CGSize.zero
            let sizeObj = values[6] as AnyObject
            if CFGetTypeID(sizeObj) == AXValueGetTypeID() {
                let axVal = unsafeDowncast(sizeObj, to: AXValue.self)
                if AXValueGetType(axVal) == .cgSize {
                    AXValueGetValue(axVal, .cgSize, &size)
                }
            }

            return BatchedWindowAttributes(
                role: role,
                subrole: subrole,
                title: title,
                isMinimized: isMinimized,
                isFullscreen: isFullscreen,
                frame: CGRect(origin: origin, size: size)
            )
        }

        // Fallback to single attribute reads if batched call failed
        return BatchedWindowAttributes(
            role: stringAttribute(element, kAXRoleAttribute),
            subrole: stringAttribute(element, kAXSubroleAttribute),
            title: stringAttribute(element, kAXTitleAttribute) ?? "",
            isMinimized: boolAttribute(element, kAXMinimizedAttribute) ?? false,
            isFullscreen: boolAttribute(element, "AXFullScreen") ?? false,
            frame: frameAttribute(element)
        )
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func frameAttribute(_ element: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var origin = CGPoint.zero
        var size = CGSize.zero

        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
           let posRef,
           CFGetTypeID(posRef) == AXValueGetTypeID() {
            AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &origin)
        }

        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sizeRef,
           CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size)
        }

        return CGRect(origin: origin, size: size)
    }
}
