import AppKit
import CoreGraphics
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// Single-pass thumbnail processor: downscales, trims transparent/drop-shadow margins
/// (preserving transparent/vibrancy windows like Ghostty), and rejects blank GPU placeholders.
public enum ThumbnailQuality {
    public static func processThumbnail(
        _ cgImage: CGImage,
        maxWidth: Int = 560,
        maxHeight: Int = 350,
        alphaThreshold: UInt8 = 180
    ) -> CGImage? {
        let srcW = cgImage.width, srcH = cgImage.height
        guard srcW >= 4, srcH >= 4 else { return nil }

        let (width, height): (Int, Int) = {
            if srcW <= maxWidth && srcH <= maxHeight { return (srcW, srcH) }
            let scale = min(Double(maxWidth) / Double(srcW), Double(maxHeight) / Double(srcH))
            return (max(4, Int(round(Double(srcW) * scale))), max(4, Int(round(Double(srcH) * scale))))
        }()

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = (cgImage.colorSpace?.model == .rgb && cgImage.colorSpace?.numberOfComponents == 3)
            ? cgImage.colorSpace!
            : CGColorSpaceCreateDeviceRGB()
        // Native little-endian BGRA (B=0, G=1, R=2, A=3) avoids per-pixel channel swizzling on macOS.
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let (crop, isBlank): (CGRect, Bool) = pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return (.zero, true) }
            let crop = opaqueCropRect(base: base, width: width, height: height, bytesPerRow: bytesPerRow, alphaThreshold: alphaThreshold)
            let blank = isBlankRegion(
                base: base,
                cropX: Int(crop.origin.x), cropY: Int(crop.origin.y),
                cropW: Int(crop.size.width), cropH: Int(crop.size.height),
                bytesPerRow: bytesPerRow
            )
            return (crop, blank)
        }

        guard !isBlank, let scaledImage = ctx.makeImage() else { return nil }
        if crop == CGRect(x: 0, y: 0, width: width, height: height) { return scaledImage }
        return scaledImage.cropping(to: crop) ?? scaledImage
    }

    private static func opaqueCropRect(
        base: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        alphaThreshold: UInt8
    ) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard width >= 16, height >= 16 else { return full }

        // Fast O(W+H) border probe: if all 4 edges already have an opaque pixel, skip interior scan.
        let lastRow = (height - 1) * bytesPerRow
        let lastCol = (width - 1) * 4
        let touchesAllEdges = (0..<width).contains { base[$0 * 4 + 3] >= alphaThreshold }
            && (0..<width).contains { base[lastRow + $0 * 4 + 3] >= alphaThreshold }
            && (0..<height).contains { base[$0 * bytesPerRow + 3] >= alphaThreshold }
            && (0..<height).contains { base[$0 * bytesPerRow + lastCol + 3] >= alphaThreshold }
        if touchesAllEdges { return full }

        var minY = height, maxY = -1, minX = width, maxX = -1, opaqueCount = 0
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow)
            var rowHit = false
            for x in 0..<width where row[x * 4 + 3] >= alphaThreshold {
                opaqueCount += 1
                rowHit = true
                if x < minX { minX = x }
                if x > maxX { maxX = x }
            }
            if rowHit {
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }

        guard minX <= maxX, minY <= maxY else { return full }
        let cw = maxX - minX + 1, ch = maxY - minY + 1
        guard cw >= 16, ch >= 16,
              !(minX == 0 && minY == 0 && cw == width && ch == height),
              Double(cw) / Double(width) >= 0.45,
              Double(ch) / Double(height) >= 0.45,
              Double(opaqueCount) / Double(cw * ch) >= 0.60 else {
            return full
        }
        return CGRect(x: minX, y: minY, width: cw, height: ch)
    }

    private static func isBlankRegion(
        base: UnsafePointer<UInt8>,
        cropX: Int, cropY: Int, cropW: Int, cropH: Int,
        bytesPerRow: Int
    ) -> Bool {
        let step = max(1, max(cropW, cropH) / 320)
        let sampledW = (cropW + step - 1) / step
        let sampledH = (cropH + step - 1) / step
        let minVaried = max(12, (sampledW * sampledH) / 2500)
        let threshold = 14

        var refStrong = (-1, -1, -1), variedStrong = 0
        var refInterior = (-1, -1, -1), variedInterior = 0
        var multiRunRows = 0

        let xEnd = cropX + cropW, yEnd = cropY + cropH
        let rowStepBytes = step * bytesPerRow, colStepBytes = step * 4

        @inline(__always)
        func recordSample(r: Int, g: Int, b: Int, ref: inout (Int, Int, Int), count: inout Int) -> Bool {
            if ref.0 < 0 {
                ref = (r, g, b)
                return false
            }
            if abs(r - ref.0) > threshold || abs(g - ref.1) > threshold || abs(b - ref.2) > threshold {
                count += 1
                return count >= minVaried
            }
            return false
        }

        for y in stride(from: cropY, to: yEnd, by: step) {
            let rowBase = base.advanced(by: y * bytesPerRow)
            var runsInRow = 0, inRun = false, sawGap = true

            for x in stride(from: cropX, to: xEnd, by: step) {
                let off = x * 4
                let a = Int(rowBase[off + 3])

                if a >= 120 {
                    if !inRun && sawGap { runsInRow += 1; inRun = true; sawGap = false }
                } else if a < 40 {
                    inRun = false; sawGap = true
                }
                guard a >= 96 else { continue }

                let pb = Int(rowBase[off]), pg = Int(rowBase[off + 1]), pr = Int(rowBase[off + 2])
                let r = (a == 255) ? pr : min(255, (pr * 255 + (a >> 1)) / a)
                let g = (a == 255) ? pg : min(255, (pg * 255 + (a >> 1)) / a)
                let b = (a == 255) ? pb : min(255, (pb * 255 + (a >> 1)) / a)

                if a >= 200, recordSample(r: r, g: g, b: b, ref: &refStrong, count: &variedStrong) {
                    return false
                }
                if x >= cropX + step, x + step < xEnd, y >= cropY + step, y + step < yEnd,
                   rowBase[off - colStepBytes + 3] >= 96, rowBase[off + colStepBytes + 3] >= 96,
                   base[y * bytesPerRow - rowStepBytes + off + 3] >= 96,
                   base[y * bytesPerRow + rowStepBytes + off + 3] >= 96,
                   recordSample(r: r, g: g, b: b, ref: &refInterior, count: &variedInterior) {
                    return false
                }
            }
            if runsInRow >= 3 {
                multiRunRows += 1
                if multiRunRows >= 3 { return false }
            }
        }
        return true
    }
}

