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
    public let latencyProfiler: LatencyProfiler

    private static let activeThumbnailFreshnessMs: Double = 600
    private static let backgroundThumbnailFreshnessMs: Double = 60_000

    private var session = SwitcherSession()
    private var cachedSnapshot: DiscoveredWindows?
    private var preReconcileState = PreReconcileState()
    private var preReconcileTask: Task<Void, Never>?
    private var activeSessionFastReconcileTask: Task<Void, Never>?
    private var cachedAXElements: [CGWindowID: AXUIElement] = [:]
    private var appIconCache: [pid_t: NSImage] = [:]
    private var pendingIconPIDs = Set<pid_t>()
    private let fallbackAppIcon: NSImage = NSWorkspace.shared.icon(for: .application)
    private var backgroundDiscoveryTask: Task<Void, Never>?
    private var backgroundFreshnessTask: Task<Void, Never>?
    private var activeSessionDiscoveryTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var supplementalThumbnailTask: Task<Void, Never>?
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
        self.statusBarController = StatusBarController(permissions: permissions)
        self.latencyProfiler = LatencyProfiler()

        wireCallbacks()
        bindPreferences()
    }

    public func start() {
        // Prevent macOS App Nap from throttling this background accessory app onto slow timers/E-cores
        // while still allowing normal system idle sleep.
        if responsivenessActivity == nil {
            responsivenessActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Low-latency Cmd+Tab window switcher responsiveness"
            )
        }

        // Pre-warm dynamic SkyLight symbols and SwiftUI switcher view graph off the hotkey critical path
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
            forName: .macAltTabReopenSettings,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.preferencesWindow.show()
            }
        }

        // Warm up initial window snapshot, app icons, MRU order, and prestaged HUD layout asynchronously
        // (ZERO screen capture on startup).
        Task { [weak self] in
            guard let self else { return }
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            let initial = await self.discovery.discoverAsync(
                includeMinimized: self.preferences.includeMinimized,
                includeAllSpaces: self.preferences.includeAllSpaces
            )
            self.cachedSnapshot = initial
            self.preReconcileState.store(initial, capturedAtNs: startedAtNs)
            let seeded = self.mruTracker.sort(
                windows: initial.windows,
                minimizedAtEnd: self.preferences.minimizedAtEnd,
                activeWindowID: initial.activeWindowID
            )
            let uniquePIDs = Array(Set(seeded.map(\.pid)))
            self.warmIconsAsync(for: uniquePIDs)
            self.thumbnailProvider.updateStageManagerOffStage(initial.stageManagerOffStageWindowIDs)
            if !self.session.isActive, !seeded.isEmpty {
                let prestagedItems = seeded.map { win in
                    SwitcherWindowItem(
                        info: win,
                        appIcon: self.nonBlockingIconForApp(pid: win.pid),
                        thumbnail: nil
                    )
                }
                let cols = self.panelController.computeColumns(
                    itemCount: prestagedItems.count,
                    screenTarget: self.preferences.screenTarget,
                    cardSize: self.preferences.cardSize
                )
                self.panelController.prestageLayout(
                    items: prestagedItems,
                    columns: cols,
                    cardSize: self.preferences.cardSize,
                    showThumbnails: self.preferences.showThumbnails,
                    triggerSymbol: TriggerModifier.command.symbol,
                    screenTarget: self.preferences.screenTarget
                )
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
        backgroundFreshnessTask?.cancel()
        backgroundFreshnessTask = nil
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
        task.arguments = ["-c", "sleep 0.3 && open -n \"\(bundlePath)\""]
        try? task.run()

        NSApp.terminate(nil)
    }

    private func wireCallbacks() {
        interceptor.onActionWithTimestamp = { [weak self] action, timestampNs in
            self?.handleHotkeyAction(action, eventTimestampNs: timestampNs)
        }

        interceptor.onTriggerModifierDown = { [weak self] in
            self?.handleTriggerModifierDown()
        }

        observerManager.onWindowFocused = { [weak self] wid in
            guard let self, !self.session.isActive else { return }
            self.preReconcileState.recordFocusChange(atNs: DispatchTime.now().uptimeNanoseconds)
            self.thumbnailProvider.markWindowActive(wid)
            self.triggerAsyncPreReconcile(minIntervalMs: 60)
        }

        observerManager.onWindowsChanged = { [weak self] in
            guard let self, !self.session.isActive else { return }
            // Stale-while-revalidate: mark dirty without wiping the cached snapshot so Cmd+Tab
            // never blocks on synchronous fastReconcile, and immediately refresh off the main thread.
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
        interceptor.isEnabled = true
        interceptor.triggerModifier = .command
        viewModel.triggerSymbol = TriggerModifier.command.symbol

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

    private func handleHotkeyAction(_ action: HotkeyAction, eventTimestampNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        switch action {
        case .triggerOrCycle(let direction):
            if !session.isActive {
                beginSession(direction: direction, eventTimestampNs: eventTimestampNs)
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
        beginSession(direction: .forward, eventTimestampNs: DispatchTime.now().uptimeNanoseconds)
    }

    /// Speculative metadata-only pre-reconcile when the user presses Command (or Option) ~30-150ms before Tab.
    /// Intentionally performs ZERO screen capture so routine Cmd+C/V/S shortcuts never trigger macOS privacy indicators.
    private func handleTriggerModifierDown() {
        guard !session.isActive else { return }
        triggerAsyncPreReconcile(minIntervalMs: 120)
    }

    private func triggerAsyncPreReconcile(force: Bool = false, minIntervalMs: Double = 120) {
        guard !session.isActive else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard force || preReconcileState.shouldTriggerAsyncRefresh(nowNs: now, minIntervalMs: minIntervalMs) else {
            return
        }

        preReconcileTask?.cancel()
        let cached = cachedSnapshot ?? preReconcileState.snapshot
        let includeMinimized = preferences.includeMinimized
        let includeAllSpaces = preferences.includeAllSpaces
        let mruHead = mruTracker.snapshot.first
        let startedAtNs = now
        preReconcileTask = Task { [weak self] in
            guard let self else { return }
            let reconciled = await self.discovery.fastReconcileAsync(
                cached: cached,
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces,
                mruHeadWindowID: mruHead
            )
            guard !Task.isCancelled, !self.session.isActive else { return }
            self.preReconcileState.store(reconciled, capturedAtNs: startedAtNs)
            self.thumbnailProvider.updateStageManagerOffStage(reconciled.stageManagerOffStageWindowIDs)
        }
    }

    /// Keeps the reconciled window list metadata continuously warm off the main thread while the switcher is closed.
    /// Performs ZERO pixel/screen capture in the background so macOS never shows a persistent recording indicator.
    private func startBackgroundFreshnessKeeper() {
        backgroundFreshnessTask?.cancel()
        backgroundFreshnessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1000))
                guard !Task.isCancelled, let self else { break }
                guard !self.session.isActive, let cached = self.cachedSnapshot else {
                    continue
                }

                let startedAtNs = DispatchTime.now().uptimeNanoseconds
                let reconciled = await self.discovery.fastReconcileAsync(
                    cached: cached,
                    includeMinimized: self.preferences.includeMinimized,
                    includeAllSpaces: self.preferences.includeAllSpaces,
                    mruHeadWindowID: self.mruTracker.snapshot.first
                )
                guard !Task.isCancelled, !self.session.isActive else { continue }
                self.preReconcileState.store(reconciled, capturedAtNs: startedAtNs)
                self.thumbnailProvider.updateStageManagerOffStage(reconciled.stageManagerOffStageWindowIDs)
            }
        }
    }

    private func beginSession(direction: SwitchDirection, eventTimestampNs: UInt64) {
        let beginStartNs = DispatchTime.now().uptimeNanoseconds
        preReconcileTask?.cancel()
        preReconcileTask = nil
        activeSessionFastReconcileTask?.cancel()
        activeSessionFastReconcileTask = nil

        // Stale-while-revalidate fast path:
        // - Fresh snapshot: reuse directly in <0.1ms with zero extra IPC.
        // - Stale/dirty snapshot: reuse immediately in <0.1ms (never blocking main thread for 20-58ms)
        //   while launching an immediate off-main-thread fastReconcileAsync to reconcile any live changes.
        // - No snapshot at all (earliest startup): fall back to synchronous fastReconcile.
        let fast: DiscoveredWindows
        let trustedActiveWindowID: CGWindowID?
        let needsImmediateAsyncReconcile: Bool
        switch preReconcileState.resolveForSession(nowNs: beginStartNs, fallbackCached: cachedSnapshot) {
        case .fresh(let snap):
            fast = snap
            trustedActiveWindowID = snap.activeWindowID
            needsImmediateAsyncReconcile = false
        case .staleWhileRevalidate(let snap, let trustActive):
            fast = snap
            trustedActiveWindowID = trustActive ? snap.activeWindowID : nil
            needsImmediateAsyncReconcile = true
        case .syncRequired:
            fast = discovery.fastReconcile(
                cached: cachedSnapshot,
                includeMinimized: preferences.includeMinimized,
                includeAllSpaces: preferences.includeAllSpaces,
                mruHeadWindowID: mruTracker.snapshot.first
            )
            trustedActiveWindowID = fast.activeWindowID
            needsImmediateAsyncReconcile = false
            preReconcileState.store(fast, capturedAtNs: beginStartNs)
        }
        cachedAXElements = fast.axElements

        let ordered = mruTracker.sort(
            windows: fast.windows,
            minimizedAtEnd: preferences.minimizedAtEnd,
            activeWindowID: trustedActiveWindowID
        )

        guard !ordered.isEmpty else {
            interceptor.isSwitcherActive = false
            scheduleBackgroundDiscoveryRefresh(delayMs: 0)
            return
        }

        _ = session.begin(windows: ordered, direction: direction)
        let afterReconcileNs = DispatchTime.now().uptimeNanoseconds

        let items: [SwitcherWindowItem] = ordered.map { win in
            let icon = nonBlockingIconForApp(pid: win.pid)
            let cachedThumb = preferences.showThumbnails ? thumbnailProvider.cachedThumbnail(for: win.id) : nil
            return SwitcherWindowItem(info: win, appIcon: icon, thumbnail: cachedThumb)
        }

        let columns = panelController.computeColumns(
            itemCount: items.count,
            screenTarget: preferences.screenTarget,
            cardSize: preferences.cardSize
        )
        let targetThumbSize = preferences.cardSize.thumbnailPixelSize
        let visibleLimit = columns * SwitcherLayout.maxVisibleRows

        // Start live WindowServer thumbnail capture BEFORE laying out & showing the panel
        // so GPU readback overlaps with SwiftUI view updates and panel presentation.
        thumbnailTask?.cancel()
        supplementalThumbnailTask?.cancel()
        supplementalThumbnailTask = nil
        activeSessionDiscoveryTask?.cancel()
        activeSessionDiscoveryTask = nil

        @MainActor final class SessionHookState {
            var sessionID: UInt64 = 0
            var syncPrimaryCompletedStats: ThumbnailRefreshStats?
            var syncCompletedStats: ThumbnailRefreshStats?
        }
        let hookState = SessionHookState()

        let includeMinimized = preferences.includeMinimized
        let includeAllSpaces = preferences.includeAllSpaces
        let startDeferredAXDiscovery: @MainActor (UInt64) -> Void = { [weak self] sid in
            guard let self, self.session.isActive else { return }
            self.activeSessionDiscoveryTask?.cancel()
            self.activeSessionDiscoveryTask = Task { [weak self] in
                guard let self else { return }
                let refreshed = await self.discovery.discoverAsync(
                    includeMinimized: includeMinimized,
                    includeAllSpaces: includeAllSpaces
                )
                guard !Task.isCancelled else { return }
                self.reconcileActiveSession(with: refreshed)
                self.latencyProfiler.markAXComplete(sessionID: sid)
            }
        }

        if preferences.showThumbnails {
            let idsToCapture = ordered.map(\.id)
            let onScreenIDs = fast.onScreenWindowIDs
            let activeID = trustedActiveWindowID ?? ordered.first?.id
            let windowSizes = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.frame.size) })
            thumbnailTask = thumbnailProvider.refreshThumbnailsBatch(
                for: idsToCapture,
                onScreenWindowIDs: onScreenIDs,
                activeWindowID: activeID,
                windowSizes: windowSizes,
                stageManagerOffStageIDs: fast.stageManagerOffStageWindowIDs,
                activeFreshnessMs: Self.activeThumbnailFreshnessMs,
                backgroundFreshnessMs: Self.backgroundThumbnailFreshnessMs,
                targetWidth: targetThumbSize.width,
                targetHeight: targetThumbSize.height,
                visibleLimit: visibleLimit,
                onBatchUpdate: { [weak self] updates in
                    self?.viewModel.updateThumbnails(updates)
                },
                onPrimaryComplete: { [weak self] stats in
                    if hookState.sessionID == 0 {
                        hookState.syncPrimaryCompletedStats = stats
                    } else {
                        self?.latencyProfiler.markPrimaryThumbnailsComplete(sessionID: hookState.sessionID, stats: stats)
                    }
                },
                onComplete: { [weak self] stats in
                    if hookState.sessionID == 0 {
                        hookState.syncCompletedStats = stats
                    } else {
                        self?.latencyProfiler.markThumbnailsComplete(sessionID: hookState.sessionID, stats: stats)
                        startDeferredAXDiscovery(hookState.sessionID)
                    }
                }
            )
        } else {
            let disabledStats = ThumbnailRefreshStats(
                totalWindows: ordered.count,
                alreadyFreshCount: ordered.count,
                hwCapturedCount: 0,
                sckFallbackCount: 0,
                usedHardwareCapture: false
            )
            hookState.syncPrimaryCompletedStats = disabledStats
            hookState.syncCompletedStats = disabledStats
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
        let afterShowNs = DispatchTime.now().uptimeNanoseconds

        let sessionID = latencyProfiler.beginSession(
            originNs: eventTimestampNs,
            beginStartNs: beginStartNs,
            afterReconcileNs: afterReconcileNs,
            afterShowNs: afterShowNs,
            windowCount: ordered.count
        )
        hookState.sessionID = sessionID

        // If we opened via stale-while-revalidate, run a lightweight off-main-thread fastReconcileAsync
        // immediately so any window opened/closed milliseconds before Cmd+Tab reconciles right away.
        if needsImmediateAsyncReconcile {
            let baseCached = cachedSnapshot ?? fast
            let mruHead = mruTracker.snapshot.first
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            activeSessionFastReconcileTask = Task { [weak self] in
                guard let self else { return }
                let liveFast = await self.discovery.fastReconcileAsync(
                    cached: baseCached,
                    includeMinimized: includeMinimized,
                    includeAllSpaces: includeAllSpaces,
                    mruHeadWindowID: mruHead
                )
                guard !Task.isCancelled else { return }
                self.preReconcileState.store(liveFast, capturedAtNs: startedAtNs)
                self.reconcileActiveSession(with: liveFast)
            }
        }

        // If thumbnails were already fresh (or disabled), mark completion now and start AX backfill immediately.
        // Otherwise AX discovery starts as soon as thumbnails complete so AX IPC never contends with WindowServer capture.
        if let primaryStats = hookState.syncPrimaryCompletedStats {
            latencyProfiler.markPrimaryThumbnailsComplete(sessionID: sessionID, stats: primaryStats)
        }
        if let stats = hookState.syncCompletedStats {
            latencyProfiler.markThumbnailsComplete(sessionID: sessionID, stats: stats)
            startDeferredAXDiscovery(sessionID)
        }
    }

    private func reconcileActiveSession(with refreshed: DiscoveredWindows) {
        cachedSnapshot = refreshed
        thumbnailProvider.updateStageManagerOffStage(refreshed.stageManagerOffStageWindowIDs)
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
            let icon = nonBlockingIconForApp(pid: win.pid)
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
                let windowSizes = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.frame.size) })
                let targetThumbSize = preferences.cardSize.thumbnailPixelSize
                supplementalThumbnailTask?.cancel()
                supplementalThumbnailTask = thumbnailProvider.refreshThumbnailsBatch(
                    for: newlyAddedIDs,
                    onScreenWindowIDs: refreshed.onScreenWindowIDs,
                    activeWindowID: nil,
                    windowSizes: windowSizes,
                    stageManagerOffStageIDs: refreshed.stageManagerOffStageWindowIDs,
                    activeFreshnessMs: Self.activeThumbnailFreshnessMs,
                    backgroundFreshnessMs: Self.backgroundThumbnailFreshnessMs,
                    targetWidth: targetThumbSize.width,
                    targetHeight: targetThumbSize.height,
                    onBatchUpdate: { [weak self] updates in
                        self?.viewModel.updateThumbnails(updates)
                    }
                )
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
            let startedAtNs = DispatchTime.now().uptimeNanoseconds
            let snapshot = await self.discovery.discoverAsync(
                includeMinimized: includeMinimized,
                includeAllSpaces: includeAllSpaces
            )
            guard !Task.isCancelled else { return }
            self.cachedSnapshot = snapshot
            self.preReconcileState.store(snapshot, capturedAtNs: startedAtNs)
            self.thumbnailProvider.updateStageManagerOffStage(snapshot.stageManagerOffStageWindowIDs)
            let uniquePIDs = Array(Set(snapshot.windows.map(\.pid)))
            self.warmIconsAsync(for: uniquePIDs)
        }
    }

    private func commitSession() {
        latencyProfiler.endSession()
        activeSessionFastReconcileTask?.cancel()
        activeSessionFastReconcileTask = nil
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
        preReconcileState.recordFocusChange(atNs: DispatchTime.now().uptimeNanoseconds)
        focusController.focus(window: target, axElement: axElement)

        thumbnailProvider.markWindowActive(target.id)
        triggerAsyncPreReconcile(force: true)
        scheduleBackgroundDiscoveryRefresh(delayMs: 180)
    }

    private func cancelSession() {
        latencyProfiler.endSession()
        activeSessionFastReconcileTask?.cancel()
        activeSessionFastReconcileTask = nil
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
        triggerAsyncPreReconcile(force: true)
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

    /// Non-blocking icon lookup for the hotkey critical path: returns cached icon immediately,
    /// or returns the generic application icon and loads the real icon asynchronously.
    private func nonBlockingIconForApp(pid: pid_t) -> NSImage {
        if let cached = appIconCache[pid] {
            return cached
        }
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
        for pid in missing {
            pendingIconPIDs.insert(pid)
        }

        Task.detached(priority: .utility) { [weak self] in
            var loaded: [(pid_t, NSImage)] = []
            loaded.reserveCapacity(missing.count)
            for pid in missing {
                if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
                    loaded.append((pid, icon))
                }
            }
            let captured = loaded
            await MainActor.run { [weak self] in
                guard let self else { return }
                for pid in missing {
                    self.pendingIconPIDs.remove(pid)
                }
                for (pid, icon) in captured {
                    self.appIconCache[pid] = icon
                    if self.session.isActive || !self.panelController.isVisible {
                        self.viewModel.updateAppIcon(icon, for: pid)
                    }
                }
            }
        }
    }
}
