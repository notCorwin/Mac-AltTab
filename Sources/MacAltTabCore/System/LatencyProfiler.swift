import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog
import QuartzCore

/// Complete timing breakdown for a single Cmd+Tab switcher session.
public struct SessionLatencyRecord: Sendable {
    public let sessionID: UInt64
    public let windowCount: Int
    public let dispatchMs: Double
    public let reconcileMs: Double
    public let panelShowMs: Double
    public let firstPaintSyncMs: Double
    public var primaryThumbsCompleteMs: Double?
    public var thumbsCompleteMs: Double?
    public var axCompleteMs: Double?
    public var alreadyFreshCount: Int = 0
    public var hwCapturedCount: Int = 0
    public var sckFallbackCount: Int = 0
    public var usedHardwareCapture: Bool = false

    public var summaryLine: String {
        let primaryStr = primaryThumbsCompleteMs.map { String(format: "%.2f", $0) } ?? "-"
        let thumbsStr = thumbsCompleteMs.map { String(format: "%.2f", $0) } ?? "-"
        let axStr = axCompleteMs.map { String(format: "%.2f", $0) } ?? "-"
        return String(
            format: "session=#%llu wins=%d dispatch=%.2fms reconcile=%.2fms show=%.2fms firstPaint=%.2fms primaryDone=%@ms thumbsDone=%@ms axDone=%@ms (fresh=%d hw=%d sck=%d)",
            sessionID, windowCount, dispatchMs, reconcileMs, panelShowMs, firstPaintSyncMs,
            primaryStr, thumbsStr, axStr, alreadyFreshCount, hwCapturedCount, sckFallbackCount
        )
    }
}

/// Low-overhead monotonic latency profiler for Cmd+Tab sessions.
/// Never performs file I/O on the main thread; all persistence runs on a utility queue.
@MainActor
public final class LatencyProfiler {
    private static let logger = Logger(subsystem: "com.local.MacAltTab", category: "Latency")
    private let ioQueue = DispatchQueue(label: "com.local.MacAltTab.latency-io", qos: .utility)

    private var nextSessionID: UInt64 = 1
    private var activeSessionID: UInt64 = 0
    private var activeOriginNs: UInt64 = 0
    private var activeRecord: SessionLatencyRecord?
    private var recentRecords: [SessionLatencyRecord] = []
    private let maxRecentRecords = 100

    public var latestRecords: [SessionLatencyRecord] { recentRecords }

    public init() {}

    @discardableResult
    public func beginSession(
        originNs: UInt64,
        beginStartNs: UInt64,
        afterReconcileNs: UInt64,
        afterShowNs: UInt64,
        windowCount: Int
    ) -> UInt64 {
        let sid = nextSessionID
        nextSessionID += 1
        activeSessionID = sid
        activeOriginNs = originNs

        let record = SessionLatencyRecord(
            sessionID: sid,
            windowCount: windowCount,
            dispatchMs: Self.elapsedMs(from: originNs, to: beginStartNs),
            reconcileMs: Self.elapsedMs(from: beginStartNs, to: afterReconcileNs),
            panelShowMs: Self.elapsedMs(from: afterReconcileNs, to: afterShowNs),
            firstPaintSyncMs: Self.elapsedMs(from: originNs, to: afterShowNs)
        )
        activeRecord = record
        return sid
    }

    public func markPrimaryThumbnailsComplete(sessionID: UInt64, stats: ThumbnailRefreshStats) {
        guard sessionID == activeSessionID, var record = activeRecord else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        record.primaryThumbsCompleteMs = Self.elapsedMs(from: activeOriginNs, to: now)
        if record.thumbsCompleteMs == nil {
            record.alreadyFreshCount = stats.alreadyFreshCount
            record.hwCapturedCount = stats.hwCapturedCount
            record.sckFallbackCount = stats.sckFallbackCount
            record.usedHardwareCapture = stats.usedHardwareCapture
        }
        activeRecord = record
    }

    public func markThumbnailsComplete(sessionID: UInt64, stats: ThumbnailRefreshStats) {
        guard sessionID == activeSessionID, var record = activeRecord else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Self.elapsedMs(from: activeOriginNs, to: now)
        if record.primaryThumbsCompleteMs == nil {
            record.primaryThumbsCompleteMs = elapsed
        }
        record.thumbsCompleteMs = elapsed
        record.alreadyFreshCount = stats.alreadyFreshCount
        record.hwCapturedCount = stats.hwCapturedCount
        record.sckFallbackCount = stats.sckFallbackCount
        record.usedHardwareCapture = stats.usedHardwareCapture
        activeRecord = record
        persist(record)
    }