/// Captures and caches live window preview thumbnails with two-wave SkyLight hardware capture
/// and automatic ScreenCaptureKit fallback.
@MainActor
public final class ThumbnailProvider {
    private var cache: [CGWindowID: NSImage] = [:]
    private var lastCapturedNs: [CGWindowID: UInt64] = [:]
    private var liveStageManagerOffStageIDs = Set<CGWindowID>()
    private var detectedStageManagerOffStageIDs = Set<CGWindowID>()
    private var unavailableWindowIDs = Set<CGWindowID>()
    private var blankCooldownUntilNs: [CGWindowID: UInt64] = [:]
    private var dirtyWindowIDs = Set<CGWindowID>()
    private var lruOrder: [CGWindowID] = []
    private let maxCacheEntries = 64
    private var isCaptureBlocked = false

    public init() {}

    public func cachedThumbnail(for windowID: CGWindowID) -> NSImage? {
        cache[windowID]
    }

    public func isFresh(_ windowID: CGWindowID, maxAgeMs: Double) -> Bool {
        isFresh(windowID, maxAgeMs: maxAgeMs, nowNs: DispatchTime.now().uptimeNanoseconds)
    }

    internal func isFresh(_ windowID: CGWindowID, maxAgeMs: Double, nowNs: UInt64) -> Bool {
        guard cache[windowID] != nil, let ts = lastCapturedNs[windowID] else { return false }
        guard nowNs >= ts else { return true }
        return Double(nowNs - ts) / 1_000_000.0 <= maxAgeMs
    }

    public func updateStageManagerOffStage(_ ids: Set<CGWindowID>) {
        liveStageManagerOffStageIDs = ids
    }

    public func shouldSkipStageManagerCapture(
        _ windowID: CGWindowID,
        supportsFullSizeCapture: Bool = PrivateAPIs.supportsSkyLightFullSizeCapture
    ) -> Bool {
        detectedStageManagerOffStageIDs.contains(windowID)
            || (!supportsFullSizeCapture && liveStageManagerOffStageIDs.contains(windowID))
    }

