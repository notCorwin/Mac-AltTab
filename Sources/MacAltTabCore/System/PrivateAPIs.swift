import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation
import os

/// Safe dynamic wrappers around macOS private/semi-private WindowServer & Accessibility functions
/// used to map AXUIElement <-> CGWindowID, batch-query Spaces, batch-capture window surfaces,
/// subscribe to WindowServer notifications, and focus individual windows cleanly across Spaces.
public enum PrivateAPIs {
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias AXUIElementCreateWithRemoteTokenFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SLPSSetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSCopySpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias SLSCopyWindowsWithOptionsAndTagsFn = @convention(c) (
        Int32,
        Int32,
        CFArray,
        UInt32,
        UnsafeMutablePointer<UInt64>,
        UnsafeMutablePointer<UInt64>
    ) -> Unmanaged<CFArray>?
    private typealias CGSHWCaptureWindowListFn = @convention(c) (
        Int32,
        UnsafeMutablePointer<CGWindowID>,
        UInt32,
        UInt32
    ) -> Unmanaged<CFArray>?
    private typealias CGWindowListCreateImageFn = @convention(c) (
        CGRect,
        UInt32,
        CGWindowID,
        UInt32
    ) -> CGImage?
    fileprivate typealias SLSNotifyCallback = @convention(c) (
        UInt32,
        UnsafeMutableRawPointer?,
        Int,
        UnsafeMutableRawPointer?,
        Int32
    ) -> Void
    fileprivate typealias SLSRegisterConnectionNotifyProcFn = @convention(c) (
        Int32,
        SLSNotifyCallback,
        UInt32,
        UnsafeMutableRawPointer?
    ) -> CGError
    fileprivate typealias SLSRemoveConnectionNotifyProcFn = @convention(c) (
        Int32,
        SLSNotifyCallback,
        UInt32,
        UnsafeMutableRawPointer?
    ) -> CGError

