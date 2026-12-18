import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

/// Low-level Accessibility reads and writes. The caller owns messaging timeouts,
/// the observation lifecycle, and decisions about which windows are eligible.
public enum AXWindow {
    public static func isTrusted(prompt: Bool = false) -> Bool {
        guard prompt else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    @MainActor
    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // This symbol is optional. Keep the handle open for the function pointer's lifetime.
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindow? = {
        let framework = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        guard let handle = dlopen(framework, RTLD_LAZY) ?? dlopen(nil, RTLD_LAZY),
              let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()

    public static var supportsWindowID: Bool { getWindow != nil }

    public static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id = kCGNullWindowID
        guard getWindow?(element, &id) == .success, id != kCGNullWindowID else { return nil }
        return id
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    public static func stringAttribute(_ name: String, of element: AXUIElement) -> String? {
        attribute(name, of: element) as? String
    }

    public static func boolAttribute(_ name: String, of element: AXUIElement) -> Bool? {
        (attribute(name, of: element) as? NSNumber)?.boolValue
    }

    public static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let raw = attribute(name, of: element), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    public static func elementArrayAttribute(_ name: String, of element: AXUIElement) -> [AXUIElement] {
        (attribute(name, of: element) as? [AXUIElement]) ?? []
    }

    public static func isAttributeSettable(_ name: String, of element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func value<T>(_ raw: CFTypeRef?, type: AXValueType, initial: T) -> T? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let typed = raw as! AXValue
        guard AXValueGetType(typed) == type else { return nil }
        var result = initial
        let success = withUnsafeMutablePointer(to: &result) {
            AXValueGetValue(typed, type, UnsafeMutableRawPointer($0))
        }
        return success ? result : nil
    }

    public static func point(from raw: CFTypeRef?) -> CGPoint? {
        value(raw, type: .cgPoint, initial: CGPoint.zero)
    }

    public static func size(from raw: CFTypeRef?) -> CGSize? {
        value(raw, type: .cgSize, initial: CGSize.zero)
    }

    public static func position(of window: AXUIElement) -> CGPoint? {
        point(from: attribute(kAXPositionAttribute, of: window))
    }

    public static func size(of window: AXUIElement) -> CGSize? {
        size(from: attribute(kAXSizeAttribute, of: window))
    }

    public static func frame(of window: AXUIElement) -> CGRect? {
        // Prefer one request so that layout cannot change between the two reads.
        var raw: CFArray?
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        if AXUIElementCopyMultipleAttributeValues(window, attributes, [], &raw) == .success,
           let values = raw as? [AnyObject], values.count == 2,
           let origin = point(from: values[0]), let size = size(from: values[1]) {
            return CGRect(origin: origin, size: size)
        }
        guard let origin = position(of: window), let size = size(of: window) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    public static func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        elementAttribute(kAXFocusedWindowAttribute, of: appElement)
            ?? elementAttribute(kAXMainWindowAttribute, of: appElement)
    }

    @discardableResult
    public static func setMessagingTimeout(_ seconds: Float, of element: AXUIElement) -> AXError {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    @discardableResult
    public static func setBool(_ value: Bool, for name: String, of element: AXUIElement) -> AXError {
        AXUIElementSetAttributeValue(element, name as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    private static func setValue<T>(_ value: T, type: AXValueType, for name: String, of element: AXUIElement) -> AXError {
        var mutable = value
        guard let axValue = withUnsafePointer(to: &mutable, { AXValueCreate(type, UnsafeRawPointer($0)) }) else {
            return .failure
        }
        return AXUIElementSetAttributeValue(element, name as CFString, axValue)
    }

    @discardableResult
    public static func setPoint(_ value: CGPoint, for name: String = kAXPositionAttribute, of element: AXUIElement) -> AXError {
        setValue(value, type: .cgPoint, for: name, of: element)
    }

    @discardableResult
    public static func setSize(_ value: CGSize, for name: String = kAXSizeAttribute, of element: AXUIElement) -> AXError {
        setValue(value, type: .cgSize, for: name, of: element)
    }

    @discardableResult
    public static func performAction(_ action: String, on element: AXUIElement) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    public static func appKitToQuartz(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        guard primaryScreenHeight > 0 else { return rect }
        return CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func isWindowOnScreen(_ windowID: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first else { return false }
        return (info[kCGWindowIsOnscreen as String] as? Bool) ?? ((info[kCGWindowIsOnscreen as String] as? Int) == 1)
    }

    public static func windowIDs(
        forPID pid: pid_t,
        onScreenOnly: Bool = false,
        normalLayerOnly: Bool = false
    ) -> Set<CGWindowID> {
        let options: CGWindowListOption = onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let number = info[kCGWindowNumber as String] as? UInt32, number != 0 else { return nil }
            if normalLayerOnly, let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { return nil }
            return CGWindowID(number)
        })
    }
}
