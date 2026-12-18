import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import WindowAccess

private struct SendableAXElement: @unchecked Sendable { let element: AXUIElement }
private struct SendableAXObserver: @unchecked Sendable { let observer: AXObserver }

/// Watches macOS app activations, WindowServer notifications, and per-app Accessibility window events
/// to keep MRU window ordering continuously accurate in real time. All cross-process AX IPC runs off `@MainActor`.
@MainActor
public final class WindowObserverManager {
    private let mruTracker: MRUTracker
    private let discovery: WindowDiscovery
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let axWorkerQueue = DispatchQueue(label: "com.local.MacAltTab.ax-observer-worker", qos: .userInitiated)

    private var observers: [pid_t: AXObserver] = [:]
    private var pendingAttachPIDs = Set<pid_t>()
    private var workspaceTokens: [NSObjectProtocol] = []
    private var selfWindowTokens: [NSObjectProtocol] = []
    private var windowServerSubscription: PrivateAPIs.WindowServerNotifySubscription?
    private var windowServerDebounceTask: Task<Void, Never>?
    private var isStarted = false

    public var hasWindowServerNotifications: Bool { windowServerSubscription != nil }

    public var onWindowFocused: ((CGWindowID) -> Void)?
    public var onWindowsChanged: (() -> Void)?
    public var onAppLaunched: ((pid_t) -> Void)?
    public var onAppTerminated: ((pid_t) -> Void)?

