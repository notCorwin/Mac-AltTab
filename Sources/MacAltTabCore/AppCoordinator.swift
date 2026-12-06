import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

public extension Notification.Name {
    static let macAltTabReopenSettings = Notification.Name("com.local.MacAltTab.reopenSettings")
}

/// Top-level coordinator connecting hotkey interception, window discovery, MRU tracking,
/// live thumbnails, floating HUD UI, and per-window focusing.
@MainActor
public final class AppCoordinator {
    public let preferences: AppPreferences
    public let permissions: PermissionManager
    public let mruTracker: MRUTracker
    public let discovery: WindowDiscovery
    public let focusController: WindowFocusController
    public let observerManager: WindowObserverManager
    public let thumbnailProvider: ThumbnailProvider
    public let interceptor: HotkeyInterceptor
    public let viewModel: SwitcherViewModel
    public let panelController: SwitcherPanelController
    public let preferencesWindow: PreferencesWindowController
    public let statusBarController: StatusBarController

    private var session = SwitcherSession()
    private var cachedAXElements: [CGWindowID: AXUIElement] = [:]
    private var pendingShowWorkItem: DispatchWorkItem?
    private var thumbnailTask: Task<Void, Never>?
    private var reopenObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    public init(
        preferences: AppPreferences = .shared,
        permissions: PermissionManager = .shared
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.mruTracker = MRUTracker()
        self.discovery = WindowDiscovery()
        self.focusController = WindowFocusController()
        self.observerManager = WindowObserverManager(mruTracker: mruTracker, discovery: discovery)
        self.thumbnailProvider = ThumbnailProvider()
        self.interceptor = HotkeyInterceptor()
        self.viewModel = SwitcherViewModel()
        self.panelController = SwitcherPanelController(viewModel: viewModel)
        self.preferencesWindow = PreferencesWindowController(preferences: preferences, permissions: permissions)
        self.statusBarController = StatusBarController(preferences: preferences, permissions: permissions)

        wireCallbacks()
        bindPreferences()
    }

