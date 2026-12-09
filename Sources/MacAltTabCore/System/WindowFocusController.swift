import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

private struct SendableAXWindow: @unchecked Sendable {
    let element: AXUIElement
}

/// Performs window focus, unminimize, close, minimize, hide, and quit actions for individual windows.
/// All cross-process Accessibility IPC during `focus()` runs off `@MainActor` on a dedicated serial
/// queue guarded by a monotonic generation counter so slow/hung target apps can never stall the
/// main RunLoop (or `CGEventTap`) and rapid consecutive switches never race.
@MainActor
public final class WindowFocusController {
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let axFocusQueue = DispatchQueue(
        label: "com.local.MacAltTab.ax-focus-worker",
        qos: .userInteractive
    )
    private let focusGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    public init() {}

    /// Focuses a specific window without dragging unrelated windows of the same application to the front.
    /// Supports same-app multi-window switching, unminimizing, unhiding, and cross-Space transitions
    /// with ZERO synchronous cross-process AX IPC on `@MainActor`.
    public func focus(window: WindowInfo, axElement: AXUIElement?) {
        let generation = focusGeneration.withLock { current -> UInt64 in
            current &+= 1
            return current
        }

        if window.pid == selfPID {
            focusSelfWindow(window)
            return
        }

        let app = NSRunningApplication(processIdentifier: window.pid)

        // 1. Unhide app immediately if hidden
        if let app, app.isHidden {
            app.unhide()
        }

        // 2. For non-minimized windows, issue SkyLight per-window focus immediately on the critical path
        //    (sub-millisecond WindowServer IPC; handles cross-Space transitions & single-window z-order).
        let focusedViaSLPS = window.isMinimized
            ? false
            : PrivateAPIs.focusSpecificWindow(pid: window.pid, windowID: window.id)

        // 3. Offload all cross-process AX reinforcement (and unminimize / fallback activation) off @MainActor
        //    so a sluggish Electron/Chrome/IDE target can never stall CGEventTap.
        let wrappedAX = axElement.map { SendableAXWindow(element: $0) }
        let selfPID = self.selfPID
        let generationLock = self.focusGeneration

        axFocusQueue.async {
            func isCurrent() -> Bool {
                generationLock.withLock { $0 == generation }
            }

            guard isCurrent() else { return }

            let resolvedAX = wrappedAX?.element ?? Self.lookupAXElement(for: window, selfPID: selfPID)
            guard isCurrent() else { return }

            if let axWin = resolvedAX {
                AXUIElementSetMessagingTimeout(axWin, 0.08)
            }

            var slpsSucceeded = focusedViaSLPS

            // Unminimize first off-main if needed, then focus via SkyLight SLPS
            if window.isMinimized {
                if let axWin = resolvedAX {
                    AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                guard isCurrent() else { return }
                slpsSucceeded = PrivateAPIs.focusSpecificWindow(pid: window.pid, windowID: window.id)
            }

            guard isCurrent() else { return }

            // Reinforce with Accessibility main/focused + raise
            if let axWin = resolvedAX {
                AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                guard isCurrent() else { return }
                AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                guard isCurrent() else { return }
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            }

            // Fallback to NSRunningApplication.activate if SkyLight call did not succeed or app was hidden/minimized
            if (!slpsSucceeded || window.isMinimized || window.isHidden), isCurrent() {
                let targetApp = NSRunningApplication(processIdentifier: window.pid)
                targetApp?.activate(options: [])
                if let axWin = resolvedAX, isCurrent() {
                    AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                }
            }
        }
    }

    /// Closes a specific window via its AXCloseButton (equivalent to clicking the red close button),
    /// or directly via AppKit for in-process windows to avoid self-AX IPC deadlocks.
    @discardableResult
    public func close(window: WindowInfo, axElement: AXUIElement?) -> Bool {
        if window.pid == selfPID {
            guard let nsWin = selfWindow(for: window.id) else { return false }
            nsWin.performClose(nil)
            return true
        }

        guard let axWin = axElement ?? Self.lookupAXElement(for: window, selfPID: selfPID) else { return false }
        AXUIElementSetMessagingTimeout(axWin, 0.08)
        var closeButtonRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute as CFString, &closeButtonRef) == .success,
              let closeButtonRef,
              CFGetTypeID(closeButtonRef) == AXUIElementGetTypeID() else {
            return false
        }
        let closeButton = unsafeDowncast(closeButtonRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(closeButton, 0.08)
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }

    /// Minimizes a specific window.
    @discardableResult
    public func minimize(window: WindowInfo, axElement: AXUIElement?) -> Bool {
        if window.pid == selfPID {
            guard let nsWin = selfWindow(for: window.id) else { return false }
            nsWin.miniaturize(nil)
            return true
        }

        guard let axWin = axElement ?? Self.lookupAXElement(for: window, selfPID: selfPID) else { return false }
        AXUIElementSetMessagingTimeout(axWin, 0.08)
        return AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Hides the owning application.
    @discardableResult
    public func hideApp(pid: pid_t) -> Bool {
        if pid == selfPID {
            guard let app = NSApp else { return false }
            app.hide(nil)
            return true
        }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.hide()
    }

    /// Requests graceful termination of the owning application.
    @discardableResult
    public func quitApp(pid: pid_t) -> Bool {
        if pid == selfPID {
            guard let app = NSApp else { return false }
            app.terminate(nil)
            return true
        }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.terminate()
    }

    private func selfWindow(for windowID: CGWindowID) -> NSWindow? {
        NSApp?.windows.first { $0.windowNumber == Int(windowID) }
    }

    private func focusSelfWindow(_ window: WindowInfo) {
        guard let app = NSApp else { return }
        let nsWin = selfWindow(for: window.id)

        if app.isHidden {
            app.unhide(nil)
        }
        if let nsWin, nsWin.isMiniaturized {
            nsWin.deminiaturize(nil)
        }
        if !window.isOnActiveSpace {
            _ = PrivateAPIs.focusSpecificWindow(pid: window.pid, windowID: window.id)
        }
        app.activate(ignoringOtherApps: true)
        nsWin?.makeKeyAndOrderFront(nil)
    }

    private nonisolated static func lookupAXElement(for window: WindowInfo, selfPID: pid_t) -> AXUIElement? {
        guard window.pid != selfPID else { return nil }
        let appEl = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.10)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
           let axWindows = value as? [AXUIElement] {
            for axWin in axWindows {
                if PrivateAPIs.windowID(for: axWin) == window.id {
                    return axWin
                }
            }
        }

        // Cross-Space fallback: kAXWindowsAttribute frequently omits windows on inactive Spaces.
        if !window.isOnActiveSpace {
            return PrivateAPIs.findAXWindowViaRemoteToken(pid: window.pid, windowID: window.id)
        }
        return nil
    }
}