    public init(mruTracker: MRUTracker, discovery: WindowDiscovery) {
        self.mruTracker = mruTracker
        self.discovery = discovery
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        let wsNC = NSWorkspace.shared.notificationCenter
        func observeWorkspaceApp(_ name: Notification.Name, handler: @escaping @MainActor (pid_t, Bool) -> Void) {
            workspaceTokens.append(
                wsNC.addObserver(forName: name, object: nil, queue: .main) { note in
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    let pid = app.processIdentifier
                    let isRegular = app.activationPolicy == .regular
                    Task { @MainActor in handler(pid, isRegular) }
                }
            )
        }

        observeWorkspaceApp(NSWorkspace.didActivateApplicationNotification) { [weak self] pid, isRegular in
            self?.handleAppActivated(pid: pid, isRegular: isRegular)
        }
        observeWorkspaceApp(NSWorkspace.didLaunchApplicationNotification) { [weak self] pid, isRegular in
            guard isRegular, let self else { return }
            self.attachObserverAsync(to: pid)
            self.onAppLaunched?(pid)
            self.onWindowsChanged?()
        }
        observeWorkspaceApp(NSWorkspace.didTerminateApplicationNotification) { [weak self] pid, _ in
            guard let self else { return }
            self.detachObserver(for: pid)
            self.onAppTerminated?(pid)
            self.onWindowsChanged?()
        }

        for name in [
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ] {
            workspaceTokens.append(wsNC.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.onWindowsChanged?() }
            })
        }

        windowServerSubscription = PrivateAPIs.registerWindowServerNotifications { [weak self] _ in
            self?.handleWindowServerCoalescedEvent()
        }

        // Observe in-process standard NSWindow lifecycle via NotificationCenter instead of AXObserver.
        let localNC = NotificationCenter.default
        func observeSelfWindows(_ names: [Notification.Name], handler: @escaping @MainActor (NSWindow) -> Void) {
            for name in names {
                selfWindowTokens.append(localNC.addObserver(forName: name, object: nil, queue: .main) { note in
                    nonisolated(unsafe) let object = note.object
                    MainActor.assumeIsolated {
                        guard let win = object as? NSWindow else { return }
                        handler(win)
                    }
                })
            }
        }

        observeSelfWindows([
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didDeminiaturizeNotification
        ]) { [weak self] win in
            guard let self, self.isStarted, WindowDiscovery.isSwitchableSelfWindow(win) else { return }
            self.recordFocusedWindow(CGWindowID(win.windowNumber), notifyCallbacks: true)
            self.onWindowsChanged?()
        }
        observeSelfWindows([NSWindow.willCloseNotification]) { [weak self] win in
            guard let self, self.isStarted, WindowDiscovery.isSwitchableSelfWindow(win) else { return }
            self.mruTracker.remove(windowID: CGWindowID(win.windowNumber))
            self.onWindowsChanged?()
        }
        observeSelfWindows([
            NSWindow.didMiniaturizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]) { [weak self] win in
            guard let self, self.isStarted, WindowDiscovery.isSwitchableSelfWindow(win) else { return }
            self.onWindowsChanged?()
        }

        refreshAllObservers()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        pendingAttachPIDs.removeAll()
        windowServerDebounceTask?.cancel(); windowServerDebounceTask = nil
        windowServerSubscription?.invalidate(); windowServerSubscription = nil

        let wsNC = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { wsNC.removeObserver($0) }
        workspaceTokens.removeAll()

        let localNC = NotificationCenter.default
        selfWindowTokens.forEach { localNC.removeObserver($0) }
        selfWindowTokens.removeAll()

        for pid in Array(observers.keys) { detachObserver(for: pid) }
    }

    /// Re-attaches AXObservers for all currently running regular apps (call after Accessibility is granted).
    public func refreshAllObservers() {
        guard AXWindow.isTrusted() else { return }

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            if pid != selfPID && observers[pid] == nil {
                attachObserverAsync(to: pid)
            }
        }

        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            if frontPID == selfPID {
                if let win = activeSwitchableSelfWindow() {
                    recordFocusedWindow(CGWindowID(win.windowNumber), notifyCallbacks: false)
                }
            } else {
                resolveFocusedWindowOffMain(for: frontPID, notifyCallbacks: false)
            }
        }
    }

    private func handleAppActivated(pid: pid_t, isRegular: Bool) {
        if pid == selfPID {
            if let win = activeSwitchableSelfWindow() {
                recordFocusedWindow(CGWindowID(win.windowNumber), notifyCallbacks: true)
            }
            onWindowsChanged?()
            return
        }
        guard isRegular else { return }
        if observers[pid] == nil, AXWindow.isTrusted() {
            attachObserverAsync(to: pid)
        }
        resolveFocusedWindowOffMain(for: pid, notifyCallbacks: true)
        onWindowsChanged?()
    }

    private func activeSwitchableSelfWindow() -> NSWindow? {
        guard let app = NSApp else { return nil }
        let isActive: (NSWindow) -> Bool = { WindowDiscovery.isSwitchableSelfWindow($0) && $0.isVisible && !$0.isMiniaturized }
        return [app.keyWindow, app.mainWindow].compactMap { $0 }.first(where: isActive)
            ?? app.windows.first(where: isActive)
    }

    private func handleWindowServerCoalescedEvent() {
        guard isStarted, windowServerDebounceTask == nil else { return }
        windowServerDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self else { return }
            self.windowServerDebounceTask = nil
            guard self.isStarted else { return }
            self.onWindowsChanged?()
        }
    }

    private func resolveFocusedWindowOffMain(for pid: pid_t, notifyCallbacks: Bool) {
        let discovery = self.discovery
        axWorkerQueue.async { [weak self] in
            guard let wid = discovery.focusedWindowID(for: pid) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.recordFocusedWindow(wid, notifyCallbacks: notifyCallbacks)
            }
        }
    }

    private func recordFocusedWindow(_ wid: CGWindowID, notifyCallbacks: Bool) {
        mruTracker.recordFocus(windowID: wid)
        if notifyCallbacks { onWindowFocused?(wid) }
    }

    private static let observedAXNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXUIElementDestroyedNotification
    ]

    private func attachObserverAsync(to pid: pid_t) {
        guard isStarted, AXWindow.isTrusted(), pid != selfPID,
              observers[pid] == nil, !pendingAttachPIDs.contains(pid) else { return }

        pendingAttachPIDs.insert(pid)
        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        let notifications = Self.observedAXNotifications

        axWorkerQueue.async { [weak self] in
            var observer: AXObserver?
            let refcon = UnsafeMutableRawPointer(bitPattern: refconBits)
            guard AXObserverCreate(pid, axObserverCallback, &observer) == .success, let observer else {
                Task { @MainActor [weak self] in self?.pendingAttachPIDs.remove(pid) }
                return
            }

            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.06)
            for name in notifications {
                AXObserverAddNotification(observer, appEl, name as CFString, refcon)
            }

            let wrapped = SendableAXObserver(observer: observer)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingAttachPIDs.remove(pid)
                guard self.isStarted, self.observers[pid] == nil else { return }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(wrapped.observer), .defaultMode)
                self.observers[pid] = wrapped.observer
            }
        }
    }

    private func detachObserver(for pid: pid_t) {
        pendingAttachPIDs.remove(pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        let wrapped = SendableAXObserver(observer: observer)
        let notifications = Self.observedAXNotifications
        axWorkerQueue.async {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.04)
            for name in notifications {
                AXObserverRemoveNotification(wrapped.observer, appEl, name as CFString)
            }
        }
    }

    fileprivate func enqueueAXEvent(wrapped: SendableAXElement, notification: String) {
        let discovery = self.discovery
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let selfPID = self.selfPID
        let isFocus = notification == kAXFocusedWindowChangedNotification || notification == kAXMainWindowChangedNotification

        axWorkerQueue.async { [weak self] in
            var wid = PrivateAPIs.windowID(for: wrapped.element)
            if wid == nil && isFocus, let frontPID, frontPID != selfPID {
                wid = discovery.focusedWindowID(for: frontPID)
            }
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                if let wid {
                    if isFocus {
                        self.recordFocusedWindow(wid, notifyCallbacks: true)
                    } else if notification == kAXUIElementDestroyedNotification {
                        self.mruTracker.remove(windowID: wid)
                    }
                }
                self.onWindowsChanged?()
            }
        }
    }
}

private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let manager = Unmanaged<WindowObserverManager>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    let wrapped = SendableAXElement(element: element)
    MainActor.assumeIsolated {
        manager.enqueueAXEvent(wrapped: wrapped, notification: name)
    }
}
