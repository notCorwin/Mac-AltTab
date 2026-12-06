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

    nonisolated(unsafe) private static let appServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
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

    /// Returns whether SkyLight Space inspection APIs are available on this macOS version.
    public static var supportsSpaceInspection: Bool {
        _cgsMainConnectionID != nil && _cgsCopySpacesForWindows != nil && _cgsCopyManagedDisplaySpaces != nil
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
