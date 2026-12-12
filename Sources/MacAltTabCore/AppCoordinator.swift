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

    private static let activeThumbnailFreshnessMs: Double = 600
    private static let backgroundThumbnailFreshnessMs: Double = 60_000

    private var session = SwitcherSession()
    private var cachedSnapshot: DiscoveredWindows?
    private var preReconcileState = PreReconcileState()
    private var preReconcileTask: Task<Void, Never>?
    private var activeSessionFastReconcileTask: Task<Void, Never>?
    private var activeSessionDiscoveryTask: Task<Void, Never>?
    private var backgroundDiscoveryTask: Task<Void, Never>?
    private var backgroundFreshnessTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var supplementalThumbnailTask: Task<Void, Never>?
    private var cachedAXElements: [CGWindowID: AXUIElement] = [:]
    private var appIconCache: [pid_t: NSImage] = [:]
    private var pendingIconPIDs = Set<pid_t>()
    private let fallbackAppIcon: NSImage = NSWorkspace.shared.icon(for: .application)
    private var reopenObserver: NSObjectProtocol?
    private var responsivenessActivity: NSObjectProtocol?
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

        wireCallbacks()
        bindPreferences()
    }

    public func start() {
        // Prevent macOS App Nap from throttling this background accessory app while allowing idle sleep.
        if responsivenessActivity == nil {
            responsivenessActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Low-latency Cmd+Tab window switcher responsiveness"
            )
        }

        PrivateAPIs.warmUp()
        panelController.warmUp()

        observerManager.start()
        startBackgroundFreshnessKeeper()

        permissions.onAccessibilityGranted = { [weak self] in
            guard let self else { return }
            self.observerManager.refreshAllObservers()
            _ = self.interceptor.start()
            self.scheduleBackgroundDiscoveryRefresh(delayMs: 0)
        }
        permissions.startMonitoring()

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: .macAltTabReopenSettings, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.preferencesWindow.show() }
        }

        // Warm up initial window snapshot, icons, MRU order, and prestaged HUD layout asynchronously.
        Task { [weak self] in
            guard let self else { return }
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            let initial = await self.discovery.discoverAsync(
                includeMinimized: self.preferences.includeMinimized,
                includeHidden: self.preferences.includeHidden,
                includeFullscreen: self.preferences.includeFullscreen,
                includeAllSpaces: self.preferences.includeAllSpaces
            )
            self.recordSnapshot(initial, capturedAtNs: startedAtNs, updateCached: true)
            let seeded = self.mruTracker.sort(
                windows: initial.windows,
                activeWindowID: initial.activeWindowID
            )
            self.warmIconsAsync(for: Array(Set(seeded.map(\.pid))))
            if !self.session.isActive, !seeded.isEmpty {
                let items = seeded.map {
                    SwitcherWindowItem(info: $0, appIcon: self.nonBlockingIconForApp(pid: $0.pid), thumbnail: nil)
                }
                let cols = self.panelController.computeColumns(
                    itemCount: items.count, screenTarget: self.preferences.screenTarget, cardSize: self.preferences.cardSize
                )
                self.panelController.prestageLayout(
                    items: items, columns: cols, cardSize: self.preferences.cardSize,
                    showThumbnails: self.preferences.showThumbnails,
                    triggerSymbol: TriggerModifier.command.symbol, screenTarget: self.preferences.screenTarget
                )
            }
        }

        if permissions.hasAccessibility {
            _ = interceptor.start()
        } else {
            preferencesWindow.show()
        }
    }

    public func stop() {
        cancelSession()
        preReconcileTask?.cancel(); preReconcileTask = nil
        backgroundDiscoveryTask?.cancel(); backgroundDiscoveryTask = nil
        backgroundFreshnessTask?.cancel(); backgroundFreshnessTask = nil
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
            self.reopenObserver = nil
        }
        interceptor.stop()
        observerManager.stop()
        permissions.stopMonitoring()
        if let activity = responsivenessActivity {
            ProcessInfo.processInfo.endActivity(activity)
            responsivenessActivity = nil
        }
    }

    public func relaunch() {
        let bundlePath = Bundle.main.bundlePath
        stop()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.3 && open -n \"$1\"", "--", bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    private func wireCallbacks() {
        interceptor.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }
        interceptor.onTriggerModifierDown = { [weak self] in
            self?.triggerAsyncPreReconcile(minIntervalMs: 120)
        }

        observerManager.onWindowFocused = { [weak self] wid in
            guard let self, !self.session.isActive else { return }
            self.preReconcileState.recordFocusChange(atNs: DispatchTime.now().uptimeNanoseconds)
            self.thumbnailProvider.markWindowActive(wid)
            self.triggerAsyncPreReconcile(minIntervalMs: 60)
        }
        observerManager.onWindowsChanged = { [weak self] in
            guard let self, !self.session.isActive else { return }
            self.preReconcileState.markDirty()
            self.triggerAsyncPreReconcile(force: true)
            self.scheduleBackgroundDiscoveryRefresh(delayMs: 150)
        }
        observerManager.onAppLaunched = { [weak self] pid in
            self?.warmIconsAsync(for: [pid])
        }
        observerManager.onAppTerminated = { [weak self] pid in
            self?.appIconCache.removeValue(forKey: pid)
            self?.pendingIconPIDs.remove(pid)
        }

        viewModel.onCommitIndex = { [weak self] index in
            guard let self, self.session.isActive, self.session.select(index: index) != nil else { return }
            self.commitSession()
        }
        viewModel.onCloseIndex = { [weak self] index in
            self?.closeWindow(at: index)
        }
        panelController.onOutsideClick = { [weak self] in
            self?.cancelSession()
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
        interceptor.isEnabled = true
        interceptor.triggerModifier = .command
        viewModel.triggerSymbol = TriggerModifier.command.symbol

        permissions.$hasAccessibility
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in self?.interceptor.stop() }
            .store(in: &cancellables)

        preferences.$showThumbnails
            .filter { $0 }
            .sink { [weak self] _ in self?.thumbnailProvider.resetCaptureBlocked() }
            .store(in: &cancellables)

        Publishers.MergeMany([
            preferences.$includeAllSpaces.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$includeFullscreen.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$includeMinimized.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$includeHidden.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ])
        .sink { [weak self] in
            guard let self else { return }
            self.preReconcileState.markDirty()
            self.scheduleBackgroundDiscoveryRefresh(delayMs: 50)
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
        case .commit: commitSession()
        case .cancel: cancelSession()
        case .closeSelectedWindow: closeWindow(at: session.selectedIndex)
        case .minimizeSelectedWindow: minimizeSelectedWindow()
        case .hideSelectedApp: hideSelectedApp()
        case .quitSelectedApp: quitSelectedApp()
        }
    }

    // MARK: - Background Metadata Warmth

    private func recordSnapshot(_ snapshot: DiscoveredWindows, capturedAtNs: UInt64, updateCached: Bool) {
        if updateCached { cachedSnapshot = snapshot }
        preReconcileState.store(snapshot, capturedAtNs: capturedAtNs)
        thumbnailProvider.updateStageManagerOffStage(snapshot.stageManagerOffStageWindowIDs)
    }

    private func triggerAsyncPreReconcile(force: Bool = false, minIntervalMs: Double = 120) {
        guard !session.isActive else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard force || preReconcileState.shouldTriggerAsyncRefresh(nowNs: now, minIntervalMs: minIntervalMs) else { return }

        preReconcileTask?.cancel()
        let cached = cachedSnapshot ?? preReconcileState.snapshot
        let includeMinimized = preferences.includeMinimized
        let includeHidden = preferences.includeHidden
        let includeFullscreen = preferences.includeFullscreen
        let includeAllSpaces = preferences.includeAllSpaces
        let mruHead = mruTracker.snapshot.first
        preReconcileTask = Task { [weak self] in
            guard let self else { return }
            let reconciled = await self.discovery.fastReconcileAsync(
                cached: cached,
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces,
                mruHeadWindowID: mruHead
            )
            guard !Task.isCancelled, !self.session.isActive else { return }
            self.recordSnapshot(reconciled, capturedAtNs: now, updateCached: false)
        }
    }

    /// Low-frequency safety-net metadata refresh while the switcher is closed (15s when WindowServer
    /// notifications are active, 1s fallback otherwise). Performs ZERO screen capture.
    private func startBackgroundFreshnessKeeper() {
        backgroundFreshnessTask?.cancel()
        let intervalMs = observerManager.hasWindowServerNotifications ? 15_000 : 1_000
        backgroundFreshnessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled, let self else { break }
                guard !self.session.isActive, let cached = self.cachedSnapshot else { continue }
                let startedAtNs = DispatchTime.now().uptimeNanoseconds
                let reconciled = await self.discovery.fastReconcileAsync(
                    cached: cached,
                    includeMinimized: self.preferences.includeMinimized,
                    includeHidden: self.preferences.includeHidden,
                    includeFullscreen: self.preferences.includeFullscreen,
                    includeAllSpaces: self.preferences.includeAllSpaces,
                    mruHeadWindowID: self.mruTracker.snapshot.first
                )
                guard !Task.isCancelled, !self.session.isActive else { continue }
                self.recordSnapshot(reconciled, capturedAtNs: startedAtNs, updateCached: false)
            }
        }
    }

    private func scheduleBackgroundDiscoveryRefresh(delayMs: Int) {
        backgroundDiscoveryTask?.cancel()
        let includeMinimized = preferences.includeMinimized
        let includeHidden = preferences.includeHidden
        let includeFullscreen = preferences.includeFullscreen
        let includeAllSpaces = preferences.includeAllSpaces
        backgroundDiscoveryTask = Task { [weak self] in
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            guard !Task.isCancelled, let self, !self.session.isActive else { return }
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            let snapshot = await self.discovery.discoverAsync(
                includeMinimized: includeMinimized,
                includeHidden: includeHidden,
                includeFullscreen: includeFullscreen,
                includeAllSpaces: includeAllSpaces
            )
            guard !Task.isCancelled else { return }
            self.recordSnapshot(snapshot, capturedAtNs: startedAtNs, updateCached: true)
            self.warmIconsAsync(for: Array(Set(snapshot.windows.map(\.pid))))
        }
    }

    // MARK: - Switcher Session Lifecycle

    private func cancelActiveSessionTasks() {
        activeSessionFastReconcileTask?.cancel(); activeSessionFastReconcileTask = nil
        activeSessionDiscoveryTask?.cancel(); activeSessionDiscoveryTask = nil
        thumbnailTask?.cancel(); thumbnailTask = nil
        supplementalThumbnailTask?.cancel(); supplementalThumbnailTask = nil
    }

    private func beginSession(direction: SwitchDirection) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        preReconcileTask?.cancel(); preReconcileTask = nil
        cancelActiveSessionTasks()

        let fast: DiscoveredWindows
        let trustedActiveWindowID: CGWindowID?
        let needsImmediateAsyncReconcile: Bool
        switch preReconcileState.resolveForSession(nowNs: nowNs, fallbackCached: cachedSnapshot) {
        case .fresh(let snap):
            fast = snap; trustedActiveWindowID = snap.activeWindowID; needsImmediateAsyncReconcile = false
        case .staleWhileRevalidate(let snap, let trustActive):
            fast = snap; trustedActiveWindowID = trustActive ? snap.activeWindowID : nil; needsImmediateAsyncReconcile = true
        case .syncRequired:
            fast = discovery.fastReconcile(
                cached: cachedSnapshot,
                includeMinimized: preferences.includeMinimized,
                includeHidden: preferences.includeHidden,
                includeFullscreen: preferences.includeFullscreen,
                includeAllSpaces: preferences.includeAllSpaces,
                mruHeadWindowID: mruTracker.snapshot.first
            )
            trustedActiveWindowID = fast.activeWindowID
            needsImmediateAsyncReconcile = false
            preReconcileState.store(fast, capturedAtNs: nowNs)
        }
        cachedAXElements = fast.axElements

        let ordered = mruTracker.sort(
            windows: fast.windows,
            activeWindowID: trustedActiveWindowID
        )
        guard !ordered.isEmpty else {
            interceptor.isSwitcherActive = false
            scheduleBackgroundDiscoveryRefresh(delayMs: 0)
            return
        }

        _ = session.begin(windows: ordered, direction: direction)

        let items = ordered.map { win in
            SwitcherWindowItem(
                info: win,
                appIcon: nonBlockingIconForApp(pid: win.pid),
                thumbnail: preferences.showThumbnails ? thumbnailProvider.cachedThumbnail(for: win.id) : nil
            )
        }
        let columns = panelController.computeColumns(
            itemCount: items.count, screenTarget: preferences.screenTarget, cardSize: preferences.cardSize
        )
        let targetThumbSize = preferences.cardSize.thumbnailPixelSize
        let includeMinimized = preferences.includeMinimized
        let includeHidden = preferences.includeHidden
        let includeFullscreen = preferences.includeFullscreen
        let includeAllSpaces = preferences.includeAllSpaces

        let startDeferredAXDiscovery: @MainActor () -> Void = { [weak self] in
            guard let self, self.session.isActive else { return }
            self.activeSessionDiscoveryTask?.cancel()
            self.activeSessionDiscoveryTask = Task { [weak self] in
                guard let self else { return }
                let refreshed = await self.discovery.discoverAsync(
                    includeMinimized: includeMinimized,
                    includeHidden: includeHidden,
                    includeFullscreen: includeFullscreen,
                    includeAllSpaces: includeAllSpaces
                )
                guard !Task.isCancelled else { return }
                self.reconcileActiveSession(with: refreshed)
            }
        }

        // Launch live WindowServer capture BEFORE panel presentation so GPU readback overlaps SwiftUI layout.
        if preferences.showThumbnails {
            let windowSizes = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.frame.size) })
            thumbnailTask = thumbnailProvider.refreshThumbnailsBatch(
                for: ordered.map(\.id),
                onScreenWindowIDs: fast.onScreenWindowIDs,
                activeWindowID: trustedActiveWindowID ?? ordered.first?.id,
                windowSizes: windowSizes,
                stageManagerOffStageIDs: fast.stageManagerOffStageWindowIDs,
                activeFreshnessMs: Self.activeThumbnailFreshnessMs,
                backgroundFreshnessMs: Self.backgroundThumbnailFreshnessMs,
                targetWidth: targetThumbSize.width,
                targetHeight: targetThumbSize.height,
                visibleLimit: columns * SwitcherLayout.maxVisibleRows,
                onBatchUpdate: { [weak self] updates in self?.viewModel.updateThumbnails(updates) },
                onComplete: startDeferredAXDiscovery
            )
        }

        viewModel.applySession(
            items: items,
            selectedIndex: session.selectedIndex,
            columns: columns,
            cardSize: preferences.cardSize,
            showThumbnails: preferences.showThumbnails,
            triggerSymbol: TriggerModifier.command.symbol
        )
        panelController.show(on: preferences.screenTarget)

        if needsImmediateAsyncReconcile {
            let baseCached = cachedSnapshot ?? fast
            let mruHead = mruTracker.snapshot.first
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            activeSessionFastReconcileTask = Task { [weak self] in
                guard let self else { return }
                let liveFast = await self.discovery.fastReconcileAsync(
                    cached: baseCached,
                    includeMinimized: includeMinimized,
                    includeHidden: includeHidden,
                    includeFullscreen: includeFullscreen,
                    includeAllSpaces: includeAllSpaces,
                    mruHeadWindowID: mruHead
                )
                guard !Task.isCancelled else { return }
                self.preReconcileState.store(liveFast, capturedAtNs: startedAtNs)
                self.reconcileActiveSession(with: liveFast)
            }
        }

        if !preferences.showThumbnails {
            startDeferredAXDiscovery()
        }
    }

    private func reconcileActiveSession(with refreshed: DiscoveredWindows) {
        cachedSnapshot = refreshed
        thumbnailProvider.updateStageManagerOffStage(refreshed.stageManagerOffStageWindowIDs)
        guard session.isActive else { return }

        cachedAXElements = refreshed.axElements
        let ordered = mruTracker.sort(
            windows: refreshed.windows, activeWindowID: nil
        )
        guard !ordered.isEmpty else { cancelSession(); return }

        let previousItems = viewModel.items
        let previousInfos = previousItems.map(\.info)
        let changed = previousInfos.count != ordered.count
            || zip(previousInfos, ordered).contains { lhs, rhs in
                lhs.id != rhs.id || lhs.title != rhs.title || lhs.appName != rhs.appName
                    || lhs.isMinimized != rhs.isMinimized || lhs.isHidden != rhs.isHidden
                    || lhs.isOnActiveSpace != rhs.isOnActiveSpace || lhs.isFullscreen != rhs.isFullscreen
            }
        guard changed else { return }

        let existingIDs = Set(previousInfos.map(\.id))
        let existingThumbs = Dictionary(uniqueKeysWithValues: previousItems.compactMap { item in
            item.thumbnail.map { (item.id, $0) }
        })

        session.reconcile(windows: ordered)
        guard session.isActive else { cancelSession(); return }

        let newItems = ordered.map { win in
            SwitcherWindowItem(
                info: win,
                appIcon: nonBlockingIconForApp(pid: win.pid),
                thumbnail: preferences.showThumbnails ? (existingThumbs[win.id] ?? thumbnailProvider.cachedThumbnail(for: win.id)) : nil
            )
        }
        let countChanged = newItems.count != previousItems.count
        viewModel.items = newItems
        viewModel.selectedIndex = session.selectedIndex

        if countChanged {
            viewModel.columns = panelController.computeColumns(
                itemCount: newItems.count, screenTarget: preferences.screenTarget, cardSize: preferences.cardSize
            )
            panelController.resizeIfVisible(on: preferences.screenTarget)
        }

        if preferences.showThumbnails {
            let newlyAddedIDs = ordered.map(\.id).filter { !existingIDs.contains($0) }
            if !newlyAddedIDs.isEmpty {
                let windowSizes = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.frame.size) })
                let thumbSize = preferences.cardSize.thumbnailPixelSize
                supplementalThumbnailTask?.cancel()
                supplementalThumbnailTask = thumbnailProvider.refreshThumbnailsBatch(
                    for: newlyAddedIDs,
                    onScreenWindowIDs: refreshed.onScreenWindowIDs,
                    activeWindowID: nil,
                    windowSizes: windowSizes,
                    stageManagerOffStageIDs: refreshed.stageManagerOffStageWindowIDs,
                    activeFreshnessMs: Self.activeThumbnailFreshnessMs,
                    backgroundFreshnessMs: Self.backgroundThumbnailFreshnessMs,
                    targetWidth: thumbSize.width,
                    targetHeight: thumbSize.height,
                    onBatchUpdate: { [weak self] updates in self?.viewModel.updateThumbnails(updates) }
                )
            }
        }
    }

    private func commitSession() {
        cancelActiveSessionTasks()
        panelController.hide()
        interceptor.isSwitcherActive = false

        guard let target = session.commit() else { return }
        let axElement = cachedAXElements[target.id]
        cachedAXElements.removeAll()

        mruTracker.recordFocus(windowID: target.id)
        preReconcileState.recordFocusChange(atNs: DispatchTime.now().uptimeNanoseconds)
        focusController.focus(window: target, axElement: axElement)

        thumbnailProvider.markWindowActive(target.id)
        triggerAsyncPreReconcile(force: true)
        scheduleBackgroundDiscoveryRefresh(delayMs: 180)
    }

    private func cancelSession() {
        cancelActiveSessionTasks()
        panelController.hide()
        session.cancel()
        cachedAXElements.removeAll()
        interceptor.isSwitcherActive = false
        triggerAsyncPreReconcile(force: true)
        scheduleBackgroundDiscoveryRefresh(delayMs: 180)
    }

    // MARK: - Window Actions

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
        guard let target = session.selectedWindow,
              focusController.minimize(window: target, axElement: cachedAXElements[target.id]) else { return }
        if !preferences.includeMinimized {
            removeWindowFromActiveSession(id: target.id)
        } else if let idx = viewModel.items.firstIndex(where: { $0.id == target.id }) {
            let old = viewModel.items[idx].info
            let updated = WindowInfo(
                id: old.id, pid: old.pid, appName: old.appName, bundleIdentifier: old.bundleIdentifier,
                title: old.title, frame: old.frame, isMinimized: true, isHidden: old.isHidden,
                isOnActiveSpace: false, isFullscreen: old.isFullscreen
            )
            viewModel.items[idx] = SwitcherWindowItem(
                info: updated, appIcon: viewModel.items[idx].appIcon, thumbnail: viewModel.items[idx].thumbnail
            )
        }
    }

    private func hideSelectedApp() {
        guard let target = session.selectedWindow, focusController.hideApp(pid: target.pid) else { return }
        if !preferences.includeHidden {
            for wid in session.windows.filter({ $0.pid == target.pid }).map(\.id) {
                removeWindowFromActiveSession(id: wid)
            }
        } else {
            for idx in viewModel.items.indices where viewModel.items[idx].info.pid == target.pid {
                let old = viewModel.items[idx].info
                let updated = WindowInfo(
                    id: old.id, pid: old.pid, appName: old.appName, bundleIdentifier: old.bundleIdentifier,
                    title: old.title, frame: old.frame, isMinimized: old.isMinimized, isHidden: true,
                    isOnActiveSpace: false, isFullscreen: old.isFullscreen
                )
                viewModel.items[idx] = SwitcherWindowItem(
                    info: updated, appIcon: viewModel.items[idx].appIcon, thumbnail: viewModel.items[idx].thumbnail
                )
            }
        }
    }

    private func quitSelectedApp() {
        guard let target = session.selectedWindow, focusController.quitApp(pid: target.pid) else { return }
        for wid in session.windows.filter({ $0.pid == target.pid }).map(\.id) {
            mruTracker.remove(windowID: wid)
            thumbnailProvider.invalidate(windowID: wid)
            removeWindowFromActiveSession(id: wid)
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
                itemCount: viewModel.items.count, screenTarget: preferences.screenTarget, cardSize: preferences.cardSize
            )
            panelController.resizeIfVisible(on: preferences.screenTarget)
        }
    }

    // MARK: - App Icon Cache

    private func nonBlockingIconForApp(pid: pid_t) -> NSImage {
        if let cached = appIconCache[pid] { return cached }
        if pid == ProcessInfo.processInfo.processIdentifier, let selfIcon = NSApp?.applicationIconImage {
            appIconCache[pid] = selfIcon
            return selfIcon
        }
        warmIconsAsync(for: [pid])
        return fallbackAppIcon
    }

    private func warmIconsAsync(for pids: [pid_t]) {
        let missing = pids.filter { appIconCache[$0] == nil && !pendingIconPIDs.contains($0) }
        guard !missing.isEmpty else { return }
        pendingIconPIDs.formUnion(missing)

        Task.detached(priority: .utility) { [weak self] in
            let loaded: [(pid_t, NSImage)] = missing.compactMap { pid in
                NSRunningApplication(processIdentifier: pid)?.icon.map { (pid, $0) }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingIconPIDs.subtract(missing)
                for (pid, icon) in loaded {
                    self.appIconCache[pid] = icon
                    if self.session.isActive || !self.panelController.isVisible {
                        self.viewModel.updateAppIcon(icon, for: pid)
                    }
                }
            }
        }
    }
}
