import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation
import os

/// Safe dynamic wrappers around macOS private/semi-private WindowServer & Accessibility functions
/// used to map AXUIElement <-> CGWindowID, batch-query Spaces, capture window surfaces,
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
    private typealias SLSCopyWindowsWithOptionsAndTagsFn = @convention(c) (Int32, Int32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>) -> Unmanaged<CFArray>?
    private typealias CGSHWCaptureWindowListFn = @convention(c) (Int32, UnsafeMutablePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?
    private typealias CGWindowListCreateImageFn = @convention(c) (CGRect, UInt32, CGWindowID, UInt32) -> CGImage?
    fileprivate typealias SLSNotifyCallback = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void
    fileprivate typealias SLSRegisterConnectionNotifyProcFn = @convention(c) (Int32, SLSNotifyCallback, UInt32, UnsafeMutableRawPointer?) -> CGError
    fileprivate typealias SLSRemoveConnectionNotifyProcFn = @convention(c) (Int32, SLSNotifyCallback, UInt32, UnsafeMutableRawPointer?) -> CGError

    nonisolated(unsafe) private static let appServicesHandle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
    nonisolated(unsafe) private static let coreGraphicsHandle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    nonisolated(unsafe) private static let skyLightHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func loadSymbol<T>(_ handle: UnsafeMutableRawPointer?, fallbackGlobal: Bool = false, _ names: String...) -> T? {
        let resolvedHandle = handle ?? (fallbackGlobal ? dlopen(nil, RTLD_LAZY) : nil)
        guard let resolvedHandle else { return nil }
        for name in names {
            if let sym = dlsym(resolvedHandle, name) {
                return unsafeBitCast(sym, to: T.self)
            }
        }
        return nil
    }

    private static let _axGetWindow: AXUIElementGetWindowFn? = loadSymbol(appServicesHandle, fallbackGlobal: true, "_AXUIElementGetWindow")
    private static let _axCreateWithRemoteToken: AXUIElementCreateWithRemoteTokenFn? = loadSymbol(appServicesHandle, fallbackGlobal: true, "_AXUIElementCreateWithRemoteToken")
    private static let _getProcessForPID: GetProcessForPIDFn? = loadSymbol(appServicesHandle, fallbackGlobal: true, "GetProcessForPID")
    private static let _slpsSetFrontProcessWithOptions: SLPSSetFrontProcessWithOptionsFn? = loadSymbol(skyLightHandle, "_SLPSSetFrontProcessWithOptions")
    private static let _slpsPostEventRecordTo: SLPSPostEventRecordToFn? = loadSymbol(skyLightHandle, "SLPSPostEventRecordTo")
    private static let _cgsMainConnectionID: CGSMainConnectionIDFn? = loadSymbol(skyLightHandle, "CGSMainConnectionID")
    private static let _cgsCopySpacesForWindows: CGSCopySpacesForWindowsFn? = loadSymbol(skyLightHandle, "CGSCopySpacesForWindows")
    private static let _cgsCopyManagedDisplaySpaces: CGSCopyManagedDisplaySpacesFn? = loadSymbol(skyLightHandle, "CGSCopyManagedDisplaySpaces")
    private static let _slsCopyWindowsWithOptionsAndTags: SLSCopyWindowsWithOptionsAndTagsFn? = loadSymbol(skyLightHandle, "SLSCopyWindowsWithOptionsAndTags", "CGSCopyWindowsWithOptionsAndTags")
    private static let _cgsHWCaptureWindowList: CGSHWCaptureWindowListFn? = loadSymbol(skyLightHandle, "CGSHWCaptureWindowList", "SLSHWCaptureWindowList")
    private static let _cgWindowListCreateImage: CGWindowListCreateImageFn? = loadSymbol(coreGraphicsHandle, "CGWindowListCreateImage")
    private static let _slsRegisterConnectionNotifyProc: SLSRegisterConnectionNotifyProcFn? = loadSymbol(skyLightHandle, "SLSRegisterConnectionNotifyProc", "CGSRegisterNotifyProc")
    private static let _slsRemoveConnectionNotifyProc: SLSRemoveConnectionNotifyProcFn? = loadSymbol(skyLightHandle, "SLSRemoveConnectionNotifyProc", "CGSRemoveNotifyProc")

    /// Result of a fast WindowServer single-window capture.
    public enum FastCaptureResult: @unchecked Sendable {
        case captured(CGImage)
        /// Window is currently shrunken/tilted inside the macOS Stage Manager sidebar strip.
        case stageManagerOffStage
        /// Window has no active WindowServer surface (e.g. minimized, hidden, or off-Space).
        case unavailable
    }

    /// Snapshot of window membership across active, regular, fullscreen, and all macOS Spaces fetched in O(1) SkyLight IPCs.
    public struct SpaceWindowMembership: Sendable {
        public let activeSpaceIDs: Set<UInt64>
        public let activeSpaceWindowIDs: Set<CGWindowID>
        public let allSpaceWindowIDs: Set<CGWindowID>
        public let fullscreenSpaceIDs: Set<UInt64>
        public let regularSpaceIDs: Set<UInt64>
        public let fullscreenSpaceWindowIDs: Set<CGWindowID>
        public let regularSpaceWindowIDs: Set<CGWindowID>
        public let isBatchAvailable: Bool

        public init(
            activeSpaceIDs: Set<UInt64>,
            activeSpaceWindowIDs: Set<CGWindowID>,
            allSpaceWindowIDs: Set<CGWindowID>,
            fullscreenSpaceIDs: Set<UInt64> = [],
            regularSpaceIDs: Set<UInt64> = [],
            fullscreenSpaceWindowIDs: Set<CGWindowID> = [],
            regularSpaceWindowIDs: Set<CGWindowID> = [],
            isBatchAvailable: Bool
        ) {
            self.activeSpaceIDs = activeSpaceIDs
            self.activeSpaceWindowIDs = activeSpaceWindowIDs
            self.allSpaceWindowIDs = allSpaceWindowIDs
            self.fullscreenSpaceIDs = fullscreenSpaceIDs
            self.regularSpaceIDs = regularSpaceIDs
            self.fullscreenSpaceWindowIDs = fullscreenSpaceWindowIDs
            self.regularSpaceWindowIDs = regularSpaceWindowIDs
            self.isBatchAvailable = isBatchAvailable
        }

        fileprivate static func unavailable(
            activeSpaceIDs: Set<UInt64> = [],
            fullscreenSpaceIDs: Set<UInt64> = [],
            regularSpaceIDs: Set<UInt64> = []
        ) -> Self {
            Self(
                activeSpaceIDs: activeSpaceIDs,
                activeSpaceWindowIDs: [],
                allSpaceWindowIDs: [],
                fullscreenSpaceIDs: fullscreenSpaceIDs,
                regularSpaceIDs: regularSpaceIDs,
                fullscreenSpaceWindowIDs: [],
                regularSpaceWindowIDs: [],
                isBatchAvailable: false
            )
        }

        public func belongsToAnySpace(_ windowID: CGWindowID) -> Bool {
            isBatchAvailable ? allSpaceWindowIDs.contains(windowID) : !PrivateAPIs.spaceIDs(for: windowID).isEmpty
        }

        public func isOnActiveSpace(_ windowID: CGWindowID) -> Bool {
            if isBatchAvailable { return activeSpaceWindowIDs.contains(windowID) }
            guard !activeSpaceIDs.isEmpty else { return false }
            return !PrivateAPIs.spaceIDs(for: windowID).isDisjoint(with: activeSpaceIDs)
        }

        /// Returns whether the window belongs exclusively to a macOS fullscreen Space (`type == 4`).
        public func isInFullscreenSpace(_ windowID: CGWindowID) -> Bool {
            if isBatchAvailable {
                return fullscreenSpaceWindowIDs.contains(windowID) && !regularSpaceWindowIDs.contains(windowID)
            }
            guard !fullscreenSpaceIDs.isEmpty else { return false }
            let spaces = PrivateAPIs.spaceIDs(for: windowID)
            return !spaces.isDisjoint(with: fullscreenSpaceIDs) && spaces.isDisjoint(with: regularSpaceIDs)
        }
    }

    /// Eagerly resolves dynamic handles and symbols off the hotkey critical path.
    public static func warmUp() {
        _ = (
            _axGetWindow, _axCreateWithRemoteToken, _getProcessForPID,
            _slpsSetFrontProcessWithOptions, _slpsPostEventRecordTo,
            _cgsMainConnectionID, _cgsCopySpacesForWindows, _cgsCopyManagedDisplaySpaces,
            _slsCopyWindowsWithOptionsAndTags, _cgsHWCaptureWindowList, _cgWindowListCreateImage,
            _slsRegisterConnectionNotifyProc, _slsRemoveConnectionNotifyProc
        )
    }

    /// SkyLight `CGSWindowCaptureOptions`: `ignoreGlobalClipShape (1<<11) | nominalResolution (1<<9) | fullSize (1<<19)`.
    /// `fullSize` bypasses macOS Stage Manager 3D perspective skew and sidebar shrinking.
    public static let skyLightFullSizeCaptureOptions: UInt32 = (1 << 11) | (1 << 9) | (1 << 19)

    /// High-resolution fallback (`bestResolution`, `1<<8`) used only for very small windows (< 520x340 pt).
    public static let skyLightBestResolutionFullSizeCaptureOptions: UInt32 = (1 << 11) | (1 << 8) | (1 << 19)

    public static func skyLightCaptureOptions(for expectedSize: CGSize?) -> UInt32 {
        if let expectedSize, expectedSize.width < 520 && expectedSize.height < 340 {
            return skyLightBestResolutionFullSizeCaptureOptions
        }
        return skyLightFullSizeCaptureOptions
    }

    public static var supportsSpaceInspection: Bool {
        _cgsMainConnectionID != nil && _cgsCopySpacesForWindows != nil && _cgsCopyManagedDisplaySpaces != nil
    }

    public static var supportsBatchSpaceInspection: Bool {
        _cgsMainConnectionID != nil && _cgsCopyManagedDisplaySpaces != nil && _slsCopyWindowsWithOptionsAndTags != nil
    }

    public static var supportsSkyLightFullSizeCapture: Bool {
        _cgsMainConnectionID != nil && _cgsHWCaptureWindowList != nil
    }

    public static var supportsHardwareCapture: Bool {
        supportsSkyLightFullSizeCapture || _cgWindowListCreateImage != nil
    }

    public static var supportsWindowServerNotifications: Bool {
        _cgsMainConnectionID != nil && _slsRegisterConnectionNotifyProc != nil && _slsRemoveConnectionNotifyProc != nil
    }

    public static var supportsRemoteAXToken: Bool {
        _axCreateWithRemoteToken != nil && _axGetWindow != nil
    }

    private static func classifyCapturedImage(_ img: CGImage, expectedSize: CGSize?) -> FastCaptureResult {
        if let expectedSize, expectedSize.width >= 100, expectedSize.height >= 80,
           Double(img.width) < Double(expectedSize.width) * 0.55 || Double(img.height) < Double(expectedSize.height) * 0.55 {
            return .stageManagerOffStage
        }
        return .captured(img)
    }

    /// Captures a single window directly from WindowServer (~4-8ms), gated by `CGPreflightScreenCaptureAccess()`.
    public static func captureWindowFast(windowID: CGWindowID, expectedSize: CGSize? = nil) -> FastCaptureResult {
        guard CGPreflightScreenCaptureAccess(), windowID != kCGNullWindowID else { return .unavailable }

        if let mainCID = _cgsMainConnectionID, let captureFn = _cgsHWCaptureWindowList {
            var wid = windowID
            if let arr = captureFn(mainCID(), &wid, 1, skyLightCaptureOptions(for: expectedSize))?.takeRetainedValue(),
               CFArrayGetCount(arr) > 0,
               let ptr = CFArrayGetValueAtIndex(arr, 0) {
                return classifyCapturedImage(Unmanaged<CGImage>.fromOpaque(ptr).takeUnretainedValue(), expectedSize: expectedSize)
            }
            return .unavailable
        }

        if let createImage = _cgWindowListCreateImage {
            // kCGWindowListOptionIncludingWindow (1<<3); boundsIgnoreFraming (1<<0) | nominalResolution (1<<4)
            if let img = createImage(.null, 1 << 3, windowID, (1 << 0) | (1 << 4)) {
                return classifyCapturedImage(img, expectedSize: expectedSize)
            }
        }
        return .unavailable
    }

    /// Fetches window membership for active Spaces and all Spaces in O(1) SkyLight IPCs
    /// (1 IPC on single-Space desktops, 2 IPCs on multi-Space desktops).
    public static func spaceWindowMembership() -> SpaceWindowMembership {
        guard let mainCID = _cgsMainConnectionID,
              let copyManaged = _cgsCopyManagedDisplaySpaces else {
            return .unavailable()
        }

        let cid = mainCID()
        guard let displays = copyManaged(cid)?.takeRetainedValue() as? [[String: Any]] else {
            return .unavailable()
        }

        var activeIDs = Set<UInt64>()
        var fullscreenIDs = Set<UInt64>()
        var regularIDs = Set<UInt64>()
        var activeNumbers: [NSNumber] = []
        var fullscreenNumbers: [NSNumber] = []
        var regularNumbers: [NSNumber] = []

        func record(_ space: [String: Any], isActive: Bool) {
            guard let idNum = space["id64"] as? NSNumber else { return }
            let raw = idNum.uint64Value
            if isActive, activeIDs.insert(raw).inserted {
                activeNumbers.append(idNum)
            }
            if !fullscreenIDs.contains(raw) && !regularIDs.contains(raw) {
                // kCGSSpaceFullscreen == 4; regular desktop spaces have type 0
                if (space["type"] as? NSNumber)?.intValue == 4 {
                    fullscreenIDs.insert(raw)
                    fullscreenNumbers.append(idNum)
                } else {
                    regularIDs.insert(raw)
                    regularNumbers.append(idNum)
                }
            }
        }

        for display in displays {
            for sp in (display["Spaces"] as? [[String: Any]]) ?? [] {
                record(sp, isActive: false)
            }
            if let current = display["Current Space"] as? [String: Any] {
                record(current, isActive: true)
            }
        }

        guard let copyWindows = _slsCopyWindowsWithOptionsAndTags,
              (!fullscreenNumbers.isEmpty || !regularNumbers.isEmpty) else {
            return .unavailable(
                activeSpaceIDs: activeIDs,
                fullscreenSpaceIDs: fullscreenIDs,
                regularSpaceIDs: regularIDs
            )
        }

        func fetchWindowSet(for spaceNumbers: [NSNumber]) -> Set<CGWindowID>? {
            guard !spaceNumbers.isEmpty else { return [] }
            var setTags: UInt64 = 0
            var clearTags: UInt64 = 0
            // 0x7 includes standard, minimized, and fullscreen Space windows
            guard let raw = copyWindows(cid, 0, spaceNumbers as CFArray, 0x7, &setTags, &clearTags)?.takeRetainedValue() as? [NSNumber] else {
                return nil
            }
            return Set(raw.compactMap { let v = $0.int64Value; return v > 0 ? CGWindowID(v) : nil })
        }

        guard let activeWinSet = fetchWindowSet(for: activeNumbers) else {
            return .unavailable(
                activeSpaceIDs: activeIDs,
                fullscreenSpaceIDs: fullscreenIDs,
                regularSpaceIDs: regularIDs
            )
        }

        let fullscreenWinSet: Set<CGWindowID>
        if fullscreenIDs.isEmpty {
            fullscreenWinSet = []
        } else if fullscreenIDs == activeIDs {
            fullscreenWinSet = activeWinSet
        } else if let fetched = fetchWindowSet(for: fullscreenNumbers) {
            fullscreenWinSet = fetched
        } else {
            return .unavailable(
                activeSpaceIDs: activeIDs,
                fullscreenSpaceIDs: fullscreenIDs,
                regularSpaceIDs: regularIDs
            )
        }

        let regularWinSet: Set<CGWindowID>
        if regularIDs.isEmpty {
            regularWinSet = []
        } else if regularIDs == activeIDs {
            regularWinSet = activeWinSet
        } else if let fetched = fetchWindowSet(for: regularNumbers) {
            regularWinSet = fetched
        } else {
            return .unavailable(
                activeSpaceIDs: activeIDs,
                fullscreenSpaceIDs: fullscreenIDs,
                regularSpaceIDs: regularIDs
            )
        }

        let allWinSet = activeWinSet.union(regularWinSet).union(fullscreenWinSet)

        return SpaceWindowMembership(
            activeSpaceIDs: activeIDs,
            activeSpaceWindowIDs: activeWinSet,
            allSpaceWindowIDs: allWinSet,
            fullscreenSpaceIDs: fullscreenIDs,
            regularSpaceIDs: regularIDs,
            fullscreenSpaceWindowIDs: fullscreenWinSet,
            regularSpaceWindowIDs: regularWinSet,
            isBatchAvailable: true
        )
    }

    /// Returns the macOS Space IDs containing the given window (ordered-out/phantom windows return empty).
    public static func spaceIDs(for windowID: CGWindowID) -> Set<UInt64> {
        guard let mainCID = _cgsMainConnectionID, let copySpaces = _cgsCopySpacesForWindows else { return [] }
        let array = [NSNumber(value: windowID)] as CFArray
        // 0x7 == kCGSAllSpacesMask (current, other, and fullscreen spaces)
        guard let spaces = copySpaces(mainCID(), 0x7, array)?.takeRetainedValue() as? [NSNumber] else { return [] }
        return Set(spaces.map(\.uint64Value))
    }

    /// Resolves the CGWindowID backing an AXUIElement window.
    public static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = _axGetWindow else { return nil }
        var wid: CGWindowID = kCGNullWindowID
        return (fn(element, &wid) == .success && wid != kCGNullWindowID) ? wid : nil
    }

    /// Bounded fallback to locate an off-Space window's `AXUIElement` via `_AXUIElementCreateWithRemoteToken`
    /// when `kAXWindowsAttribute` omits windows on inactive Spaces.
    public static func findAXWindowViaRemoteToken(
        pid: pid_t,
        windowID: CGWindowID,
        maxElementID: UInt64 = 64,
        timeoutSeconds: Float = 0.03
    ) -> AXUIElement? {
        guard pid > 0, windowID != kCGNullWindowID,
              let createToken = _axCreateWithRemoteToken,
              let getWindow = _axGetWindow else {
            return nil
        }

        // 20-byte AX remote token layout: pid (Int32) | 0 (Int32) | "coco" (0x636f636f, Int32) | elementID (UInt64)
        var token = Data(count: 20)
        token.withUnsafeMutableBytes { buf in
            buf.storeBytes(of: pid, toByteOffset: 0, as: Int32.self)
            buf.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
            buf.storeBytes(of: Int32(0x636f636f), toByteOffset: 8, as: Int32.self)
        }

        for elementID in 0..<maxElementID {
            token.withUnsafeMutableBytes { $0.storeBytes(of: elementID, toByteOffset: 12, as: UInt64.self) }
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
    /// Excludes high-frequency continuous move/resize/reorder events (806/807/808).
    public static let subscribedWindowServerEvents: [UInt32] = [
        804,  // windowClosed
        811,  // windowBecameVisible
        812,  // windowBecameHidden
        815,  // windowCreated
        1322, // spaceWindowListChanged
        1401, // activeSpaceChanged
        1500  // frontProcessChanged
    ]

    /// Active subscription handle for WindowServer SkyLight notifications, coalescing bursts via `DispatchSourceUserDataOr`.
    public final class WindowServerNotifySubscription: @unchecked Sendable {
        private let cid: Int32
        private let registeredEvents: [UInt32]
        private let source: DispatchSourceUserDataOr
        private let contextBox: Unmanaged<DispatchSourceUserDataOr>
        private let lock = OSAllocatedUnfairLock(initialState: false)

        fileprivate init?(
            cid: Int32,
            events: [UInt32],
            registerFn: SLSRegisterConnectionNotifyProcFn,
            onCoalescedEvent: @escaping @MainActor (UInt) -> Void
        ) {
            self.cid = cid
            let src = DispatchSource.makeUserDataOrSource(queue: .main)
            self.source = src
            self.contextBox = Unmanaged.passRetained(src)

            let rawCtx = contextBox.toOpaque()
            let succeeded = events.filter { registerFn(cid, slsNotifyBridgeCallback, $0, rawCtx) == .success }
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
                MainActor.assumeIsolated { onCoalescedEvent(mask) }
            }
            src.resume()
        }

        public func invalidate() {
            let shouldCleanup = lock.withLock { invalidated -> Bool in
                guard !invalidated else { return false }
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
            // Defer releasing the C-context box briefly so any in-flight SkyLight callback finishes safely.
            let boxToRelease = contextBox
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                boxToRelease.release()
            }
        }

        deinit { invalidate() }
    }

    public static func registerWindowServerNotifications(
        events: [UInt32] = subscribedWindowServerEvents,
        onCoalescedEvent: @escaping @MainActor (UInt) -> Void
    ) -> WindowServerNotifySubscription? {
        guard let mainCID = _cgsMainConnectionID,
              let registerFn = _slsRegisterConnectionNotifyProc,
              _slsRemoveConnectionNotifyProc != nil else {
            return nil
        }
        return WindowServerNotifySubscription(
            cid: mainCID(),
            events: events,
            registerFn: registerFn,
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
        guard getPSN(pid, &psn) == noErr,
              setFront(&psn, windowID, 0x200) == .success else { // 0x200 == kCPSUserGenerated
            return false
        }

        // Send the WindowServer make-key-window event pair (0x01 / 0x02) for this wid
        var bytes1 = [UInt8](repeating: 0, count: 0xf8)
        bytes1[0x04] = 0xf8
        bytes1[0x08] = 0x01
        bytes1[0x3a] = 0x10
        withUnsafeBytes(of: windowID) { raw in
            for i in 0..<min(4, raw.count) { bytes1[0x3c + i] = raw[i] }
        }
        for i in 0x20..<0x30 { bytes1[i] = 0xff }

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
    source.or(data: (event == 1401 || event == 1322) ? 0b10 : 0b01)
}
