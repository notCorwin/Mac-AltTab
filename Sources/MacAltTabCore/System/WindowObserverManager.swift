import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

private struct SendableAXElement: @unchecked Sendable {
    let element: AXUIElement
}

private struct SendableAXObserver: @unchecked Sendable {
    let observer: AXObserver
}

/// Watches macOS app activations and per-app Accessibility window notifications
/// to keep MRU window ordering continuously accurate in real time.
/// All cross-process AX IPC runs off `@MainActor` so the main RunLoop (and CGEventTap)
/// is never blocked by slow/unresponsive applications.
@MainActor
public final class WindowObserverManager {
    private let mruTracker: MRUTracker
    private let discovery: WindowDiscovery
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let axWorkerQueue = DispatchQueue(
        label: "com.local.MacAltTab.ax-observer-worker",
        qos: .userInitiated
    )

    private var observers: [pid_t: AXObserver] = [:]
    private var pendingAttachPIDs = Set<pid_t>()
    private var workspaceTokens: [NSObjectProtocol] = []
    private var selfWindowTokens: [NSObjectProtocol] = []
    private var windowServerSubscription: PrivateAPIs.WindowServerNotifySubscription?
    private var windowServerDebounceTask: Task<Void, Never>?
    private var isStarted = false
    private var lastFocusedWindowID: CGWindowID?

    /// Returns whether low-level SkyLight WindowServer notifications are actively subscribed.
    public var hasWindowServerNotifications: Bool {
        windowServerSubscription != nil
    }

    /// Called whenever a regular window becomes focused so subscribers can proactively snapshot it.
    public var onWindowFocused: ((CGWindowID) -> Void)?

    /// Called when focus moves away from a previously focused window so subscribers can snapshot its final state.
    public var onWindowBlurred: ((CGWindowID) -> Void)?

    /// Called when the set or state of regular windows likely changed (for background cache refresh).
    public var onWindowsChanged: (() -> Void)?

    /// Called when a regular application launches so per-PID resources (e.g. icons) can be pre-warmed.
    public var onAppLaunched: ((pid_t) -> Void)?

    /// Called when a regular application terminates so cached per-PID resources (e.g. icons) can be evicted.
    public var onAppTerminated: ((pid_t) -> Void)?