    public func start() {
        observerManager.start()

        permissions.onAccessibilityGranted = { [weak self] in
            guard let self else { return }
            self.observerManager.refreshAllObservers()
            _ = self.interceptor.start()
        }
        permissions.startMonitoring()

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: .macAltTabReopenSettings,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.preferencesWindow.show()
            }
        }

        // Seed initial MRU order from current desktop z-order and warm up live thumbnails
        let initial = discovery.discover(
            includeMinimized: preferences.includeMinimized,
            includeAllSpaces: preferences.includeAllSpaces
        )
        let seeded = mruTracker.sort(
            windows: initial.windows,
            minimizedAtEnd: preferences.minimizedAtEnd,
            activeWindowID: initial.activeWindowID
        )
        if preferences.showThumbnails {
            thumbnailProvider.warmUp(windowIDs: seeded.map(\.id))
        }

        if permissions.hasAccessibility {
            _ = interceptor.start()
        } else {
            // Guide first-time user to grant Accessibility permission
            preferencesWindow.show()
        }
    }

    public func stop() {
        cancelSession()
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
            self.reopenObserver = nil
        }
        interceptor.stop()
        observerManager.stop()
        permissions.stopMonitoring()
    }

    public func relaunch() {
        let bundlePath = Bundle.main.bundlePath
        stop()

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.3 && open -n \"\(bundlePath)\""]
        try? task.run()

        NSApp.terminate(nil)
    }

    private func wireCallbacks() {
        interceptor.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        observerManager.onWindowFocused = { [weak self] wid in
            guard let self, self.preferences.showThumbnails, !self.session.isActive else { return }
            self.thumbnailProvider.scheduleProactiveCapture(for: wid)
        }

        viewModel.onSelectIndex = { [weak self] index in
            guard let self, self.session.isActive else { return }
            if self.session.select(index: index) != nil {
                self.viewModel.selectedIndex = self.session.selectedIndex
            }
        }

        viewModel.onCommitIndex = { [weak self] index in
            guard let self, self.session.isActive else { return }
            _ = self.session.select(index: index)
            self.commitSession()
        }

        viewModel.onCloseIndex = { [weak self] index in
            guard let self, self.session.isActive else { return }
            if self.session.select(index: index) != nil {
                self.viewModel.selectedIndex = self.session.selectedIndex
                self.closeSelectedWindow()
            }
        }

        panelController.onOutsideClick = { [weak self] in
            self?.cancelSession()
        }

        statusBarController.onOpenPreferences = { [weak self] in
            self?.preferencesWindow.show()
        }

        statusBarController.onShowSwitcherPreview = { [weak self] in
            self?.openManualSwitcher()
        }

        statusBarController.onRelaunch = { [weak self] in
            self?.relaunch()
        }

        statusBarController.onQuit = { [weak self] in
            self?.stop()
            NSApp.terminate(nil)
        }

        preferencesWindow.onRelaunch = { [weak self] in
            self?.relaunch()
        }

        preferencesWindow.onQuit = { [weak self] in
            self?.stop()
            NSApp.terminate(nil)
        }
    }

    private func bindPreferences() {
        interceptor.isEnabled = preferences.isEnabled
        interceptor.triggerModifier = preferences.triggerModifier

        preferences.$isEnabled
            .sink { [weak self] enabled in
                self?.interceptor.isEnabled = enabled
                if !enabled {
                    self?.cancelSession()
                }
            }
            .store(in: &cancellables)

        preferences.$triggerModifier
            .sink { [weak self] modifier in
                self?.interceptor.triggerModifier = modifier
                self?.viewModel.triggerSymbol = modifier.symbol
            }
            .store(in: &cancellables)

        preferences.$showThumbnails
            .sink { [weak self] enabled in
                if enabled {
                    self?.thumbnailProvider.resetCaptureBlocked()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Action Handling

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .triggerOrCycle(let direction):
            if !session.isActive {
                beginSession(direction: direction, immediateDisplay: false)
            } else {
                _ = session.cycle(direction)
                viewModel.selectedIndex = session.selectedIndex
                showPanelImmediatelyIfNeeded()
            }

        case .navigate(let navDir):
            guard session.isActive else { return }
            _ = session.navigate(navDir, columns: viewModel.columns)
            viewModel.selectedIndex = session.selectedIndex
            showPanelImmediatelyIfNeeded()

        case .commit:
            commitSession()

        case .cancel:
            cancelSession()

        case .closeSelectedWindow:
            closeSelectedWindow()

        case .minimizeSelectedWindow:
            minimizeSelectedWindow()

        case .hideSelectedApp:
            hideSelectedApp()

        case .quitSelectedApp:
            quitSelectedApp()
        }
    }

    private func openManualSwitcher() {
        if session.isActive {
            cancelSession()
            return
        }
        interceptor.isSwitcherActive = true
        beginSession(direction: .forward, immediateDisplay: true)
    }

    private func beginSession(direction: SwitchDirection, immediateDisplay: Bool) {
        let discovered = discovery.discover(
            includeMinimized: preferences.includeMinimized,
            includeAllSpaces: preferences.includeAllSpaces
        )
        cachedAXElements = discovered.axElements

        let ordered = mruTracker.sort(
            windows: discovered.windows,
            minimizedAtEnd: preferences.minimizedAtEnd,
            activeWindowID: discovered.activeWindowID
        )

        guard !ordered.isEmpty else {
            interceptor.isSwitcherActive = false
            return
        }

        _ = session.begin(windows: ordered, direction: direction)

        let items: [SwitcherWindowItem] = ordered.map { win in
            let icon = iconForApp(pid: win.pid)
            let cachedThumb = preferences.showThumbnails ? thumbnailProvider.cachedThumbnail(for: win.id) : nil
            return SwitcherWindowItem(info: win, appIcon: icon, thumbnail: cachedThumb)
        }

        let columns = panelController.computeColumns(
            itemCount: items.count,
            screenTarget: preferences.screenTarget,
            cardSize: preferences.cardSize
        )

        viewModel.items = items
        viewModel.selectedIndex = session.selectedIndex
        viewModel.columns = columns
        viewModel.cardSize = preferences.cardSize
        viewModel.showThumbnails = preferences.showThumbnails
        viewModel.triggerSymbol = preferences.triggerModifier.symbol

        // Refresh live thumbnails asynchronously
        thumbnailTask?.cancel()
        if preferences.showThumbnails {
            let idsToCapture = ordered.map(\.id)
            thumbnailTask = thumbnailProvider.refreshThumbnails(for: idsToCapture) { [weak self] wid, image in
                self?.viewModel.updateThumbnail(image, for: wid)
            }
        }

        // Schedule HUD appearance (allows sub-60ms quick flips without flicker)
        pendingShowWorkItem?.cancel()
        let delayMs = immediateDisplay ? 0 : max(0, preferences.showDelayMs)
        if delayMs == 0 {
            panelController.show(on: preferences.screenTarget)
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.session.isActive else { return }
                self.panelController.show(on: self.preferences.screenTarget)
            }
            pendingShowWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    private func showPanelImmediatelyIfNeeded() {
        pendingShowWorkItem?.cancel()
        pendingShowWorkItem = nil
        if session.isActive && !panelController.isVisible {
            panelController.show(on: preferences.screenTarget)
        }
    }

    private func commitSession() {
        pendingShowWorkItem?.cancel()
        pendingShowWorkItem = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        panelController.hide()
        interceptor.isSwitcherActive = false

        guard let target = session.commit() else { return }
        let axElement = cachedAXElements[target.id]
        cachedAXElements.removeAll()

        mruTracker.recordFocus(windowID: target.id)
        focusController.focus(window: target, axElement: axElement)

        if preferences.showThumbnails {
            thumbnailProvider.scheduleProactiveCapture(for: target.id, delayMs: 320)
        }
    }

    private func cancelSession() {
        pendingShowWorkItem?.cancel()
        pendingShowWorkItem = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        panelController.hide()
        session.cancel()
        cachedAXElements.removeAll()
        interceptor.isSwitcherActive = false
    }

    private func closeSelectedWindow() {
        guard let target = session.selectedWindow else { return }
        if focusController.close(window: target, axElement: cachedAXElements[target.id]) {
            mruTracker.remove(windowID: target.id)
            thumbnailProvider.invalidate(windowID: target.id)
            removeWindowFromActiveSession(id: target.id)
        }
    }

    private func minimizeSelectedWindow() {
        guard let target = session.selectedWindow else { return }
        if focusController.minimize(window: target, axElement: cachedAXElements[target.id]) {
            if !preferences.includeMinimized {
                removeWindowFromActiveSession(id: target.id)
            } else {
                // Mark visually minimized in current HUD
                if let idx = viewModel.items.firstIndex(where: { $0.id == target.id }) {
                    let old = viewModel.items[idx].info
                    let updated = WindowInfo(
                        id: old.id,
                        pid: old.pid,
                        appName: old.appName,
                        bundleIdentifier: old.bundleIdentifier,
                        title: old.title,
                        frame: old.frame,
                        isMinimized: true,
                        isHidden: old.isHidden,
                        isOnActiveSpace: false,
                        isFullscreen: old.isFullscreen
                    )
                    viewModel.items[idx] = SwitcherWindowItem(
                        info: updated,
                        appIcon: viewModel.items[idx].appIcon,
                        thumbnail: viewModel.items[idx].thumbnail
                    )
                }
            }
        }
    }

    private func hideSelectedApp() {
        guard let target = session.selectedWindow else { return }
        if focusController.hideApp(pid: target.pid) {
            let matchingIDs = session.windows.filter { $0.pid == target.pid }.map(\.id)
            for wid in matchingIDs {
                removeWindowFromActiveSession(id: wid)
            }
        }
    }

    private func quitSelectedApp() {
        guard let target = session.selectedWindow else { return }
        if focusController.quitApp(pid: target.pid) {
            let matchingIDs = session.windows.filter { $0.pid == target.pid }.map(\.id)
            for wid in matchingIDs {
                mruTracker.remove(windowID: wid)
                thumbnailProvider.invalidate(windowID: wid)
                removeWindowFromActiveSession(id: wid)
            }
        }
    }

    private func removeWindowFromActiveSession(id: CGWindowID) {
        session.removeWindow(id: id)
        viewModel.items.removeAll { $0.id == id }
        if !session.isActive || viewModel.items.isEmpty {
            cancelSession()
        } else {
            viewModel.selectedIndex = session.selectedIndex
            viewModel.columns = panelController.computeColumns(
                itemCount: viewModel.items.count,
                screenTarget: preferences.screenTarget,
                cardSize: preferences.cardSize
            )
            panelController.resizeIfVisible(on: preferences.screenTarget)
        }
    }

    private func iconForApp(pid: pid_t) -> NSImage {
        if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
            return icon
        }
        return NSWorkspace.shared.icon(for: .application)
    }
}