    nonisolated(unsafe) private static let appServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
    }()

    nonisolated(unsafe) private static let coreGraphicsHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    }()

    nonisolated(unsafe) private static let skyLightHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    }()

    private static let _axGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(appServicesHandle ?? dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static let _axCreateWithRemoteToken: AXUIElementCreateWithRemoteTokenFn? = {
        guard let sym = dlsym(appServicesHandle ?? dlopen(nil, RTLD_LAZY), "_AXUIElementCreateWithRemoteToken") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementCreateWithRemoteTokenFn.self)
    }()

    private static let _getProcessForPID: GetProcessForPIDFn? = {
        guard let sym = dlsym(appServicesHandle ?? dlopen(nil, RTLD_LAZY), "GetProcessForPID") else {
            return nil
        }
        return unsafeBitCast(sym, to: GetProcessForPIDFn.self)
    }()

    private static let _slpsSetFrontProcessWithOptions: SLPSSetFrontProcessWithOptionsFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "_SLPSSetFrontProcessWithOptions") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLPSSetFrontProcessWithOptionsFn.self)
    }()

    private static let _slpsPostEventRecordTo: SLPSPostEventRecordToFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "SLPSPostEventRecordTo") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLPSPostEventRecordToFn.self)
    }()

    private static let _cgsMainConnectionID: CGSMainConnectionIDFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "CGSMainConnectionID") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSMainConnectionIDFn.self)
    }()

    private static let _cgsCopySpacesForWindows: CGSCopySpacesForWindowsFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "CGSCopySpacesForWindows") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSCopySpacesForWindowsFn.self)
    }()

    private static let _cgsCopyManagedDisplaySpaces: CGSCopyManagedDisplaySpacesFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "CGSCopyManagedDisplaySpaces") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSCopyManagedDisplaySpacesFn.self)
    }()

    private static let _slsCopyWindowsWithOptionsAndTags: SLSCopyWindowsWithOptionsAndTagsFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "SLSCopyWindowsWithOptionsAndTags")
                ?? dlsym(handle, "CGSCopyWindowsWithOptionsAndTags") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLSCopyWindowsWithOptionsAndTagsFn.self)
    }()

    private static let _cgsHWCaptureWindowList: CGSHWCaptureWindowListFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "CGSHWCaptureWindowList") ?? dlsym(handle, "SLSHWCaptureWindowList") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSHWCaptureWindowListFn.self)
    }()

    private static let _cgWindowListCreateImage: CGWindowListCreateImageFn? = {
        guard let handle = coreGraphicsHandle,
              let sym = dlsym(handle, "CGWindowListCreateImage") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGWindowListCreateImageFn.self)
    }()

    private static let _slsRegisterConnectionNotifyProc: SLSRegisterConnectionNotifyProcFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "SLSRegisterConnectionNotifyProc")
                ?? dlsym(handle, "CGSRegisterNotifyProc") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLSRegisterConnectionNotifyProcFn.self)
    }()

    private static let _slsRemoveConnectionNotifyProc: SLSRemoveConnectionNotifyProcFn? = {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "SLSRemoveConnectionNotifyProc")
                ?? dlsym(handle, "CGSRemoveNotifyProc") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLSRemoveConnectionNotifyProcFn.self)
    }()

    /// Result of a fast WindowServer single-window capture.
    public enum FastCaptureResult: @unchecked Sendable {
        case captured(CGImage)
        /// Window is currently shrunken/tilted inside the macOS Stage Manager sidebar strip.
        /// Neither WindowServer nor ScreenCaptureKit can produce a flat full-res frame until it returns on-stage.
        case stageManagerOffStage
        /// Window has no active WindowServer surface (e.g. minimized, hidden, or off-Space).
        case unavailable
    }

    /// Snapshot of window membership across active and all macOS Spaces fetched in O(1) SkyLight IPCs.
    public struct SpaceWindowMembership: Sendable {
        public let activeSpaceIDs: Set<UInt64>
        public let activeSpaceWindowIDs: Set<CGWindowID>
        public let allSpaceWindowIDs: Set<CGWindowID>
        public let isBatchAvailable: Bool

        public init(
            activeSpaceIDs: Set<UInt64>,
            activeSpaceWindowIDs: Set<CGWindowID>,
            allSpaceWindowIDs: Set<CGWindowID>,
            isBatchAvailable: Bool
        ) {
            self.activeSpaceIDs = activeSpaceIDs
            self.activeSpaceWindowIDs = activeSpaceWindowIDs
            self.allSpaceWindowIDs = allSpaceWindowIDs
            self.isBatchAvailable = isBatchAvailable
        }

        /// Returns whether `windowID` belongs to at least one real macOS Space (excluding phantom/ordered-out windows).
        public func belongsToAnySpace(_ windowID: CGWindowID) -> Bool {
            if isBatchAvailable {
                return allSpaceWindowIDs.contains(windowID)
            }
            return !PrivateAPIs.spaceIDs(for: windowID).isEmpty
        }

        /// Returns whether `windowID` belongs to any currently active Space across connected displays.
        public func isOnActiveSpace(_ windowID: CGWindowID) -> Bool {
            if isBatchAvailable {
                return activeSpaceWindowIDs.contains(windowID)
            }
            guard !activeSpaceIDs.isEmpty else { return false }
            return !PrivateAPIs.spaceIDs(for: windowID).isDisjoint(with: activeSpaceIDs)
        }
    }

    /// Eagerly resolves dynamic handles and symbols off the hotkey critical path.
    public static func warmUp() {
        _ = _axGetWindow
        _ = _axCreateWithRemoteToken
        _ = _getProcessForPID
        _ = _slpsSetFrontProcessWithOptions
        _ = _slpsPostEventRecordTo
        _ = _cgsMainConnectionID
        _ = _cgsCopySpacesForWindows
        _ = _cgsCopyManagedDisplaySpaces
        _ = _slsCopyWindowsWithOptionsAndTags
        _ = _cgsHWCaptureWindowList
        _ = _cgWindowListCreateImage
        _ = _slsRegisterConnectionNotifyProc
        _ = _slsRemoveConnectionNotifyProc
    }

    /// SkyLight `CGSWindowCaptureOptions` bitmask for flat, full-size, un-skewed window captures:
    /// - `1 << 11` (`ignoreGlobalClipShape`): ignores external clip shapes/occlusion masks
    /// - `1 << 9`  (`nominalResolution`): 1x logical resolution (~4x fewer pixels than bestResolution while
    ///   remaining 2-3x larger than 2x Retina switcher thumbnail cards)
    /// - `1 << 19` (`fullSize`): bypasses macOS Stage Manager 3D perspective skew and sidebar shrinking
    public static let skyLightFullSizeCaptureOptions: UInt32 = (1 << 11) | (1 << 9) | (1 << 19)

    /// High-resolution fallback options used only for very small windows (< 520x340 pt)
    /// so small utility windows stay crisp on 2x Retina displays.
    public static let skyLightBestResolutionFullSizeCaptureOptions: UInt32 = (1 << 11) | (1 << 8) | (1 << 19)

    /// Selects optimal SkyLight capture options for the given logical window size.
    public static func skyLightCaptureOptions(for expectedSize: CGSize?) -> UInt32 {
        if let expectedSize, expectedSize.width < 520 && expectedSize.height < 340 {
            return skyLightBestResolutionFullSizeCaptureOptions
        }
        return skyLightFullSizeCaptureOptions
    }

    /// Returns whether SkyLight Space inspection APIs are available on this macOS version.
    public static var supportsSpaceInspection: Bool {
        _cgsMainConnectionID != nil && _cgsCopySpacesForWindows != nil && _cgsCopyManagedDisplaySpaces != nil
    }

    /// Returns whether O(1) batch Space window membership lookup is available.
    public static var supportsBatchSpaceInspection: Bool {
        _cgsMainConnectionID != nil && _cgsCopyManagedDisplaySpaces != nil && _slsCopyWindowsWithOptionsAndTags != nil
    }

    /// Returns whether SkyLight `CGSHWCaptureWindowList` (supporting Stage Manager flat full-size capture) is available.
    public static var supportsSkyLightFullSizeCapture: Bool {
        _cgsMainConnectionID != nil && _cgsHWCaptureWindowList != nil
    }

    /// Returns whether fast WindowServer direct capture is available.
    public static var supportsHardwareCapture: Bool {
        supportsSkyLightFullSizeCapture || _cgWindowListCreateImage != nil
    }

    /// Returns whether SkyLight connection notify registration is available.
    public static var supportsWindowServerNotifications: Bool {
        _cgsMainConnectionID != nil
            && _slsRegisterConnectionNotifyProc != nil
            && _slsRemoveConnectionNotifyProc != nil
    }

    /// Returns whether `_AXUIElementCreateWithRemoteToken` is available for cross-Space AX fallback lookup.
    public static var supportsRemoteAXToken: Bool {
        _axCreateWithRemoteToken != nil && _axGetWindow != nil
    }

    private static func classifyCapturedImage(_ img: CGImage, expectedSize: CGSize?) -> FastCaptureResult {
        if let expectedSize, expectedSize.width >= 100, expectedSize.height >= 80 {
            // Guard against shrunken Stage Manager sidebar strip thumbnails (e.g., 191x152 for a 1710x1008 window)
            if Double(img.width) < Double(expectedSize.width) * 0.55
                || Double(img.height) < Double(expectedSize.height) * 0.55 {
                return .stageManagerOffStage
            }
        }
        return .captured(img)
    }

    /// Captures a single window directly from WindowServer (~4-8ms).
    /// Primary path uses SkyLight `CGSHWCaptureWindowList` with `ignoreGlobalClipShape | nominalResolution | fullSize`
    /// so macOS Stage Manager background windows, minimized windows, and off-Space windows are captured flat
    /// and un-skewed without spinning up ScreenCaptureKit (`replayd`).
    /// Always gated by `CGPreflightScreenCaptureAccess()`.
    public static func captureWindowFast(
        windowID: CGWindowID,
        expectedSize: CGSize? = nil
    ) -> FastCaptureResult {
        guard CGPreflightScreenCaptureAccess(), windowID != kCGNullWindowID else {
            return .unavailable
        }

        // Primary: SkyLight CGSHWCaptureWindowList with fullSize (1<<19) to avoid Stage Manager 3D skew
        // and capture minimized / other-Space windows directly without ScreenCaptureKit.
        if let mainCID = _cgsMainConnectionID, let captureFn = _cgsHWCaptureWindowList {
            var wid = windowID
            let captureOpts = skyLightCaptureOptions(for: expectedSize)
            if let arr = captureFn(mainCID(), &wid, 1, captureOpts)?.takeRetainedValue(),
               CFArrayGetCount(arr) > 0,
               let ptr = CFArrayGetValueAtIndex(arr, 0) {
                let img = Unmanaged<CGImage>.fromOpaque(ptr).takeUnretainedValue()
                return classifyCapturedImage(img, expectedSize: expectedSize)
            }
            return .unavailable
        }

        // Fallback (only if SkyLight symbol is absent): CGWindowListCreateImage
        if let createImage = _cgWindowListCreateImage {
            let listOption: UInt32 = 1 << 3 // kCGWindowListOptionIncludingWindow
            let imageOption: UInt32 = (1 << 0) | (1 << 4) // boundsIgnoreFraming | nominalResolution
            if let img = createImage(.null, listOption, windowID, imageOption) {
                return classifyCapturedImage(img, expectedSize: expectedSize)
            }
            return .unavailable
        }

        return .unavailable
    }

    /// Captures multiple windows in parallel directly from WindowServer using bounded GCD concurrency
    /// (up to 6 concurrent single-window `CGSHWCaptureWindowList` calls).
    /// Empirically verified on macOS Apple Silicon: passing N windows in a single `CGSHWCaptureWindowList`
    /// array executes serially inside WindowServer (~125ms for 6 windows), whereas parallel per-window calls
    /// overlap GPU readback across WindowServer workers (~58ms for 6 windows — >2x faster) and guarantee
    /// exact 1:1 `CGWindowID <-> CGImage` attribution with zero ordering/omission ambiguity.
    public static func captureWindowsFast(
        windows: [(id: CGWindowID, expectedSize: CGSize?)],
        isCancelled: @Sendable () -> Bool = { false }
    ) -> (captured: [CGWindowID: CGImage], stageManagerOffStage: Set<CGWindowID>, unavailable: Set<CGWindowID>) {
        guard CGPreflightScreenCaptureAccess(), supportsHardwareCapture, !windows.isEmpty, !isCancelled() else {
            return ([:], [], [])
        }

        let validWindows = windows.filter { $0.id != kCGNullWindowID }
        guard !validWindows.isEmpty else {
            return ([:], [], [])
        }

        if validWindows.count == 1 {
            let entry = validWindows[0]
            switch captureWindowFast(windowID: entry.id, expectedSize: entry.expectedSize) {
            case .captured(let img):
                return ([entry.id: img], [], [])
            case .stageManagerOffStage:
                return ([:], [entry.id], [])
            case .unavailable:
                return ([:], [], [entry.id])
            }
        }

        final class SlotBox: @unchecked Sendable {
            var results: [FastCaptureResult]
            let nextIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
            init(count: Int) { self.results = Array(repeating: .unavailable, count: count) }
        }
        let box = SlotBox(count: validWindows.count)
        let workerCount = min(6, validWindows.count)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            while !isCancelled() {
                let idx = box.nextIndex.withLock { cur -> Int in
                    let i = cur
                    if cur < validWindows.count { cur += 1 }
                    return i
                }
                guard idx < validWindows.count else { break }
                let entry = validWindows[idx]
                box.results[idx] = captureWindowFast(windowID: entry.id, expectedSize: entry.expectedSize)
            }
        }

        var captured: [CGWindowID: CGImage] = [:]
        captured.reserveCapacity(validWindows.count)
        var stageManagerOffStage = Set<CGWindowID>()
        var unavailable = Set<CGWindowID>()
        for idx in 0..<validWindows.count {
            switch box.results[idx] {
            case .captured(let img):
                captured[validWindows[idx].id] = img
            case .stageManagerOffStage:
                stageManagerOffStage.insert(validWindows[idx].id)
            case .unavailable:
                unavailable.insert(validWindows[idx].id)
            }
        }
        return (captured, stageManagerOffStage, unavailable)
    }

    /// Returns the Space IDs currently active across all connected displays.
    public static func activeSpaceIDs() -> Set<UInt64> {
        guard let mainCID = _cgsMainConnectionID,
              let copyManaged = _cgsCopyManagedDisplaySpaces else {
            return []
        }
        let cid = mainCID()
        guard let displays = copyManaged(cid)?.takeRetainedValue() as? [[String: Any]] else {
            return []
        }
        var result = Set<UInt64>()
        for display in displays {
            if let current = display["Current Space"] as? [String: Any],
               let idNum = current["id64"] as? NSNumber {
                result.insert(idNum.uint64Value)
            }
        }
        return result
    }

    /// Fetches window membership for active Spaces and all Spaces in O(1) SkyLight IPCs (1 IPC on
    /// single-Space desktops, 2 IPCs on multi-Space desktops) instead of O(N) per-window queries.
    public static func spaceWindowMembership() -> SpaceWindowMembership {
        guard let mainCID = _cgsMainConnectionID,
              let copyManaged = _cgsCopyManagedDisplaySpaces else {
            return SpaceWindowMembership(
                activeSpaceIDs: [],
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        let cid = mainCID()
        guard let displays = copyManaged(cid)?.takeRetainedValue() as? [[String: Any]] else {
            return SpaceWindowMembership(
                activeSpaceIDs: [],
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        var activeIDs = Set<UInt64>()
        var allIDs = Set<UInt64>()
        var activeNumbers: [NSNumber] = []
        var allNumbers: [NSNumber] = []

        for display in displays {
            if let current = display["Current Space"] as? [String: Any],
               let idNum = current["id64"] as? NSNumber {
                let raw = idNum.uint64Value
                if activeIDs.insert(raw).inserted {
                    activeNumbers.append(idNum)
                }
                if allIDs.insert(raw).inserted {
                    allNumbers.append(idNum)
                }
            }
            if let spaces = display["Spaces"] as? [[String: Any]] {
                for sp in spaces {
                    if let idNum = sp["id64"] as? NSNumber {
                        let raw = idNum.uint64Value
                        if allIDs.insert(raw).inserted {
                            allNumbers.append(idNum)
                        }
                    }
                }
            }
        }

        guard let copyWindows = _slsCopyWindowsWithOptionsAndTags, !allNumbers.isEmpty else {
            return SpaceWindowMembership(
                activeSpaceIDs: activeIDs,
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        func fetchWindowSet(for spaceNumbers: [NSNumber]) -> Set<CGWindowID>? {
            guard !spaceNumbers.isEmpty else { return [] }
            var setTags: UInt64 = 0
            var clearTags: UInt64 = 0
            // 0x7 includes standard, minimized, and fullscreen Space windows (verified 0 misses vs CGSCopySpacesForWindows 0x7)
            guard let raw = copyWindows(cid, 0, spaceNumbers as CFArray, 0x7, &setTags, &clearTags)?.takeRetainedValue() else {
                return nil
            }
            let count = CFArrayGetCount(raw)
            var out = Set<CGWindowID>(minimumCapacity: count)
            for idx in 0..<count {
                guard let ptr = CFArrayGetValueAtIndex(raw, idx) else { continue }
                let num = Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue()
                var widVal: Int64 = 0
                if CFNumberGetValue(num, .sInt64Type, &widVal), widVal > 0 {
                    out.insert(CGWindowID(widVal))
                }
            }
            return out
        }

        guard let activeWinSet = fetchWindowSet(for: activeNumbers) else {
            return SpaceWindowMembership(
                activeSpaceIDs: activeIDs,
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        // Fast path for single-Space desktops: avoid a redundant second WindowServer IPC.
        let allWinSet: Set<CGWindowID>
        if allIDs == activeIDs {
            allWinSet = activeWinSet
        } else if let fetchedAll = fetchWindowSet(for: allNumbers) {
            allWinSet = fetchedAll
        } else {
            return SpaceWindowMembership(
                activeSpaceIDs: activeIDs,
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        return SpaceWindowMembership(
            activeSpaceIDs: activeIDs,
            activeSpaceWindowIDs: activeWinSet,
            allSpaceWindowIDs: allWinSet,
            isBatchAvailable: true
        )
    }

    /// Returns the macOS Space IDs containing the given window.
    /// Ordered-out / closed / phantom NSWindows return an empty set.
    public static func spaceIDs(for windowID: CGWindowID) -> Set<UInt64> {
        guard let mainCID = _cgsMainConnectionID,
              let copySpaces = _cgsCopySpacesForWindows else {
            return []
        }
        let cid = mainCID()
        // 0x7 == kCGSAllSpacesMask (current, other, and fullscreen spaces)
        let array = [NSNumber(value: windowID)] as CFArray
        guard let spaces = copySpaces(cid, 0x7, array)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        return Set(spaces.map(\.uint64Value))
    }

    /// Resolves the CGWindowID backing an AXUIElement window.
    public static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = _axGetWindow else { return nil }
        var wid: CGWindowID = kCGNullWindowID
        let err = fn(element, &wid)
        guard err == .success, wid != kCGNullWindowID else { return nil }
        return wid
    }

    /// Bounded fallback to locate an off-Space window's `AXUIElement` via `_AXUIElementCreateWithRemoteToken`
    /// when `kAXWindowsAttribute` omits windows on inactive Spaces.
    /// Only returns an element whose `_AXUIElementGetWindow` strictly equals `windowID`.
    public static func findAXWindowViaRemoteToken(
        pid: pid_t,
        windowID: CGWindowID,
        maxElementID: UInt64 = 64,
        timeoutSeconds: Float = 0.03
    ) -> AXUIElement? {
        guard pid > 0,
              windowID != kCGNullWindowID,
              let createToken = _axCreateWithRemoteToken,
              let getWindow = _axGetWindow else {
            return nil
        }

        // 20-byte AX remote token layout: pid (Int32) | 0 (Int32) | "coco" (0x636f636f, Int32) | elementID (UInt64)
        var token = Data(count: 20)
        var pidLE = pid
        var zero: Int32 = 0
        var magic: Int32 = 0x636f636f
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: &pidLE) { Data($0) })
        token.replaceSubrange(4..<8, with: withUnsafeBytes(of: &zero) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: &magic) { Data($0) })

        for elementID in 0..<maxElementID {
            var eid = elementID
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: &eid) { Data($0) })
            guard let el = createToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(el, timeoutSeconds)
            var resolvedWID: CGWindowID = kCGNullWindowID
            if getWindow(el, &resolvedWID) == .success, resolvedWID == windowID {
                return el
            }
        }
        return nil
    }

    /// SkyLight WindowServer notification events subscribed for low-overhead event-driven cache updates.
    /// Excludes high-frequency continuous move/resize/reorder events (806/807/808) to prevent tooltip/drag event storms.
    public static let subscribedWindowServerEvents: [UInt32] = [
        804,  // windowClosed
        811,  // windowBecameVisible
        812,  // windowBecameHidden
        815,  // windowCreated
        1322, // spaceWindowListChanged
        1401, // activeSpaceChanged
        1500  // frontProcessChanged
    ]

    /// Active subscription handle for WindowServer SkyLight notifications.
    /// Coalesces bursts from WindowServer's Mach callback thread via a lock-free `DispatchSourceUserDataOr`
    /// onto the main queue before invoking the caller's handler.
    public final class WindowServerNotifySubscription: @unchecked Sendable {
        private let cid: Int32
        private let registeredEvents: [UInt32]
        private let source: DispatchSourceUserDataOr
        private let contextBox: Unmanaged<DispatchSourceUserDataOr>
        private let lock = OSAllocatedUnfairLock(initialState: false) // true once invalidated

        fileprivate init?(
            cid: Int32,
            events: [UInt32],
            registerFn: SLSRegisterConnectionNotifyProcFn,
            removeFn: SLSRemoveConnectionNotifyProcFn,
            onCoalescedEvent: @escaping @MainActor (UInt) -> Void
        ) {
            self.cid = cid
            let src = DispatchSource.makeUserDataOrSource(queue: .main)
            self.source = src
            self.contextBox = Unmanaged.passRetained(src)

            var succeeded: [UInt32] = []
            succeeded.reserveCapacity(events.count)
            let rawCtx = contextBox.toOpaque()
            for ev in events {
                if registerFn(cid, slsNotifyBridgeCallback, ev, rawCtx) == .success {
                    succeeded.append(ev)
                }
            }

            guard !succeeded.isEmpty else {
                src.cancel()
                contextBox.release()
                return nil
            }
            self.registeredEvents = succeeded

            src.setEventHandler { [weak self] in
                guard let self else { return }
                let mask = self.source.data
                guard mask != 0 else { return }
                MainActor.assumeIsolated {
                    onCoalescedEvent(mask)
                }
            }
            src.resume()
        }

        public func invalidate() {
            let shouldCleanup = lock.withLock { invalidated -> Bool in
                if invalidated { return false }
                invalidated = true
                return true
            }
            guard shouldCleanup else { return }

            if let removeFn = PrivateAPIs._slsRemoveConnectionNotifyProc {
                let rawCtx = contextBox.toOpaque()
                for ev in registeredEvents {
                    _ = removeFn(cid, slsNotifyBridgeCallback, ev, rawCtx)
                }
            }
            source.cancel()
            // Defer releasing the C-context box briefly after unregistering so any in-flight
            // SkyLight Mach callback finishing on another thread never touches a freed source.
            let boxToRelease = contextBox
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                boxToRelease.release()
            }
        }

        deinit {
            invalidate()
        }
    }

    /// Subscribes to WindowServer SkyLight notifications and delivers coalesced event bitmasks on `@MainActor`.
    public static func registerWindowServerNotifications(
        events: [UInt32] = subscribedWindowServerEvents,
        onCoalescedEvent: @escaping @MainActor (UInt) -> Void
    ) -> WindowServerNotifySubscription? {
        guard let mainCID = _cgsMainConnectionID,
              let registerFn = _slsRegisterConnectionNotifyProc,
              let removeFn = _slsRemoveConnectionNotifyProc else {
            return nil
        }
        return WindowServerNotifySubscription(
            cid: mainCID(),
            events: events,
            registerFn: registerFn,
            removeFn: removeFn,
            onCoalescedEvent: onCoalescedEvent
        )
    }

    /// Brings a specific window of a process to the front (including switching Spaces) without
    /// pulling unrelated windows of the same application over other apps.
    @discardableResult
    public static func focusSpecificWindow(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let getPSN = _getProcessForPID,
              let setFront = _slpsSetFrontProcessWithOptions,
              let postEvent = _slpsPostEventRecordTo else {
            return false
        }

        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return false }

        // 0x200 == kCPSUserGenerated (focus only the targeted window)
        let frontResult = setFront(&psn, windowID, 0x200)
        guard frontResult == .success else { return false }

        // Send the WindowServer make-key-window event pair (0x01 / 0x02) for this wid
        var bytes1 = [UInt8](repeating: 0, count: 0xf8)
        bytes1[0x04] = 0xf8
        bytes1[0x08] = 0x01
        bytes1[0x3a] = 0x10
        var wid = windowID
        withUnsafeBytes(of: &wid) { raw in
            for i in 0..<min(4, raw.count) {
                bytes1[0x3c + i] = raw[i]
            }
        }
        for i in 0x20..<0x30 {
            bytes1[i] = 0xff
        }

        var bytes2 = bytes1
        bytes2[0x08] = 0x02

        _ = postEvent(&psn, &bytes1)
        _ = postEvent(&psn, &bytes2)
        return true
    }
}

/// Lock-free C callback bridge from SkyLight's WindowServer dispatch thread into `DispatchSourceUserDataOr`.
private func slsNotifyBridgeCallback(
    _ event: UInt32,
    _ data: UnsafeMutableRawPointer?,
    _ dataLength: Int,
    _ context: UnsafeMutableRawPointer?,
    _ cid: Int32
) {
    guard let context else { return }
    let source = Unmanaged<DispatchSourceUserDataOr>.fromOpaque(context).takeUnretainedValue()
    // Bit 0: general window lifecycle/order change; Bit 1: Space change (1401 / 1322)
    let bit: UInt = (event == 1401 || event == 1322) ? 0b10 : 0b01
    source.or(data: bit)
}