    public func markAXComplete(sessionID: UInt64) {
        guard sessionID == activeSessionID, var record = activeRecord else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        record.axCompleteMs = Self.elapsedMs(from: activeOriginNs, to: now)
        activeRecord = record
        if record.thumbsCompleteMs != nil {
            persist(record)
        }
    }

    public func endSession() {
        if let record = activeRecord, record.thumbsCompleteMs == nil {
            persist(record)
        }
        activeRecord = nil
    }

    private func persist(_ record: SessionLatencyRecord) {
        if let idx = recentRecords.firstIndex(where: { $0.sessionID == record.sessionID }) {
            recentRecords[idx] = record
        } else {
            recentRecords.append(record)
            if recentRecords.count > maxRecentRecords {
                recentRecords.removeFirst()
            }
        }

        let line = record.summaryLine
        Self.logger.info("\(line, privacy: .public)")

        ioQueue.async {
            let fm = FileManager.default
            guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let dir = caches.appendingPathComponent("com.local.MacAltTab", isDirectory: true)
            let fileURL = dir.appendingPathComponent("latency.log")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            // Rotate if > 256 KB
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? UInt64, size > 262_144 {
                try? fm.removeItem(at: fileURL)
            }

            let ts = ISO8601DateFormatter().string(from: Date())
            let entry = "[\(ts)] \(line)\n"
            guard let data = entry.data(using: .utf8) else { return }
            if fm.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL)
            }
        }
    }

    private static func elapsedMs(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000.0
    }
}

