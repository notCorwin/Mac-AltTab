import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct DiscoveredWindows {
    public let windows: [WindowInfo]
    public let axElements: [CGWindowID: AXUIElement]
    public let activeWindowID: CGWindowID?
}

/// Discovers switchable user windows across all running regular apps, minimized windows, and Spaces.
public final class WindowDiscovery {
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    public init() {}

    /// Discovers all valid switchable windows in WindowServer z-order (front-to-back fallback).
    public func discover(
        includeMinimized: Bool = true,
        includeAllSpaces: Bool = true
    ) -> DiscoveredWindows {
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != selfPID && !$0.isTerminated
        }
        let appByPID: [pid_t: NSRunningApplication] = Dictionary(
            uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) }
        )

        // 1. Read WindowServer window lists (all spaces & current active space)
        let allCGInfos = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let onScreenCGInfos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

        var onScreenIDs = Set<CGWindowID>()
        for info in onScreenCGInfos {
            if let num = info[kCGWindowNumber as String] as? UInt32 {
                onScreenIDs.insert(CGWindowID(num))
            }
        }

        struct CGRecord {
            let wid: CGWindowID
            let pid: pid_t
            let layer: Int
            let alpha: Double
            let bounds: CGRect
            let name: String
            let zOrder: Int
        }

        var cgByID: [CGWindowID: CGRecord] = [:]
        var cgRecordsInOrder: [CGRecord] = []

        for (idx, info) in allCGInfos.enumerated() {
            guard let widNum = info[kCGWindowNumber as String] as? UInt32,
                  let pidNum = info[kCGWindowOwnerPID as String] as? Int32 else {
                continue
            }
            let pid = pid_t(pidNum)
            guard appByPID[pid] != nil else { continue }

            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            let name = (info[kCGWindowName as String] as? String) ?? ""

            var bounds = CGRect.zero
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary {
                CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds)
            }

            let record = CGRecord(
                wid: CGWindowID(widNum),
                pid: pid,
                layer: layer,
                alpha: alpha,
                bounds: bounds,
                name: name,
                zOrder: idx
            )
            cgByID[record.wid] = record
            cgRecordsInOrder.append(record)
        }

        // 2. Query Accessibility windows for every regular app (gives active space + minimized + hidden + exact titles)
        var axElementsByID: [CGWindowID: AXUIElement] = [:]
        var windowByID: [CGWindowID: WindowInfo] = [:]
        var zOrderByID: [CGWindowID: Int] = [:]
        var seenAXWindowIDs = Set<CGWindowID>()

        let hasAX = AXIsProcessTrusted()
        let hasSpaceAPI = PrivateAPIs.supportsSpaceInspection
        let activeSpaces = hasSpaceAPI ? PrivateAPIs.activeSpaceIDs() : []

        if hasAX {
            for app in regularApps {
                let pid = app.processIdentifier
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.12)

                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
                guard err == .success, let axWindows = value as? [AXUIElement] else {
                    continue
                }

                for axWin in axWindows {
                    guard let wid = PrivateAPIs.windowID(for: axWin) else { continue }
                    seenAXWindowIDs.insert(wid)

                    let role = Self.stringAttribute(axWin, kAXRoleAttribute)
                    let subrole = Self.stringAttribute(axWin, kAXSubroleAttribute)
                    let axTitle = Self.stringAttribute(axWin, kAXTitleAttribute) ?? ""
                    let isMinimized = Self.boolAttribute(axWin, kAXMinimizedAttribute) ?? false
                    let isFullscreen = Self.boolAttribute(axWin, "AXFullScreen") ?? false
                    let axFrame = Self.frameAttribute(axWin)

                    let cg = cgByID[wid]
                    let layer = cg?.layer ?? 0
                    let alpha = cg?.alpha ?? 1.0
                    let bounds = (axFrame.width > 1 && axFrame.height > 1) ? axFrame : (cg?.bounds ?? .zero)
                    let winSpaces = hasSpaceAPI ? PrivateAPIs.spaceIDs(for: wid) : []
                    let onActiveSpace: Bool
                    if hasSpaceAPI && !activeSpaces.isEmpty {
                        onActiveSpace = !winSpaces.isDisjoint(with: activeSpaces)
                    } else {
                        onActiveSpace = onScreenIDs.contains(wid) || (!isMinimized && !app.isHidden && isFullscreen)
                    }

                    let candidate = WindowFilter.Candidate(
                        windowID: wid,
                        pid: pid,
                        ownerBundleID: app.bundleIdentifier,
                        isRegularApp: true,
                        layer: layer,
                        alpha: alpha,
                        bounds: bounds,
                        axRole: role,
                        axSubrole: subrole,
                        isMinimized: isMinimized,
                        isHidden: app.isHidden,
                        isOnActiveSpace: onActiveSpace
                    )

                    guard WindowFilter.shouldInclude(
                        candidate,
                        selfPID: selfPID,
                        includeMinimized: includeMinimized,
                        includeAllSpaces: includeAllSpaces
                    ) else {
                        continue
                    }

                    let title = axTitle.isEmpty ? (cg?.name ?? "") : axTitle
                    let appName = app.localizedName ?? app.bundleIdentifier ?? "App"

                    let info = WindowInfo(
                        id: wid,
                        pid: pid,
                        appName: appName,
                        bundleIdentifier: app.bundleIdentifier,
                        title: title,
                        frame: bounds,
                        isMinimized: isMinimized,
                        isHidden: app.isHidden,
                        isOnActiveSpace: onActiveSpace,
                        isFullscreen: isFullscreen
                    )

                    windowByID[wid] = info
                    axElementsByID[wid] = axWin
                    zOrderByID[wid] = cg?.zOrder ?? Int.max
                }
            }
        }

        // 3. Merge real off-Space windows from CGWindowList (not returned by AX on current Space).
        //    Crucially, filter out ordered-out / closed phantom NSWindows that belong to ZERO Spaces
        //    (e.g. cached helper/login/settings windows kept in memory by WeChat, QQ, Craft, Safari, Ghostty).
        if includeAllSpaces {
            let screenSizes = NSScreen.screens.map(\.frame.size)
            for cg in cgRecordsInOrder {
                guard windowByID[cg.wid] == nil else { continue }
                // If AX saw it on the active space and rejected it (e.g. popover/toolbar), do not re-add it.
                if seenAXWindowIDs.contains(cg.wid) { continue }
                // If AX is trusted and window is on-screen on the current space, AX should have seen it
                // unless it is a non-standard overlay/helper. Skip those to avoid clutter.
                if hasAX && onScreenIDs.contains(cg.wid) { continue }

                guard let app = appByPID[cg.pid] else { continue }
                // Require reasonable dimensions for off-space CG-only windows
                guard cg.bounds.width >= 120, cg.bounds.height >= 80 else { continue }

                var onActiveSpace = onScreenIDs.contains(cg.wid)
                if hasSpaceAPI {
                    let winSpaces = PrivateAPIs.spaceIDs(for: cg.wid)
                    // Phantom / ordered-out NSWindows belong to no macOS Space at all -> always skip!
                    guard !winSpaces.isEmpty else { continue }

                    if !activeSpaces.isEmpty {
                        onActiveSpace = !winSpaces.isDisjoint(with: activeSpaces)
                        // If AX is trusted and this window is on the current active Space yet AX did not
                        // return it, it is a hidden helper window (e.g. closed Safari sheet/pref), not a user window.
                        if hasAX && onActiveSpace {
                            continue
                        }
                    }
                } else if hasAX && cg.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Fallback when Space API is unavailable: skip untitled off-screen CG-only windows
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
                    selfPID: selfPID,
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

        let activeID = currentFocusedWindowID()

        return DiscoveredWindows(
            windows: sortedByZ,
            axElements: axElementsByID,
            activeWindowID: activeID
        )
    }

    /// Queries the currently focused window ID of the frontmost application.
    public func currentFocusedWindowID() -> CGWindowID? {
        guard AXIsProcessTrusted(),
              let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.processIdentifier != selfPID else {
            return nil
        }
        return focusedWindowID(for: frontApp.processIdentifier)
    }

    public func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.1)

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

    // MARK: - AX Attribute Helpers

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
