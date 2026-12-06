import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Performs window focus, unminimize, close, minimize, hide, and quit actions for individual windows.
public final class WindowFocusController {
    public init() {}

    /// Focuses a specific window without dragging unrelated windows of the same application to the front.
    /// Supports same-app multi-window switching, unminimizing, unhiding, and cross-Space transitions.
    public func focus(window: WindowInfo, axElement: AXUIElement?) {
        let app = NSRunningApplication(processIdentifier: window.pid)

        // 1. Unhide app if hidden
        if let app, app.isHidden {
            app.unhide()
        }

        // 2. Unminimize window if minimized
        if window.isMinimized, let axWin = axElement ?? lookupAXElement(for: window) {
            AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        // 3. Prefer SkyLight per-window focus (works across Spaces & keeps single-window z-order)
        let focusedViaSLPS = PrivateAPIs.focusSpecificWindow(pid: window.pid, windowID: window.id)

        // 4. Reinforce with Accessibility raise + main window attribute
        if let axWin = axElement ?? lookupAXElement(for: window) {
            AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        }

        // 5. Fallback to NSRunningApplication.activate if SkyLight call did not succeed or app was hidden/minimized
        if !focusedViaSLPS || window.isMinimized || window.isHidden {
            app?.activate(options: [])
            if let axWin = axElement ?? lookupAXElement(for: window) {
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            }
        }
    }

    /// Closes a specific window via its AXCloseButton (equivalent to clicking the red close button).
    @discardableResult
    public func close(window: WindowInfo, axElement: AXUIElement?) -> Bool {
        guard let axWin = axElement ?? lookupAXElement(for: window) else { return false }
        var closeButtonRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute as CFString, &closeButtonRef) == .success,
              let closeButtonRef,
              CFGetTypeID(closeButtonRef) == AXUIElementGetTypeID() else {
            return false
        }
        let closeButton = unsafeDowncast(closeButtonRef, to: AXUIElement.self)
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }

    /// Minimizes a specific window.
    @discardableResult
    public func minimize(window: WindowInfo, axElement: AXUIElement?) -> Bool {
        guard let axWin = axElement ?? lookupAXElement(for: window) else { return false }
        return AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Hides the owning application.
    @discardableResult
    public func hideApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.hide()
    }

    /// Requests graceful termination of the owning application.
    @discardableResult
    public func quitApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.terminate()
    }

    private func lookupAXElement(for window: WindowInfo) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else {
            return nil
        }
        for axWin in axWindows {
            if PrivateAPIs.windowID(for: axWin) == window.id {
                return axWin
            }
        }
        return nil
    }
}