/// Self-contained non-intrusive latency benchmark executed inside the signed app bundle
/// via `--benchmark-latency [outputPath]` so Accessibility and Screen Recording permissions
/// match the real running application.
@MainActor
public enum LatencyBenchmark {
    public static func run(outputPath: String?) async -> String {
        func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func ms(_ s: UInt64, _ e: UInt64) -> Double { e >= s ? Double(e - s) / 1_000_000.0 : 0 }
        func summarize(_ arr: [Double]) -> String {
            guard !arr.isEmpty else { return "n=0" }
            let s = arr.sorted()
            let avg = s.reduce(0, +) / Double(s.count)
            let med = s[s.count / 2]
            let p95 = s[min(s.count - 1, Int(Double(s.count - 1) * 0.95))]
            return String(format: "avg=%.2fms med=%.2fms p95=%.2fms max=%.2fms min=%.2fms",
                          avg, med, p95, s.last ?? 0, s.first ?? 0)
        }

        var lines: [String] = []
        func log(_ s: String) {
            lines.append(s)
            print(s)
        }

        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "MacAltTab latency benchmark"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        PrivateAPIs.warmUp()

        let hasAX = AXIsProcessTrusted()
        let hasSC = CGPreflightScreenCaptureAccess()
        log("=== MacAltTab Signed End-to-End Latency Benchmark ===")
        log("AXIsProcessTrusted: \(hasAX)")
        log("CGPreflightScreenCaptureAccess: \(hasSC)")
        log("supportsSpaceInspection: \(PrivateAPIs.supportsSpaceInspection)")
        log("supportsBatchSpaceInspection: \(PrivateAPIs.supportsBatchSpaceInspection)")
        log("supportsHardwareCapture: \(PrivateAPIs.supportsHardwareCapture)")
        log("supportsWindowServerNotifications: \(PrivateAPIs.supportsWindowServerNotifications)")
        log("supportsRemoteAXToken: \(PrivateAPIs.supportsRemoteAXToken)")

        let discovery = WindowDiscovery()
        let mru = MRUTracker()
        let thumbnailProvider = ThumbnailProvider()
        let viewModel = SwitcherViewModel()
        let panelController = SwitcherPanelController(viewModel: viewModel)

        // Warm up UI (matches AppCoordinator.start())
        let tWarmUI0 = nowNs()
        panelController.warmUp()
        let tWarmUI1 = nowNs()
        log(String(format: "Startup panelController.warmUp(): %.2fms", ms(tWarmUI0, tWarmUI1)))

        // Initial discovery & icon cache warm-up (matches AppCoordinator.start(), ZERO capture on startup)
        let tDisc0 = nowNs()
        let snapshot = await discovery.discoverAsync(includeMinimized: true, includeAllSpaces: true)
        let tDisc1 = nowNs()
        log(String(format: "Initial discoverAsync (AX=%@): %.2fms -> %d windows (%d onScreen, %d axElements)",
                     hasAX ? "true" : "false", ms(tDisc0, tDisc1), snapshot.windows.count,
                     snapshot.onScreenWindowIDs.count, snapshot.axElements.count))

        var iconCache: [pid_t: NSImage] = [:]
        for w in snapshot.windows {
            if iconCache[w.pid] == nil, let app = NSRunningApplication(processIdentifier: w.pid), let icon = app.icon {
                iconCache[w.pid] = icon
            }
        }
        let fallbackIcon = NSWorkspace.shared.icon(for: .application)

        let allIDs = snapshot.windows.map(\.id)
        let windowSizes = Dictionary(uniqueKeysWithValues: snapshot.windows.map { ($0.id, $0.frame.size) })
        let activeID = snapshot.activeWindowID ?? allIDs.first
        let targetThumbSize = CardSizePreset.regular.thumbnailPixelSize

        // Pre-stage real initial layout off the hotkey critical path (matches AppCoordinator.start(), ZERO capture)
        let seededInitial = mru.sort(windows: snapshot.windows, minimizedAtEnd: true, activeWindowID: snapshot.activeWindowID)
        if !seededInitial.isEmpty {
            let tPrestage0 = nowNs()
            let prestagedItems = seededInitial.map { win in
                SwitcherWindowItem(
                    info: win,
                    appIcon: iconCache[win.pid] ?? fallbackIcon,
                    thumbnail: nil
                )
            }
            let prestagedCols = panelController.computeColumns(
                itemCount: prestagedItems.count,
                screenTarget: .mouseScreen,
                cardSize: .regular
            )
            panelController.prestageLayout(
                items: prestagedItems,
                columns: prestagedCols,
                cardSize: .regular,
                showThumbnails: true,
                triggerSymbol: "⌘",
                screenTarget: .mouseScreen
            )
            let tPrestage1 = nowNs()
            log(String(format: "Startup panelController.prestageLayout(): %.2fms", ms(tPrestage0, tPrestage1)))
            // Let the startup RunLoop settle after hidden pre-staging (mirrors real app idle time before first Cmd+Tab)
            try? await Task.sleep(for: .milliseconds(50))
        }

        // Helper executing the exact production AppCoordinator.beginSession() sequence + CA render commit.
        enum ReconcileMode {
            case freshPreReconciled
            case staleWhileRevalidate
            case syncFallback
        }

        func runSession(
            reconcileMode: ReconcileMode,
            activeFreshnessMs: Double,
            backgroundFreshnessMs: Double
        ) async -> (dispatch: Double, reconcile: Double, show: Double, syncFirstPaint: Double, primaryRender: Double, thumbsData: Double, renderCommit: Double, stats: ThumbnailRefreshStats?) {
            let tOrigin = nowNs()
            await withCheckedContinuation { cont in
                DispatchQueue.main.async { cont.resume() }
            }
            let tAfterDispatch = nowNs()

            let fast: DiscoveredWindows
            let trustedActiveID: CGWindowID?
            var swrTask: Task<Void, Never>?
            switch reconcileMode {
            case .freshPreReconciled:
                fast = snapshot
                trustedActiveID = snapshot.activeWindowID
            case .staleWhileRevalidate:
                fast = snapshot
                trustedActiveID = nil
            case .syncFallback:
                fast = discovery.fastReconcile(
                    cached: snapshot,
                    includeMinimized: true,
                    includeAllSpaces: true,
                    mruHeadWindowID: mru.snapshot.first
                )
                trustedActiveID = fast.activeWindowID
            }
            let ordered = mru.sort(windows: fast.windows, minimizedAtEnd: true, activeWindowID: trustedActiveID)
            let tAfterReconcile = nowNs()

            let items: [SwitcherWindowItem] = ordered.map { win in
                SwitcherWindowItem(
                    info: win,
                    appIcon: iconCache[win.pid] ?? fallbackIcon,
                    thumbnail: thumbnailProvider.cachedThumbnail(for: win.id)
                )
            }
            let cols = panelController.computeColumns(itemCount: items.count, screenTarget: .mouseScreen, cardSize: .regular)
            let visibleLimit = cols * SwitcherLayout.maxVisibleRows

            @MainActor final class RunState {
                var panelShown = false
                var primaryRenderNs: UInt64 = 0
                var thumbsDataNs: UInt64 = 0
                var lastStats: ThumbnailRefreshStats?
            }
            let state = RunState()
            let task = thumbnailProvider.refreshThumbnailsBatch(
                for: ordered.map(\.id),
                onScreenWindowIDs: fast.onScreenWindowIDs,
                activeWindowID: trustedActiveID ?? ordered.first?.id,
                windowSizes: windowSizes,
                stageManagerOffStageIDs: fast.stageManagerOffStageWindowIDs,
                activeFreshnessMs: activeFreshnessMs,
                backgroundFreshnessMs: backgroundFreshnessMs,
                targetWidth: targetThumbSize.width,
                targetHeight: targetThumbSize.height,
                visibleLimit: visibleLimit,
                onBatchUpdate: { updates in
                    viewModel.updateThumbnails(updates)
                },
                onPrimaryComplete: { _ in
                    if state.panelShown {
                        CATransaction.flush()
                        state.primaryRenderNs = nowNs()
                    }
                },
                onComplete: { stats in
                    state.thumbsDataNs = nowNs()
                    state.lastStats = stats
                }
            )

            viewModel.applySession(
                items: items,
                selectedIndex: min(1, max(0, items.count - 1)),
                columns: cols,
                cardSize: .regular,
                showThumbnails: true,
                triggerSymbol: "⌘"
            )
            panelController.show(on: .mouseScreen)
            state.panelShown = true
            let tAfterShow = nowNs()

            if case .staleWhileRevalidate = reconcileMode {
                let mruHead = mru.snapshot.first
                swrTask = Task {
                    _ = await discovery.fastReconcileAsync(
                        cached: snapshot,
                        includeMinimized: true,
                        includeAllSpaces: true,
                        mruHeadWindowID: mruHead
                    )
                }
            }

            await task.value
            if state.thumbsDataNs == 0 {
                state.thumbsDataNs = nowNs()
            }
            // Wait for SwiftUI/AppKit layout + CoreAnimation commit of the final thumbnail batch
            CATransaction.flush()
            let tRenderDone = nowNs()
            if state.primaryRenderNs == 0 {
                state.primaryRenderNs = tRenderDone
            }
            swrTask?.cancel()
            panelController.hide()
            CATransaction.flush()

            return (
                dispatch: ms(tOrigin, tAfterDispatch),
                reconcile: ms(tAfterDispatch, tAfterReconcile),
                show: ms(tAfterReconcile, tAfterShow),
                syncFirstPaint: ms(tOrigin, tAfterShow),
                primaryRender: ms(tOrigin, state.primaryRenderNs),
                thumbsData: ms(tOrigin, max(state.thumbsDataNs, tAfterShow)),
                renderCommit: ms(tOrigin, tRenderDone),
                stats: state.lastStats
            )
        }

        // Cold start: very first Cmd+Tab with empty thumbnail cache (matches real launch behavior)
        if hasSC && !allIDs.isEmpty {
            let cold = await runSession(
                reconcileMode: .freshPreReconciled,
                activeFreshnessMs: 600,
                backgroundFreshnessMs: 60_000
            )
            log(String(
                format: "COLD START (first Cmd+Tab, %d wins): dispatch=%.2fms reconcile=%.2fms show=%.2fms firstPaint=%.2fms wave1Render=%.2fms thumbsData=%.2fms renderDone=%.2fms (fresh=%d hw=%d)",
                allIDs.count, cold.dispatch, cold.reconcile, cold.show, cold.syncFirstPaint,
                cold.primaryRender, cold.thumbsData, cold.renderCommit,
                cold.stats?.alreadyFreshCount ?? 0, cold.stats?.hwCapturedCount ?? 0
            ))

            if let targetID = activeID {
                var fastSingle: [Double] = []
                var procSingle: [Double] = []
                for _ in 0..<10 {
                    let s = nowNs()
                    let res = PrivateAPIs.captureWindowFast(windowID: targetID, expectedSize: windowSizes[targetID])
                    let mid = nowNs()
                    if case .captured(let cg) = res {
                        _ = ThumbnailQuality.processThumbnail(
                            cg,
                            maxWidth: targetThumbSize.width,
                            maxHeight: targetThumbSize.height
                        )
                    }
                    let e = nowNs()
                    fastSingle.append(ms(s, mid))
                    procSingle.append(ms(mid, e))
                }
                log("captureWindowFast (wid=\(targetID)): \(summarize(fastSingle))")
                log("processThumbnail  (wid=\(targetID)): \(summarize(procSingle))")
            }
        }

        // Measure standalone fastReconcile (15 runs)
        var isolatedFast: [Double] = []
        for _ in 0..<15 {
            let s = nowNs()
            _ = discovery.fastReconcile(
                cached: snapshot,
                includeMinimized: true,
                includeAllSpaces: true,
                mruHeadWindowID: mru.snapshot.first
            )
            isolatedFast.append(ms(s, nowNs()))
        }
        log("Isolated fastReconcile (15 runs): \(summarize(isolatedFast))")

        // Real production scenarios (Plan A + SWR pre-reconcile + prestaged cold layout):
        // 1. normal_daily_switch_under_60s: typical 0.6s-60s switch, fresh pre-reconcile + hw=1
        // 2. stale_prereconcile_swr_daily_switch: dirty pre-reconcile (e.g. right after window change), SWR + async reconcile + hw=1
        // 3. long_idle_over_60s_two_wave: >60s idle, Wave 1 active ready fast + Wave 2 stale background refresh
        // 4. rapid_under_600ms_all_cached: <600ms repeat, 100% cache hit (hw=0)
        let scenarios: [(name: String, mode: ReconcileMode, activeFresh: Double, bgFresh: Double)] = [
            ("normal_daily_switch_under_60s", .freshPreReconciled, 0, 60_000),
            ("stale_prereconcile_swr_daily_switch", .staleWhileRevalidate, 0, 60_000),
            ("long_idle_over_60s_two_wave", .freshPreReconciled, 0, 0),
            ("rapid_under_600ms_all_cached", .freshPreReconciled, 60_000, 60_000)
        ]

        for scenario in scenarios {
            var dispatchTimes: [Double] = []
            var reconcileTimes: [Double] = []
            var showTimes: [Double] = []
            var syncTimes: [Double] = []
            var primaryRenderTimes: [Double] = []
            var thumbsDataTimes: [Double] = []
            var renderDoneTimes: [Double] = []
            var lastStats: ThumbnailRefreshStats?

            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(25))
                let res = await runSession(
                    reconcileMode: scenario.mode,
                    activeFreshnessMs: scenario.activeFresh,
                    backgroundFreshnessMs: scenario.bgFresh
                )
                dispatchTimes.append(res.dispatch)
                reconcileTimes.append(res.reconcile)
                showTimes.append(res.show)
                syncTimes.append(res.syncFirstPaint)
                primaryRenderTimes.append(res.primaryRender)
                thumbsDataTimes.append(res.thumbsData)
                renderDoneTimes.append(res.renderCommit)
                lastStats = res.stats
            }

            log("\n--- Scenario: \(scenario.name) (15 runs, \(allIDs.count) windows) ---")
            log("  dispatch:                 \(summarize(dispatchTimes))")
            log("  reconcile + sort:         \(summarize(reconcileTimes))")
            log("  panelController.show:     \(summarize(showTimes))")
            log("  Total sync first-paint:   \(summarize(syncTimes))")
            log("  Wave 1 PRIMARY RENDER:    \(summarize(primaryRenderTimes))")
            log("  thumbsData (=log metric): \(summarize(thumbsDataTimes))")
            log("  TOTAL to RENDER DONE:     \(summarize(renderDoneTimes))")
            if let st = lastStats {
                log("  last stats: total=\(st.totalWindows) fresh=\(st.alreadyFreshCount) hw=\(st.hwCapturedCount) sck=\(st.sckFallbackCount)")
            }
        }

        let report = lines.joined(separator: "\n") + "\n"
        if let outputPath, !outputPath.isEmpty {
            try? report.write(toFile: outputPath, atomically: true, encoding: .utf8)
        }
        return report
    }
}
