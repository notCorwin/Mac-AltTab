import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Watches macOS app activations and per-app Accessibility window notifications
/// to keep MRU window ordering continuously accurate in real time.
@MainActor
public final class WindowObserverManager {
    private let mruTracker: MRUTracker
    private let discovery: WindowDiscovery
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    private var observers: [pid_t: AXObserver] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    private var isStarted = false

    /// Called whenever a regular window becomes focused so subscribers can proactively snapshot it.
    public var onWindowFocused: ((CGWindowID) -> Void)?

    /// Called when the set or state of regular windows likely changed (for background cache refresh).
    public var onWindowsChanged: (() -> Void)?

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
                        self?.attachObserver(to: pid)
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

        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            workspaceTokens.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.onWindowsChanged?()
                    }
                }
            )
        }

        refreshAllObservers()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false

        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
        }
        workspaceTokens.removeAll()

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
                attachObserver(to: pid)
            }
        }

        if let currentID = discovery.currentFocusedWindowID() {
            mruTracker.recordFocus(windowID: currentID)
        }
    }

    private func handleAppActivated(pid: pid_t, isRegular: Bool) {
        guard pid != selfPID, isRegular else { return }
        if observers[pid] == nil, AXIsProcessTrusted() {
            attachObserver(to: pid)
        }
        if let wid = discovery.focusedWindowID(for: pid) {
            mruTracker.recordFocus(windowID: wid)
            onWindowFocused?(wid)
        }
        onWindowsChanged?()
    }

    private static let observedAXNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXUIElementDestroyedNotification
    ]

    private func attachObserver(to pid: pid_t) {
        guard AXIsProcessTrusted(), pid != selfPID, observers[pid] == nil else { return }

        var observer: AXObserver?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let result = AXObserverCreate(pid, axObserverCallback, &observer)
        guard result == .success, let observer else { return }

        let appEl = AXUIElementCreateApplication(pid)
        for name in Self.observedAXNotifications {
            AXObserverAddNotification(observer, appEl, name as CFString, refcon)
        }

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )

        observers[pid] = observer
    }

    private func detachObserver(for pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        let appEl = AXUIElementCreateApplication(pid)
        for name in Self.observedAXNotifications {
            AXObserverRemoveNotification(observer, appEl, name as CFString)
        }
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )
    }

    fileprivate func handleAXEvent(windowID: CGWindowID?, notification: String) {
        if notification == kAXFocusedWindowChangedNotification || notification == kAXMainWindowChangedNotification {
            if let wid = windowID {
                mruTracker.recordFocus(windowID: wid)
                onWindowFocused?(wid)
            } else if let current = discovery.currentFocusedWindowID() {
                mruTracker.recordFocus(windowID: current)
                onWindowFocused?(current)
            }
        } else if notification == kAXUIElementDestroyedNotification {
            if let wid = windowID {
                mruTracker.remove(windowID: wid)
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
    let wid = PrivateAPIs.windowID(for: element)
    MainActor.assumeIsolated {
        manager.handleAXEvent(windowID: wid, notification: name)
    }
}
