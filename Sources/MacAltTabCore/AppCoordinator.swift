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
    private var cachedSnapshot: DiscoveredWindows?
    private var cachedAXElements: [CGWindowID: AXUIElement] = [:]
    private var appIconCache: [pid_t: NSImage] = [:]
    private var backgroundDiscoveryTask: Task<Void, Never>?
    private var activeSessionDiscoveryTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var supplementalThumbnailTask: Task<Void, Never>?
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
            self.scheduleBackgroundDiscoveryRefresh(delayMs: 0)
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

        // Warm up initial window snapshot, app icons, MRU order, and live thumbnails asynchronously
        Task { [weak self] in
            guard let self else { return }
            let initial = await self.discovery.discoverAsync(
                includeMinimized: self.preferences.includeMinimized,
                includeAllSpaces: self.preferences.includeAllSpaces
            )
            self.cachedSnapshot = initial
            let seeded = self.mruTracker.sort(
                windows: initial.windows,
                minimizedAtEnd: self.preferences.minimizedAtEnd,
                activeWindowID: initial.activeWindowID
            )
            for win in seeded {
                _ = self.iconForApp(pid: win.pid)
            }
            if self.preferences.showThumbnails {
                self.thumbnailProvider.warmUp(windowIDs: seeded.map(\.id))
            }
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
        backgroundDiscoveryTask?.cancel()
        backgroundDiscoveryTask = nil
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

        observerManager.onWindowsChanged = { [weak self] in
            guard let self, !self.session.isActive else { return }
            self.scheduleBackgroundDiscoveryRefresh(delayMs: 150)
        }

        observerManager.onAppTerminated = { [weak self] pid in
            self?.appIconCache.removeValue(forKey: pid)
        }

        viewModel.onCommitIndex = { [weak self] index in
            guard let self, self.session.isActive else { return }
            guard self.session.select(index: index) != nil else { return }
            self.commitSession()
        }

        viewModel.onCloseIndex = { [weak self] index in
            self?.closeWindow(at: index)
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

        preferences.$includeMinimized
            .dropFirst()
            .sink { [weak self] _ in
                self?.scheduleBackgroundDiscoveryRefresh(delayMs: 50)
            }
            .store(in: &cancellables)

        preferences.$includeAllSpaces
            .dropFirst()
            .sink { [weak self] _ in
                self?.scheduleBackgroundDiscoveryRefresh(delayMs: 50)
            }
            .store(in: &cancellables)
    }

    // MARK: - Action Handling

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .triggerOrCycle(let direction):
            if !session.isActive {
                beginSession(direction: direction)
            } else {
                _ = session.cycle(direction)
                viewModel.selectedIndex = session.selectedIndex
                panelController.suppressPointerHover()
            }

        case .navigate(let navDir):
            guard session.isActive else { return }
            _ = session.navigate(navDir, columns: viewModel.columns)
            viewModel.selectedIndex = session.selectedIndex
            panelController.suppressPointerHover()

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
        beginSession(direction: .forward)
    }

    private func beginSession(direction: SwitchDirection) {
        // Fast path: reconcile cached AX snapshot against live CGWindowList with ZERO cross-process AX IPC
        // so the floating HUD appears on the very next frame (~2-5ms).
        let fast = discovery.fastReconcile(
            cached: cachedSnapshot,
            includeMinimized: preferences.includeMinimized,
            includeAllSpaces: preferences.includeAllSpaces,
            mruHeadWindowID: mruTracker.snapshot.first
        )
        cachedAXElements = fast.axElements

        let ordered = mruTracker.sort(
            windows: fast.windows,
            minimizedAtEnd: preferences.minimizedAtEnd,
            activeWindowID: fast.activeWindowID
        )

        guard !ordered.isEmpty else {
            interceptor.isSwitcherActive = false
            scheduleBackgroundDiscoveryRefresh(delayMs: 0)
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
        viewModel.clearHoverState()
        viewModel.columns = columns
        viewModel.cardSize = preferences.cardSize
        viewModel.showThumbnails = preferences.showThumbnails
        viewModel.triggerSymbol = preferences.triggerModifier.symbol

        panelController.show(on: preferences.screenTarget)

        // Refresh live thumbnails asynchronously
        thumbnailTask?.cancel()
        supplementalThumbnailTask?.cancel()
        supplementalThumbnailTask = nil
        if preferences.showThumbnails {
            let idsToCapture = ordered.map(\.id)
            thumbnailTask = thumbnailProvider.refreshThumbnails(for: idsToCapture) { [weak self] wid, image in
                self?.viewModel.updateThumbnail(image, for: wid)
            }
        }

        // Run full parallel batched AX discovery off the main thread to refresh titles,
        // newly minimized/off-space windows, and AXUIElement handles without blocking HUD appearance.
        activeSessionDiscoveryTask?.cancel()
        let includeMinimized = preferences.includeMinimized
        let includeAllSpaces = preferences.includeAllSpaces
        activeSessionDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            let refreshed = await self.discovery.discoverAsync(
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            )
            guard !Task.isCancelled else { return }
            self.reconcileActiveSession(with: refreshed)
        }
    }

    private func reconcileActiveSession(with refreshed: DiscoveredWindows) {
        cachedSnapshot = refreshed
        guard session.isActive else { return }

        cachedAXElements = refreshed.axElements
        let ordered = mruTracker.sort(
            windows: refreshed.windows,
            minimizedAtEnd: preferences.minimizedAtEnd,
            activeWindowID: nil
        )

        if ordered.isEmpty {
            cancelSession()
            return
        }

        let previousItems = viewModel.items
        let previousInfos = previousItems.map(\.info)
        let changed = previousInfos.count != ordered.count
            || zip(previousInfos, ordered).contains { lhs, rhs in
                lhs.id != rhs.id
                    || lhs.title != rhs.title
                    || lhs.appName != rhs.appName
                    || lhs.isMinimized != rhs.isMinimized
                    || lhs.isHidden != rhs.isHidden
                    || lhs.isOnActiveSpace != rhs.isOnActiveSpace
                    || lhs.isFullscreen != rhs.isFullscreen
            }

        guard changed else { return }

        let existingIDs = Set(previousInfos.map(\.id))
        let existingThumbs: [CGWindowID: NSImage] = Dictionary(
            uniqueKeysWithValues: previousItems.compactMap { item in
                item.thumbnail.map { (item.id, $0) }
            }
        )

        session.reconcile(windows: ordered)
        guard session.isActive else {
            cancelSession()
            return
        }

        let newItems: [SwitcherWindowItem] = ordered.map { win in
            let icon = iconForApp(pid: win.pid)
            let thumb = preferences.showThumbnails
                ? (existingThumbs[win.id] ?? thumbnailProvider.cachedThumbnail(for: win.id))
                : nil
            return SwitcherWindowItem(info: win, appIcon: icon, thumbnail: thumb)
        }

        let countChanged = newItems.count != previousItems.count
        viewModel.items = newItems
        viewModel.selectedIndex = session.selectedIndex

        if countChanged {
            viewModel.columns = panelController.computeColumns(
                itemCount: newItems.count,
                screenTarget: preferences.screenTarget,
                cardSize: preferences.cardSize
            )
            panelController.resizeIfVisible(on: preferences.screenTarget)
        }

        if preferences.showThumbnails {
            let newlyAddedIDs = ordered.map(\.id).filter { !existingIDs.contains($0) }
            if !newlyAddedIDs.isEmpty {
                supplementalThumbnailTask?.cancel()
                supplementalThumbnailTask = thumbnailProvider.refreshThumbnails(for: newlyAddedIDs) { [weak self] wid, image in
                    self?.viewModel.updateThumbnail(image, for: wid)
                }
            }
        }
    }

    private func scheduleBackgroundDiscoveryRefresh(delayMs: Int) {
        backgroundDiscoveryTask?.cancel()
        let includeMinimized = preferences.includeMinimized
        let includeAllSpaces = preferences.includeAllSpaces
        backgroundDiscoveryTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self, !self.session.isActive else { return }
            let snapshot = await self.discovery.discoverAsync(
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            )
            guard !Task.isCancelled else { return }
            self.cachedSnapshot = snapshot
            for win in snapshot.windows {
                _ = self.iconForApp(pid: win.pid)
            }
        }
    }

    private func commitSession() {
        activeSessionDiscoveryTask?.cancel()
        activeSessionDiscoveryTask = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        supplementalThumbnailTask?.cancel()
        supplementalThumbnailTask = nil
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
        scheduleBackgroundDiscoveryRefresh(delayMs: 180)
    }

    private func cancelSession() {
        activeSessionDiscoveryTask?.cancel()
        activeSessionDiscoveryTask = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        supplementalThumbnailTask?.cancel()
        supplementalThumbnailTask = nil
        panelController.hide()
        session.cancel()
        cachedAXElements.removeAll()
        interceptor.isSwitcherActive = false
        scheduleBackgroundDiscoveryRefresh(delayMs: 180)
    }

    private func closeSelectedWindow() {
        closeWindow(at: session.selectedIndex)
    }

    private func closeWindow(at index: Int) {
        guard session.isActive, session.windows.indices.contains(index) else { return }
        let target = session.windows[index]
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
        if let cached = appIconCache[pid] {
            return cached
        }
        if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
            appIconCache[pid] = icon
            return icon
        }
        return NSWorkspace.shared.icon(for: .application)
    }
}