    public func isStageManagerOffStage(_ windowID: CGWindowID) -> Bool {
        liveStageManagerOffStageIDs.contains(windowID) || detectedStageManagerOffStageIDs.contains(windowID)
    }

    /// Marks a window as actively on-stage and dirty so its thumbnail refreshes on the next switcher session.
    public func markWindowActive(_ windowID: CGWindowID) {
        liveStageManagerOffStageIDs.remove(windowID)
        detectedStageManagerOffStageIDs.remove(windowID)
        unavailableWindowIDs.remove(windowID)
        blankCooldownUntilNs.removeValue(forKey: windowID)
        dirtyWindowIDs.insert(windowID)
    }

    private func isInBlankCooldown(_ windowID: CGWindowID, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard let until = blankCooldownUntilNs[windowID] else { return false }
        if nowNs < until { return true }
        blankCooldownUntilNs.removeValue(forKey: windowID)
        return false
    }

    public func invalidate(windowID: CGWindowID) {
        cache.removeValue(forKey: windowID)
        lastCapturedNs.removeValue(forKey: windowID)
        liveStageManagerOffStageIDs.remove(windowID)
        detectedStageManagerOffStageIDs.remove(windowID)
        unavailableWindowIDs.remove(windowID)
        blankCooldownUntilNs.removeValue(forKey: windowID)
        dirtyWindowIDs.remove(windowID)
        lruOrder.removeAll { $0 == windowID }
    }

    public func resetCaptureBlocked() {
        isCaptureBlocked = false
    }

    internal struct CaptureWavePlan: Equatable {
        /// Wave 1: Active window (if stale) + uncached on-screen visible windows.
        let priorityIDs: [CGWindowID]
        /// Wave 2: Dirty/stale cached visible windows + overflow/off-screen windows.
        let deferredIDs: [CGWindowID]

        var allUrgentIDs: [CGWindowID] { priorityIDs + deferredIDs }
    }

    internal func planCaptureWaves(
        for windowIDs: [CGWindowID],
        onScreenWindowIDs: Set<CGWindowID>,
        activeWindowID: CGWindowID?,
        activeFreshnessMs: Double,
        backgroundFreshnessMs: Double,
        visibleLimit: Int?,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        supportsFullSizeCapture: Bool = PrivateAPIs.supportsSkyLightFullSizeCapture
    ) -> CaptureWavePlan {
        let visibleCutoff = visibleLimit.map { max(1, $0) } ?? windowIDs.count
        var priorityIDs: [CGWindowID] = []
        var visibleDirtyIDs: [CGWindowID] = []
        var visibleStaleIDs: [CGWindowID] = []
        var overflowIDs: [CGWindowID] = []

        for (idx, wid) in windowIDs.enumerated() {
            if shouldSkipStageManagerCapture(wid, supportsFullSizeCapture: supportsFullSizeCapture)
                || isInBlankCooldown(wid, nowNs: nowNs) {
                continue
            }

            let hasCache = cache[wid] != nil
            let isVisible = idx < visibleCutoff

            if wid == activeWindowID {
                if !hasCache || !isFresh(wid, maxAgeMs: activeFreshnessMs, nowNs: nowNs) {
                    priorityIDs.append(wid)
                }
            } else if !hasCache {
                if isVisible && onScreenWindowIDs.contains(wid) {
                    priorityIDs.append(wid)
                } else {
                    overflowIDs.append(wid)
                }
            } else if onScreenWindowIDs.contains(wid) && !unavailableWindowIDs.contains(wid) {
                if dirtyWindowIDs.contains(wid) && !isFresh(wid, maxAgeMs: activeFreshnessMs, nowNs: nowNs) {
                    if isVisible { visibleDirtyIDs.append(wid) } else { overflowIDs.append(wid) }
                } else if !isFresh(wid, maxAgeMs: backgroundFreshnessMs, nowNs: nowNs) {
                    if isVisible { visibleStaleIDs.append(wid) } else { overflowIDs.append(wid) }
                }
            }
        }

        if let activeWindowID, let idx = priorityIDs.firstIndex(of: activeWindowID), idx > 0 {
            priorityIDs.remove(at: idx)
            priorityIDs.insert(activeWindowID, at: 0)
        }
        return CaptureWavePlan(priorityIDs: priorityIDs, deferredIDs: visibleDirtyIDs + visibleStaleIDs + overflowIDs)
    }