    public init(mruTracker: MRUTracker, discovery: WindowDiscovery) {
        self.mruTracker = mruTracker
        self.discovery = discovery
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        let nc = NSWorkspace.shared.notificationCenter

        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                let isRegular = app.activationPolicy == .regular
                Task { @MainActor [weak self] in
                    self?.handleAppActivated(pid: pid, isRegular: isRegular)
                }
            }
        )

        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                let isRegular = app.activationPolicy == .regular
                Task { @MainActor [weak self] in
                    if isRegular {
                        self?.attachObserverAsync(to: pid)
                        self?.onAppLaunched?(pid)
                        self?.onWindowsChanged?()
                    }
                }
            }
        )

        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                Task { @MainActor [weak self] in
                    self?.detachObserver(for: pid)
                    self?.onAppTerminated?(pid)
                    self?.onWindowsChanged?()
                }
            }
        )

        for name in [
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ] {
            workspaceTokens.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.onWindowsChanged?()
                    }
                }
            )
        }

        // Subscribe to WindowServer SkyLight notifications (coalesced via DispatchSourceUserDataOr
        // + 80ms debounce) so window lifecycle/order/Space changes trigger immediate cache refresh
        // without 1Hz background polling.
        windowServerSubscription = PrivateAPIs.registerWindowServerNotifications { [weak self] _ in
            self?.handleWindowServerCoalescedEvent()
        }

        // Observe in-process standard NSWindow lifecycle via NotificationCenter instead of AXObserver
        // so we never invoke cross-process AX IPC against our own main thread.
        let localNC = NotificationCenter.default
        let focusNotifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in focusNotifications {
            selfWindowTokens.append(
                localNC.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    nonisolated(unsafe) let object = note.object
                    MainActor.assumeIsolated {
                        guard let win = object as? NSWindow else { return }
                        self?.handleSelfWindowFocused(win)
                    }
                }
            )
        }

        selfWindowTokens.append(
            localNC.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated {
                    guard let win = object as? NSWindow else { return }
                    self?.handleSelfWindowClosed(win)
                }
            }
        )

        let stateNotifications: [Notification.Name] = [
            NSWindow.didMiniaturizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]
        for name in stateNotifications {
            selfWindowTokens.append(
                localNC.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    nonisolated(unsafe) let object = note.object
                    MainActor.assumeIsolated {
                        guard let win = object as? NSWindow else { return }
                        self?.handleSelfWindowStateChanged(win)
                    }
                }
            )
        }

        refreshAllObservers()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        pendingAttachPIDs.removeAll()
        windowServerDebounceTask?.cancel()
        windowServerDebounceTask = nil
        windowServerSubscription?.invalidate()
        windowServerSubscription = nil

        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
        }
        workspaceTokens.removeAll()

        let localNC = NotificationCenter.default
        for token in selfWindowTokens {
            localNC.removeObserver(token)
        }
        selfWindowTokens.removeAll()

        for pid in Array(observers.keys) {
            detachObserver(for: pid)
        }
    }

    /// Re-attaches AXObservers for all currently running regular apps (call after Accessibility is granted).
    public func refreshAllObservers() {
        guard AXIsProcessTrusted() else { return }

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            if pid != selfPID && observers[pid] == nil {
                attachObserverAsync(to: pid)
            }
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let frontPID {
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
        if observers[pid] == nil, AXIsProcessTrusted() {
            attachObserverAsync(to: pid)
        }
        resolveFocusedWindowOffMain(for: pid, notifyCallbacks: true)
        onWindowsChanged?()
    }

    private func activeSwitchableSelfWindow() -> NSWindow? {
        guard let app = NSApp else { return nil }
        for candidate in [app.keyWindow, app.mainWindow] {
            if let win = candidate,
               WindowDiscovery.isSwitchableSelfWindow(win),
               win.isVisible,
               !win.isMiniaturized {
                return win
            }
        }
        return app.windows.first {
            WindowDiscovery.isSwitchableSelfWindow($0) && $0.isVisible && !$0.isMiniaturized
        }
    }

    private func handleSelfWindowFocused(_ window: NSWindow) {
        guard isStarted, WindowDiscovery.isSwitchableSelfWindow(window) else { return }
        let wid = CGWindowID(window.windowNumber)
        recordFocusedWindow(wid, notifyCallbacks: true)
        onWindowsChanged?()
    }

    private func handleSelfWindowClosed(_ window: NSWindow) {
        guard isStarted, WindowDiscovery.isSwitchableSelfWindow(window) else { return }
        let wid = CGWindowID(window.windowNumber)
        mruTracker.remove(windowID: wid)
        if lastFocusedWindowID == wid {
            lastFocusedWindowID = nil
        }
        onWindowsChanged?()
    }

    private func handleSelfWindowStateChanged(_ window: NSWindow) {
        guard isStarted, WindowDiscovery.isSwitchableSelfWindow(window) else { return }
        onWindowsChanged?()
    }

    private func handleWindowServerCoalescedEvent() {
        guard isStarted else { return }
        // Coalesce rapid WindowServer bursts (e.g. animations / multi-window reorder) into a single
        // metadata refresh so event-driven updates never cause CPU spikes.
        guard windowServerDebounceTask == nil else { return }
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
        let previous = lastFocusedWindowID
        lastFocusedWindowID = wid
        mruTracker.recordFocus(windowID: wid)
        if notifyCallbacks {
            if let previous, previous != wid {
                onWindowBlurred?(previous)
            }
            onWindowFocused?(wid)
        }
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
        guard isStarted,
              AXIsProcessTrusted(),
              pid != selfPID,
              observers[pid] == nil,
              !pendingAttachPIDs.contains(pid) else {
            return
        }

        pendingAttachPIDs.insert(pid)
        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        let notifications = Self.observedAXNotifications

        axWorkerQueue.async { [weak self] in
            var observer: AXObserver?
            let refcon = UnsafeMutableRawPointer(bitPattern: refconBits)
            let result = AXObserverCreate(pid, axObserverCallback, &observer)
            guard result == .success, let observer else {
                Task { @MainActor [weak self] in
                    self?.pendingAttachPIDs.remove(pid)
                }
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
                CFRunLoopAddSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(wrapped.observer),
                    .defaultMode
                )
                self.observers[pid] = wrapped.observer
            }
        }
    }

    private func detachObserver(for pid: pid_t) {
        pendingAttachPIDs.remove(pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )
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
        let isFocusNotification =
            notification == kAXFocusedWindowChangedNotification ||
            notification == kAXMainWindowChangedNotification

        // Resolve CGWindowID off the main thread so slow AX servers never stall CGEventTap.
        axWorkerQueue.async { [weak self] in
            var wid = PrivateAPIs.windowID(for: wrapped.element)
            if wid == nil && isFocusNotification, let frontPID, frontPID != selfPID {
                wid = discovery.focusedWindowID(for: frontPID)
            }
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.handleResolvedAXEvent(windowID: wid, notification: notification)
            }
        }
    }

    private func handleResolvedAXEvent(windowID: CGWindowID?, notification: String) {
        if notification == kAXFocusedWindowChangedNotification || notification == kAXMainWindowChangedNotification {
            if let wid = windowID {
                recordFocusedWindow(wid, notifyCallbacks: true)
            }
        } else if notification == kAXUIElementDestroyedNotification {
            if let wid = windowID {
                mruTracker.remove(windowID: wid)
                if lastFocusedWindowID == wid {
                    lastFocusedWindowID = nil
                }
            }
        }
        onWindowsChanged?()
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
