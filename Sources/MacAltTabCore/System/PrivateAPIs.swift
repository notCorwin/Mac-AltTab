import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation

/// Safe dynamic wrappers around macOS private/semi-private WindowServer & Accessibility functions
/// used to map AXUIElement <-> CGWindowID and focus individual windows cleanly across Spaces.
public enum PrivateAPIs {
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SLPSSetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSCopySpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> CFArray?
    private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (Int32) -> CFArray?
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

    /// Result of a fast WindowServer single-window capture.
    public enum FastCaptureResult: @unchecked Sendable {
        case captured(CGImage)
        /// Window is currently shrunken/tilted inside the macOS Stage Manager sidebar strip.
        /// Neither WindowServer nor ScreenCaptureKit can produce a flat full-res frame until it returns on-stage.
        case stageManagerOffStage
        /// Window has no active WindowServer surface (e.g. minimized, hidden, or off-Space).
        case unavailable
    }

    /// Eagerly resolves dynamic handles and symbols off the hotkey critical path.
    public static func warmUp() {
        _ = _axGetWindow
        _ = _getProcessForPID
        _ = _slpsSetFrontProcessWithOptions
        _ = _slpsPostEventRecordTo
        _ = _cgsMainConnectionID
        _ = _cgsCopySpacesForWindows
        _ = _cgsCopyManagedDisplaySpaces
        _ = _cgsHWCaptureWindowList
        _ = _cgWindowListCreateImage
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

    /// Returns whether SkyLight `CGSHWCaptureWindowList` (supporting Stage Manager flat full-size capture) is available.
    public static var supportsSkyLightFullSizeCapture: Bool {
        _cgsMainConnectionID != nil && _cgsHWCaptureWindowList != nil
    }

    /// Returns whether fast WindowServer direct capture is available.
    public static var supportsHardwareCapture: Bool {
        supportsSkyLightFullSizeCapture || _cgWindowListCreateImage != nil
    }

    /// Captures a single window directly from WindowServer (~4-8ms).
    /// Primary path uses SkyLight `CGSHWCaptureWindowList` with `ignoreGlobalClipShape | bestResolution | fullSize`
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

        func classify(_ img: CGImage) -> FastCaptureResult {
            if let expectedSize, expectedSize.width >= 100, expectedSize.height >= 80 {
                // Guard against shrunken Stage Manager sidebar strip thumbnails (e.g., 191x152 for a 1710x1008 window)
                if Double(img.width) < Double(expectedSize.width) * 0.55
                    || Double(img.height) < Double(expectedSize.height) * 0.55 {
                    return .stageManagerOffStage
                }
            }
            return .captured(img)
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
                return classify(img)
            }
            return .unavailable
        }

        // Fallback (only if SkyLight symbol is absent): CGWindowListCreateImage
        if let createImage = _cgWindowListCreateImage {
            let listOption: UInt32 = 1 << 3 // kCGWindowListOptionIncludingWindow
            let imageOption: UInt32 = (1 << 0) | (1 << 4) // boundsIgnoreFraming | nominalResolution
            if let img = createImage(.null, listOption, windowID, imageOption) {
                return classify(img)
            }
            return .unavailable
        }

        return .unavailable
    }

    /// Captures multiple windows in parallel directly from WindowServer, returning captured images,
    /// Stage Manager off-stage sidebar windows, and otherwise unavailable windows.
    public static func captureWindowsFast(
        windows: [(id: CGWindowID, expectedSize: CGSize?)]
    ) -> (captured: [CGWindowID: CGImage], stageManagerOffStage: Set<CGWindowID>, unavailable: Set<CGWindowID>) {
        guard CGPreflightScreenCaptureAccess(), supportsHardwareCapture, !windows.isEmpty else {
            return ([:], [], [])
        }

        if windows.count == 1 {
            let entry = windows[0]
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
            init(count: Int) { self.results = Array(repeating: .unavailable, count: count) }
        }
        let box = SlotBox(count: windows.count)
        DispatchQueue.concurrentPerform(iterations: windows.count) { idx in
            let entry = windows[idx]
            box.results[idx] = captureWindowFast(windowID: entry.id, expectedSize: entry.expectedSize)
        }

        var captured: [CGWindowID: CGImage] = [:]
        captured.reserveCapacity(windows.count)
        var stageManagerOffStage = Set<CGWindowID>()
        var unavailable = Set<CGWindowID>()
        for idx in 0..<windows.count {
            switch box.results[idx] {
            case .captured(let img):
                captured[windows[idx].id] = img
            case .stageManagerOffStage:
                stageManagerOffStage.insert(windows[idx].id)
            case .unavailable:
                unavailable.insert(windows[idx].id)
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
        guard let displays = copyManaged(cid) as? [[String: Any]] else {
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
        guard let spaces = copySpaces(cid, 0x7, array) as? [NSNumber] else {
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