    /// Two-wave hybrid thumbnail refresh for an active switcher session.
    /// Spawns Wave 1 hardware capture immediately on a detached worker before returning so GPU readback
    /// overlaps with SwiftUI view updates and panel presentation.
    public func refreshThumbnailsBatch(
        for windowIDs: [CGWindowID],
        onScreenWindowIDs: Set<CGWindowID>,
        activeWindowID: CGWindowID? = nil,
        windowSizes: [CGWindowID: CGSize] = [:],
        stageManagerOffStageIDs: Set<CGWindowID>? = nil,
        activeFreshnessMs: Double = 600,
        backgroundFreshnessMs: Double = 60_000,
        targetWidth: Int = 480,
        targetHeight: Int = 300,
        visibleLimit: Int? = nil,
        onBatchUpdate: @escaping @MainActor ([CGWindowID: NSImage]) -> Void,
        onComplete: (@MainActor () -> Void)? = nil
    ) -> Task<Void, Never> {
        if let stageManagerOffStageIDs {
            updateStageManagerOffStage(stageManagerOffStageIDs)
        }
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return Task { onComplete?() }
        }

        if let activeWindowID, !(stageManagerOffStageIDs?.contains(activeWindowID) ?? false) {
            liveStageManagerOffStageIDs.remove(activeWindowID)
            detectedStageManagerOffStageIDs.remove(activeWindowID)
            unavailableWindowIDs.remove(activeWindowID)
        }

        let plan = planCaptureWaves(
            for: windowIDs,
            onScreenWindowIDs: onScreenWindowIDs,
            activeWindowID: activeWindowID,
            activeFreshnessMs: activeFreshnessMs,
            backgroundFreshnessMs: backgroundFreshnessMs,
            visibleLimit: visibleLimit
        )
        let urgentIDs = plan.allUrgentIDs
        guard !urgentIDs.isEmpty else {
            return Task { onComplete?() }
        }

        if PrivateAPIs.supportsHardwareCapture {
            let initialBatch = plan.priorityIDs.isEmpty ? plan.deferredIDs : plan.priorityIDs
            let remainingBatch = plan.priorityIDs.isEmpty ? [] : plan.deferredIDs
            let initialTask = Self.launchHardwareCaptureTask(
                windowIDs: initialBatch, windowSizes: windowSizes,
                targetWidth: targetWidth, targetHeight: targetHeight
            )

            return Task { [weak self] in
                guard let self else { initialTask.cancel(); return }
                let outcome = await withTaskCancellationHandler {
                    await initialTask.value
                } onCancel: {
                    initialTask.cancel()
                }
                guard !Task.isCancelled else { return }

                var capturedIDs = Set(self.commitHardwareCaptureOutcome(outcome, onBatchUpdate: onBatchUpdate).keys)

                if !remainingBatch.isEmpty {
                    let deferredTask = Self.launchHardwareCaptureTask(
                        windowIDs: remainingBatch, windowSizes: windowSizes,
                        targetWidth: targetWidth, targetHeight: targetHeight
                    )
                    let deferredOutcome = await withTaskCancellationHandler {
                        await deferredTask.value
                    } onCancel: {
                        deferredTask.cancel()
                    }
                    guard !Task.isCancelled else { return }
                    capturedIDs.formUnion(self.commitHardwareCaptureOutcome(deferredOutcome, onBatchUpdate: onBatchUpdate).keys)
                }

                // Never fall back to ScreenCaptureKit when SkyLight full-size capture is active.
                if !PrivateAPIs.supportsSkyLightFullSizeCapture {
                    let now = DispatchTime.now().uptimeNanoseconds
                    let missing = urgentIDs.filter {
                        !capturedIDs.contains($0) && self.cache[$0] == nil
                            && !self.isStageManagerOffStage($0) && !self.isInBlankCooldown($0, nowNs: now)
                    }
                    if !missing.isEmpty {
                        await self.captureSCKBatch(
                            windowIDs: missing, targetWidth: targetWidth, targetHeight: targetHeight,
                            onBatchUpdate: onBatchUpdate
                        )
                        guard !Task.isCancelled else { return }
                    }
                }
                onComplete?()
            }
        }

