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
    public var thumbsCompleteMs: Double?
    public var axCompleteMs: Double?
    public var alreadyFreshCount: Int = 0
    public var hwCapturedCount: Int = 0
    public var sckFallbackCount: Int = 0
    public var usedHardwareCapture: Bool = false

    public var summaryLine: String {
        let thumbsStr = thumbsCompleteMs.map { String(format: "%.2f", $0) } ?? "-"
        let axStr = axCompleteMs.map { String(format: "%.2f", $0) } ?? "-"
        return String(
            format: "session=#%llu wins=%d dispatch=%.2fms reconcile=%.2fms show=%.2fms firstPaint=%.2fms thumbsDone=%@ms axDone=%@ms (fresh=%d hw=%d sck=%d)",
            sessionID, windowCount, dispatchMs, reconcileMs, panelShowMs, firstPaintSyncMs,
            thumbsStr, axStr, alreadyFreshCount, hwCapturedCount, sckFallbackCount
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

    public func markThumbnailsComplete(sessionID: UInt64, stats: ThumbnailRefreshStats) {
        guard sessionID == activeSessionID, var record = activeRecord else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        record.thumbsCompleteMs = Self.elapsedMs(from: activeOriginNs, to: now)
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
        log("supportsHardwareCapture: \(PrivateAPIs.supportsHardwareCapture)")

        let discovery = WindowDiscovery()
        let mru = MRUTracker()
        let thumbnailProvider = ThumbnailProvider()
        let viewModel = SwitcherViewModel()
        let panelController = SwitcherPanelController(viewModel: viewModel)

        // Pre-warm UI (matches AppCoordinator.start())
        let tWarmUI0 = nowNs()
        panelController.warmUp()
        let tWarmUI1 = nowNs()
        log(String(format: "Startup panelController.warmUp(): %.2fms", ms(tWarmUI0, tWarmUI1)))

        // Initial discovery & icon cache warm-up (matches AppCoordinator.start())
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
        let onScreenIDs = snapshot.onScreenWindowIDs.intersection(Set(allIDs))
        let windowSizes = Dictionary(uniqueKeysWithValues: snapshot.windows.map { ($0.id, $0.frame.size) })
        let activeID = snapshot.activeWindowID ?? allIDs.first

        // Warm up thumbnails (matches AppCoordinator.start())
        if hasSC && !allIDs.isEmpty {
            let tW0 = nowNs()
            let t = thumbnailProvider.refreshThumbnailsBatch(
                for: allIDs,
                onScreenWindowIDs: Set(allIDs),
                activeWindowID: activeID,
                windowSizes: windowSizes,
                stageManagerOffStageIDs: snapshot.stageManagerOffStageWindowIDs,
                activeFreshnessMs: 0,
                backgroundFreshnessMs: 0,
                onBatchUpdate: { _ in }
            )
            await t.value
            let tW1 = nowNs()
            let cachedCount = allIDs.filter { thumbnailProvider.cachedThumbnail(for: $0) != nil }.count
            log(String(format: "Startup thumbnail warmUp (%d/%d cached): %.2fms", cachedCount, allIDs.count, ms(tW0, tW1)))

            if let targetID = activeID {
                var fastSingle: [Double] = []
                var procSingle: [Double] = []
                for _ in 0..<10 {
                    let s = nowNs()
                    let res = PrivateAPIs.captureWindowFast(windowID: targetID, expectedSize: windowSizes[targetID])
                    let mid = nowNs()
                    if case .captured(let cg) = res {
                        _ = ThumbnailQuality.processThumbnail(cg, maxWidth: 560, maxHeight: 350)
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

        // Scenario 1: Realistic Cmd pressed 50ms before Tab (modifier pre-reconcile + pre-capture)
        // Scenario 2: Simultaneous 0ms Cmd+Tab after idle background freshness keeper (within 600ms freshness window)
        // Scenario 3: Forced live active-window WindowServer recapture on every Cmd+Tab (0ms lead, freshnessMs=0)
        for mode in ["realistic_cmd_down_50ms", "simultaneous_0ms_with_bg_keeper", "forced_live_active_recapture"] {
            var dispatchTimes: [Double] = []
            var reconcileTimes: [Double] = []
            var uiTimes: [Double] = []
            var syncTimes: [Double] = []
            var totalThumbTimes: [Double] = []
            var lastStats: ThumbnailRefreshStats?

            // Pick the real active on-stage window (same window that captureWindowFast succeeded on)
            let activeNonBlankID = activeID ?? snapshot.windows.first(where: {
                onScreenIDs.contains($0.id) && thumbnailProvider.cachedThumbnail(for: $0.id) != nil
            })?.id

            for _ in 0..<20 {
                var preReconciled: DiscoveredWindows?
                if mode == "realistic_cmd_down_50ms" {
                    let preIDs = allIDs.filter { onScreenIDs.contains($0) }
                    thumbnailProvider.preCaptureOnModifierDown(
                        windowIDs: preIDs,
                        windowSizes: windowSizes,
                        stageManagerOffStageIDs: snapshot.stageManagerOffStageWindowIDs,
                        minIntervalMs: 0,
                        freshnessMs: 0
                    )
                    preReconciled = await discovery.fastReconcileAsync(
                        cached: snapshot,
                        includeMinimized: true,
                        includeAllSpaces: true,
                        mruHeadWindowID: mru.snapshot.first
                    )
                    try? await Task.sleep(for: .milliseconds(50))
                } else if mode == "simultaneous_0ms_with_bg_keeper" {
                    // Simulate background keeper having run recently
                    preReconciled = snapshot
                    try? await Task.sleep(for: .milliseconds(10))
                } else {
                    try? await Task.sleep(for: .milliseconds(30))
                }

                let tOrigin = nowNs()
                await withCheckedContinuation { cont in
                    DispatchQueue.main.async { cont.resume() }
                }
                let tAfterDispatch = nowNs()

                let fast: DiscoveredWindows
                if let preReconciled {
                    fast = preReconciled
                } else {
                    fast = discovery.fastReconcile(
                        cached: snapshot,
                        includeMinimized: true,
                        includeAllSpaces: true,
                        mruHeadWindowID: mru.snapshot.first
                    )
                }
                let ordered = mru.sort(windows: fast.windows, minimizedAtEnd: true, activeWindowID: fast.activeWindowID)
                let tAfterReconcile = nowNs()

                let items: [SwitcherWindowItem] = ordered.map { win in
                    SwitcherWindowItem(
                        info: win,
                        appIcon: iconCache[win.pid] ?? fallbackIcon,
                        thumbnail: thumbnailProvider.cachedThumbnail(for: win.id)
                    )
                }
                let cols = panelController.computeColumns(itemCount: items.count, screenTarget: .mouseScreen, cardSize: .regular)
                viewModel.applySession(
                    items: items,
                    selectedIndex: min(1, max(0, items.count - 1)),
                    columns: cols,
                    cardSize: .regular,
                    showThumbnails: true,
                    triggerSymbol: "⌘"
                )
                CATransaction.flush()
                let tAfterUI = nowNs()

                let activeFresh: Double = (mode == "forced_live_active_recapture") ? 0.0 : 600.0
                let bgFresh: Double = (mode == "forced_live_active_recapture") ? 60_000.0 : 1800.0
                let targetActive = (mode == "forced_live_active_recapture") ? activeNonBlankID : (fast.activeWindowID ?? ordered.first?.id)
                var refreshDoneNs: UInt64 = tAfterUI
                let task = thumbnailProvider.refreshThumbnailsBatch(
                    for: ordered.map(\.id),
                    onScreenWindowIDs: fast.onScreenWindowIDs,
                    activeWindowID: targetActive,
                    windowSizes: windowSizes,
                    stageManagerOffStageIDs: fast.stageManagerOffStageWindowIDs,
                    activeFreshnessMs: activeFresh,
                    backgroundFreshnessMs: bgFresh,
                    onBatchUpdate: { updates in
                        viewModel.updateThumbnails(updates)
                        CATransaction.flush()
                    },
                    onComplete: { stats in
                        refreshDoneNs = nowNs()
                        lastStats = stats
                    }
                )
                await task.value
                if refreshDoneNs == tAfterUI {
                    refreshDoneNs = nowNs()
                }

                dispatchTimes.append(ms(tOrigin, tAfterDispatch))
                reconcileTimes.append(ms(tAfterDispatch, tAfterReconcile))
                uiTimes.append(ms(tAfterReconcile, tAfterUI))
                syncTimes.append(ms(tOrigin, tAfterUI))
                totalThumbTimes.append(ms(tOrigin, refreshDoneNs))
            }

            let peak = totalThumbTimes.max() ?? 0
            log("\n--- Scenario: \(mode) (20 runs, \(allIDs.count) windows) ---")
            log("  dispatch:                 \(summarize(dispatchTimes))")
            log("  reconcile + sort:         \(summarize(reconcileTimes))")
            log("  ViewModel + flush:        \(summarize(uiTimes))")
            log("  Total sync first-paint:   \(summarize(syncTimes))")
            log("  TOTAL to ALL thumbs done: \(summarize(totalThumbTimes))  [\(peak < 16.0 ? "PASS < 16ms" : "EXCEEDS 16ms")]")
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