        return Task { [weak self] in
            guard let self else { return }
            await self.captureSCKBatch(
                windowIDs: urgentIDs, targetWidth: targetWidth, targetHeight: targetHeight,
                onBatchUpdate: onBatchUpdate
            )
            guard !Task.isCancelled else { return }
            onComplete?()
        }
    }

    // MARK: - Capture Backends

    private struct HardwareCaptureBatchOutcome: Sendable {
        var processedCGs: [CGWindowID: CGImage] = [:]
        var stageManagerOffStage = Set<CGWindowID>()
        var unavailable = Set<CGWindowID>()
        var blank = Set<CGWindowID>()
    }

    private nonisolated static func launchHardwareCaptureTask(
        windowIDs: [CGWindowID],
        windowSizes: [CGWindowID: CGSize],
        targetWidth: Int,
        targetHeight: Int
    ) -> Task<HardwareCaptureBatchOutcome, Never> {
        let requests = windowIDs.map { (id: $0, expectedSize: windowSizes[$0]) }

        enum WindowOutcome: Sendable {
            case processed(CGWindowID, CGImage)
            case blank(CGWindowID)
            case stageManagerOffStage(CGWindowID)
            case unavailable(CGWindowID)
            case cancelled
        }

        return Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled, !requests.isEmpty else { return HardwareCaptureBatchOutcome() }

            @Sendable func captureOne(_ req: (id: CGWindowID, expectedSize: CGSize?)) -> WindowOutcome {
                if Task.isCancelled { return .cancelled }
                switch PrivateAPIs.captureWindowFast(windowID: req.id, expectedSize: req.expectedSize) {
                case .captured(let raw):
                    if Task.isCancelled { return .cancelled }
                    if let processed = ThumbnailQuality.processThumbnail(raw, maxWidth: targetWidth, maxHeight: targetHeight) {
                        return .processed(req.id, processed)
                    }
                    return .blank(req.id)
                case .stageManagerOffStage: return .stageManagerOffStage(req.id)
                case .unavailable: return .unavailable(req.id)
                }
            }

            let outcomes: [WindowOutcome]
            if requests.count == 1 {
                outcomes = [captureOne(requests[0])]
            } else {
                final class Slots: @unchecked Sendable {
                    var results: [WindowOutcome]
                    let nextIdx = OSAllocatedUnfairLock(initialState: 0)
                    init(count: Int) { self.results = Array(repeating: .cancelled, count: count) }
                }
                let slots = Slots(count: requests.count)
                DispatchQueue.concurrentPerform(iterations: min(6, requests.count)) { _ in
                    while !Task.isCancelled {
                        let idx = slots.nextIdx.withLock { cur -> Int in
                            let i = cur; if cur < requests.count { cur += 1 }; return i
                        }
                        guard idx < requests.count else { break }
                        slots.results[idx] = captureOne(requests[idx])
                    }
                }
                outcomes = slots.results
            }

            guard !Task.isCancelled else { return HardwareCaptureBatchOutcome() }
            var batch = HardwareCaptureBatchOutcome()
            for item in outcomes {
                switch item {
                case .processed(let wid, let img): batch.processedCGs[wid] = img
                case .blank(let wid): batch.blank.insert(wid)
                case .stageManagerOffStage(let wid): batch.stageManagerOffStage.insert(wid)
                case .unavailable(let wid): batch.unavailable.insert(wid)
                case .cancelled: break
                }
            }
            return batch
        }
    }

    private func commitHardwareCaptureOutcome(
        _ outcome: HardwareCaptureBatchOutcome,
        onBatchUpdate: (@MainActor ([CGWindowID: NSImage]) -> Void)?
    ) -> [CGWindowID: NSImage] {
        let now = DispatchTime.now().uptimeNanoseconds
        detectedStageManagerOffStageIDs.formUnion(outcome.stageManagerOffStage)
        unavailableWindowIDs.formUnion(outcome.unavailable)
        for wid in outcome.blank { blankCooldownUntilNs[wid] = now + 5_000_000_000 }
        guard !outcome.processedCGs.isEmpty else { return [:] }

        var nsImages: [CGWindowID: NSImage] = [:]
        nsImages.reserveCapacity(outcome.processedCGs.count)
        for (wid, cgImg) in outcome.processedCGs {
            detectedStageManagerOffStageIDs.remove(wid)
            unavailableWindowIDs.remove(wid)
            blankCooldownUntilNs.removeValue(forKey: wid)
            let image = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            store(image, for: wid, capturedAtNs: now)
            nsImages[wid] = image
        }
        onBatchUpdate?(nsImages)
        return nsImages
    }

    private struct CaptureJob: @unchecked Sendable {
        let windowID: CGWindowID
        let filter: SCContentFilter
        let config: SCStreamConfiguration
    }

    /// ScreenCaptureKit parallel fallback used only when SkyLight hardware capture is unavailable.
    private func captureSCKBatch(
        windowIDs: [CGWindowID],
        targetWidth: Int,
        targetHeight: Int,
        onBatchUpdate: (@MainActor ([CGWindowID: NSImage]) -> Void)?
    ) async {
        guard !windowIDs.isEmpty else { return }
        let alreadyCached = Set(cache.keys)

        let succeeded: Bool = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            guard let scContent = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
                return false
            }
            guard !Task.isCancelled else { return true }

            let scByID = Dictionary(uniqueKeysWithValues: scContent.windows.map { ($0.windowID, $0) })
            let jobs: [CaptureJob] = windowIDs
                .compactMap { scByID[$0] }
                .filter { $0.frame.width >= 50 && $0.frame.height >= 50 }
                .sorted { lhs, rhs in
                    if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
                    let lCached = alreadyCached.contains(lhs.windowID)
                    let rCached = alreadyCached.contains(rhs.windowID)
                    return lCached != rCached ? !lCached : false
                }
                .map { scWin in
                    CaptureJob(
                        windowID: scWin.windowID,
                        filter: SCContentFilter(desktopIndependentWindow: scWin),
                        config: Self.makeSCKConfig(windowFrame: scWin.frame, targetWidth: targetWidth, targetHeight: targetHeight)
                    )
                }
            guard !jobs.isEmpty else { return true }

            await withTaskGroup(of: (CGWindowID, CGImage?)?.self) { group in
                var nextIdx = 0
                func enqueueNext() {
                    guard nextIdx < jobs.count, !Task.isCancelled else { return }
                    let job = jobs[nextIdx]; nextIdx += 1
                    group.addTask {
                        guard !Task.isCancelled,
                              let raw = try? await SCScreenshotManager.captureImage(contentFilter: job.filter, configuration: job.config) else {
                            return nil
                        }
                        return (job.windowID, ThumbnailQuality.processThumbnail(raw, maxWidth: targetWidth, maxHeight: targetHeight))
                    }
                }
                for _ in 0..<min(4, jobs.count) { enqueueNext() }
                for await outcome in group {
                    enqueueNext()
                    guard !Task.isCancelled, let (wid, processed) = outcome, let processed else { continue }
                    await MainActor.run { [weak self] in
                        let image = NSImage(cgImage: processed, size: NSSize(width: processed.width, height: processed.height))
                        self?.store(image, for: wid, capturedAtNs: DispatchTime.now().uptimeNanoseconds)
                        onBatchUpdate?([wid: image])
                    }
                }
            }
            return true
        }.value

        if !succeeded { isCaptureBlocked = true }
    }

    private nonisolated static func makeSCKConfig(windowFrame: CGRect, targetWidth: Int, targetHeight: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let aspect = windowFrame.width / max(1, windowFrame.height)
        if aspect >= Double(targetWidth) / Double(targetHeight) {
            config.width = targetWidth
            config.height = max(1, Int(Double(targetWidth) / aspect))
        } else {
            config.height = targetHeight
            config.width = max(1, Int(Double(targetHeight) * aspect))
        }
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .nominal
        return config
    }

    internal func store(_ image: NSImage, for windowID: CGWindowID, capturedAtNs: UInt64) {
        cache[windowID] = image
        lastCapturedNs[windowID] = capturedAtNs
        dirtyWindowIDs.remove(windowID)
        lruOrder.removeAll { $0 == windowID }
        lruOrder.append(windowID)
        while lruOrder.count > maxCacheEntries, let evicted = lruOrder.first {
            lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
            lastCapturedNs.removeValue(forKey: evicted)
            dirtyWindowIDs.remove(evicted)
        }
    }
}
