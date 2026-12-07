import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Telemetry returned when a switcher thumbnail refresh cycle completes.
public struct ThumbnailRefreshStats: Sendable {
    public let totalWindows: Int
    public let alreadyFreshCount: Int
    public let hwCapturedCount: Int
    public let sckFallbackCount: Int
    public let usedHardwareCapture: Bool

    public init(
        totalWindows: Int,
        alreadyFreshCount: Int,
        hwCapturedCount: Int,
        sckFallbackCount: Int,
        usedHardwareCapture: Bool
    ) {
        self.totalWindows = totalWindows
        self.alreadyFreshCount = alreadyFreshCount
        self.hwCapturedCount = hwCapturedCount
        self.sckFallbackCount = sckFallbackCount
        self.usedHardwareCapture = usedHardwareCapture
    }
}

/// Fast heuristic to detect blank/purged GPU placeholder frames (e.g. solid gray/black or transparent
/// captures returned by WindowServer for off-stage/occluded WebKit/Metal windows) while preserving
/// transparent/vibrancy windows (e.g. Ghostty with `background-opacity = 0`) and sparse terminals.
public enum ThumbnailQuality {
    /// Combined single-pass thumbnail pipeline: downscales to fit `maxWidth x maxHeight`,
    /// trims transparent/drop-shadow margins (while preserving transparent terminals like Ghostty),
    /// and rejects blank/solid-color GPU placeholders — all in a SINGLE `CGContext` draw and
    /// a SINGLE unsafe-pointer pixel pass (~0.2-0.5ms per window on Apple Silicon).
    public static func processThumbnail(
        _ cgImage: CGImage,
        maxWidth: Int = 560,
        maxHeight: Int = 350,
        alphaThreshold: UInt8 = 180
    ) -> CGImage? {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth >= 4, srcHeight >= 4 else { return nil }

        // 1. Compute scaled dimensions fitting inside maxWidth x maxHeight
        let width: Int
        let height: Int
        if srcWidth <= maxWidth && srcHeight <= maxHeight {
            width = srcWidth
            height = srcHeight
        } else {
            let scale = min(Double(maxWidth) / Double(srcWidth), Double(maxHeight) / Double(srcHeight))
            width = max(4, Int(round(Double(srcWidth) * scale)))
            height = max(4, Int(round(Double(srcHeight) * scale)))
        }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        // Match source RGB color space (e.g. Display P3) to avoid expensive software ICC color conversion
        let colorSpace: CGColorSpace = {
            if let src = cgImage.colorSpace, src.model == .rgb, src.numberOfComponents == 3 {
                return src
            }
            return CGColorSpaceCreateDeviceRGB()
        }()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 2. Single-pass opaque bounding box + blank placeholder check on the scaled buffer
        var cropX = 0
        var cropY = 0
        var cropW = width
        var cropH = height

        let isBlank: Bool = pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }

            // 2a. Find opaque bounds for shadow/margin trimming (when image is large enough to trim)
            if width >= 16 && height >= 16 {
                var minY = height
                var maxY = -1
                var minX = width
                var maxX = -1
                var opaquePixelCount = 0

                for y in 0..<height {
                    let rowPtr = base.advanced(by: y * bytesPerRow)
                    var rowHasOpaque = false
                    for x in 0..<width {
                        if rowPtr[x * 4 + 3] >= alphaThreshold {
                            opaquePixelCount += 1
                            rowHasOpaque = true
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                        }
                    }
                    if rowHasOpaque {
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }

                if minX <= maxX && minY <= maxY {
                    let cw = maxX - minX + 1
                    let ch = maxY - minY + 1
                    if cw >= 16 && ch >= 16 && !(minX == 0 && minY == 0 && cw == width && ch == height) {
                        let widthRatio = Double(cw) / Double(width)
                        let heightRatio = Double(ch) / Double(height)
                        let opaqueFillRatio = Double(opaquePixelCount) / Double(cw * ch)
                        // Guard against transparent-background windows (e.g. Ghostty background-opacity = 0)
                        if widthRatio >= 0.45 && heightRatio >= 0.45 && opaqueFillRatio >= 0.60 {
                            cropX = minX
                            cropY = minY
                            cropW = cw
                            cropH = ch
                        }
                    }
                }
            }

            // 2b. Blank placeholder check inside [cropX..<cropX+cropW, cropY..<cropY+cropH]
            // Stride down to ~320px long edge so check stays sub-0.2ms while keeping thin text crisp
            let step = max(1, max(cropW, cropH) / 320)
            let sampledW = (cropW + step - 1) / step
            let sampledH = (cropH + step - 1) / step
            let totalSamples = sampledW * sampledH
            let minVariedPixels = max(12, totalSamples / 2500)
            let colorDiffThreshold = 14

            var refStrongR = -1
            var refStrongG = -1
            var refStrongB = -1
            var variedStrongCount = 0

            var refInteriorR = -1
            var refInteriorG = -1
            var refInteriorB = -1
            var variedInteriorCount = 0

            var multiRunRows = 0

            let yEnd = cropY + cropH
            let xEnd = cropX + cropW
            let rowStepBytes = step * bytesPerRow
            let colStepBytes = step * 4

            var y = cropY
            while y < yEnd {
                let rowBase = base.advanced(by: y * bytesPerRow)
                var runsInRow = 0
                var inVisibleRun = false
                var sawGapSinceLastRun = true

                var x = cropX
                while x < xEnd {
                    let offset = x * 4
                    let a = Int(rowBase[offset + 3])

                    if a >= 120 {
                        if !inVisibleRun && sawGapSinceLastRun {
                            runsInRow += 1
                            inVisibleRun = true
                            sawGapSinceLastRun = false
                        }
                    } else if a < 40 {
                        inVisibleRun = false
                        sawGapSinceLastRun = true
                    }

                    if a >= 96 {
                        let pr = Int(rowBase[offset])
                        let pg = Int(rowBase[offset + 1])
                        let pb = Int(rowBase[offset + 2])
                        let r = min(255, (pr * 255 + (a >> 1)) / a)
                        let g = min(255, (pg * 255 + (a >> 1)) / a)
                        let b = min(255, (pb * 255 + (a >> 1)) / a)

                        if a >= 200 {
                            if refStrongR < 0 {
                                refStrongR = r
                                refStrongG = g
                                refStrongB = b
                            } else if abs(r - refStrongR) > colorDiffThreshold
                                        || abs(g - refStrongG) > colorDiffThreshold
                                        || abs(b - refStrongB) > colorDiffThreshold {
                                variedStrongCount += 1
                                if variedStrongCount >= minVariedPixels {
                                    return false
                                }
                            }
                        }

                        if x >= cropX + step && x + step < xEnd && y >= cropY + step && y + step < yEnd {
                            let leftA = rowBase[offset - colStepBytes + 3]
                            let rightA = rowBase[offset + colStepBytes + 3]
                            let upA = base[y * bytesPerRow - rowStepBytes + offset + 3]
                            let downA = base[y * bytesPerRow + rowStepBytes + offset + 3]
                            if leftA >= 96 && rightA >= 96 && upA >= 96 && downA >= 96 {
                                if refInteriorR < 0 {
                                    refInteriorR = r
                                    refInteriorG = g
                                    refInteriorB = b
                                } else if abs(r - refInteriorR) > colorDiffThreshold
                                            || abs(g - refInteriorG) > colorDiffThreshold
                                            || abs(b - refInteriorB) > colorDiffThreshold {
                                    variedInteriorCount += 1
                                    if variedInteriorCount >= minVariedPixels {
                                        return false
                                    }
                                }
                            }
                        }
                    }
                    x += step
                }

                if runsInRow >= 3 {
                    multiRunRows += 1
                    if multiRunRows >= 3 {
                        return false
                    }
                }
                y += step
            }

            return true
        }

        if isBlank {
            return nil
        }

        guard let scaledImage = ctx.makeImage() else {
            return nil
        }
        if cropX == 0 && cropY == 0 && cropW == width && cropH == height {
            return scaledImage
        }
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        return scaledImage.cropping(to: cropRect) ?? scaledImage
    }

    /// Returns `true` if the image appears to be completely transparent or a flat single-color placeholder
    /// with virtually no visual detail.
    public static func isLikelyBlankPlaceholder(_ cgImage: CGImage) -> Bool {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth >= 4, srcHeight >= 4 else { return true }

        // Cap sampling grid at 320px on the long edge so thin terminal text stays crisp
        // (avoiding 16x16 blur-out) while keeping per-window analysis sub-millisecond.
        let maxSampleDim = 320
        let sampleWidth: Int
        let sampleHeight: Int
        if max(srcWidth, srcHeight) <= maxSampleDim {
            sampleWidth = srcWidth
            sampleHeight = srcHeight
        } else if srcWidth >= srcHeight {
            sampleWidth = maxSampleDim
            sampleHeight = max(4, Int(round(Double(srcHeight) * Double(maxSampleDim) / Double(srcWidth))))
        } else {
            sampleHeight = maxSampleDim
            sampleWidth = max(4, Int(round(Double(srcWidth) * Double(maxSampleDim) / Double(srcHeight))))
        }

        let bytesPerRow = sampleWidth * 4
        var pixels = [UInt8](repeating: 0, count: sampleHeight * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: sampleWidth,
            height: sampleHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

        let totalPixels = sampleWidth * sampleHeight
        let minVariedPixels = max(12, totalPixels / 2500)
        let colorDiffThreshold = 14

        return pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }

            var refStrongR = -1
            var refStrongG = -1
            var refStrongB = -1
            var variedStrongCount = 0

            var refInteriorR = -1
            var refInteriorG = -1
            var refInteriorB = -1
            var variedInteriorCount = 0

            var multiRunRows = 0

            for y in 0..<sampleHeight {
                let rowOffset = y * bytesPerRow
                var runsInRow = 0
                var inVisibleRun = false
                var sawGapSinceLastRun = true

                for x in 0..<sampleWidth {
                    let offset = rowOffset + x * 4
                    let a = Int(base[offset + 3])

                    if a >= 120 {
                        if !inVisibleRun && sawGapSinceLastRun {
                            runsInRow += 1
                            inVisibleRun = true
                            sawGapSinceLastRun = false
                        }
                    } else if a < 40 {
                        inVisibleRun = false
                        sawGapSinceLastRun = true
                    }

                    guard a >= 96 else { continue }

                    let pr = Int(base[offset])
                    let pg = Int(base[offset + 1])
                    let pb = Int(base[offset + 2])
                    let r = min(255, (pr * 255 + (a >> 1)) / a)
                    let g = min(255, (pg * 255 + (a >> 1)) / a)
                    let b = min(255, (pb * 255 + (a >> 1)) / a)

                    if a >= 200 {
                        if refStrongR < 0 {
                            refStrongR = r
                            refStrongG = g
                            refStrongB = b
                        } else if abs(r - refStrongR) > colorDiffThreshold
                                    || abs(g - refStrongG) > colorDiffThreshold
                                    || abs(b - refStrongB) > colorDiffThreshold {
                            variedStrongCount += 1
                            if variedStrongCount >= minVariedPixels {
                                return false
                            }
                        }
                    }

                    if x > 0 && x + 1 < sampleWidth && y > 0 && y + 1 < sampleHeight {
                        let leftA = base[offset - 4 + 3]
                        let rightA = base[offset + 4 + 3]
                        let upA = base[offset - bytesPerRow + 3]
                        let downA = base[offset + bytesPerRow + 3]
                        if leftA >= 96 && rightA >= 96 && upA >= 96 && downA >= 96 {
                            if refInteriorR < 0 {
                                refInteriorR = r
                                refInteriorG = g
                                refInteriorB = b
                            } else if abs(r - refInteriorR) > colorDiffThreshold
                                        || abs(g - refInteriorG) > colorDiffThreshold
                                        || abs(b - refInteriorB) > colorDiffThreshold {
                                variedInteriorCount += 1
                                if variedInteriorCount >= minVariedPixels {
                                    return false
                                }
                            }
                        }
                    }
                }

                if runsInRow >= 3 {
                    multiRunRows += 1
                    if multiRunRows >= 3 {
                        return false
                    }
                }
            }

            return true
        }
    }

    /// Crops away transparent margins and translucent macOS drop-shadow padding around a captured window image,
    /// returning the tight opaque window content so thumbnails always fill their card cleanly.
    /// Transparent/vibrancy windows (e.g. Ghostty with `background-opacity = 0`) are preserved uncropped
    /// rather than collapsing to just their titlebar or sparse text bounds.
    public static func trimmingTransparentMargins(
        _ cgImage: CGImage,
        alphaThreshold: UInt8 = 180
    ) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 16, height >= 16 else { return cgImage }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        // Match source RGB color space (e.g. Display P3) to avoid expensive software ICC color conversion
        let colorSpace: CGColorSpace = {
            if let src = cgImage.colorSpace, src.model == .rgb, src.numberOfComponents == 3 {
                return src
            }
            return CGColorSpaceCreateDeviceRGB()
        }()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return cgImage
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minY = height
        var maxY = -1
        var minX = width
        var maxX = -1
        var opaquePixelCount = 0

        pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for y in 0..<height {
                let rowOffset = y * bytesPerRow
                var rowHasOpaque = false
                for x in 0..<width {
                    if base[rowOffset + x * 4 + 3] >= alphaThreshold {
                        opaquePixelCount += 1
                        rowHasOpaque = true
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                    }
                }
                if rowHasOpaque {
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard minX <= maxX, minY <= maxY else { return cgImage }

        let cropWidth = maxX - minX + 1
        let cropHeight = maxY - minY + 1

        guard cropWidth >= 16, cropHeight >= 16 else { return cgImage }
        if minX == 0 && minY == 0 && cropWidth == width && cropHeight == height {
            return cgImage
        }

        let widthRatio = Double(cropWidth) / Double(width)
        let heightRatio = Double(cropHeight) / Double(height)
        let opaqueFillRatio = Double(opaquePixelCount) / Double(cropWidth * cropHeight)
        guard widthRatio >= 0.45, heightRatio >= 0.45, opaqueFillRatio >= 0.60 else {
            return cgImage
        }

        let cropRect = CGRect(x: minX, y: minY, width: cropWidth, height: cropHeight)
        return cgImage.cropping(to: cropRect) ?? cgImage
    }
}

/// Captures and caches live window preview thumbnails with sub-16ms latency:
/// 1) Proactive background & modifier-down pre-capture keeps window snapshots continuously fresh.
/// 2) Primary path uses SkyLight GPU direct batch capture (`CGSHWCaptureWindowList`, gated by
///    `CGPreflightScreenCaptureAccess`) + parallel single-pass pixel processing + batched ViewModel updates.
/// 3) Automatic ScreenCaptureKit (`SCScreenshotManager`) fallback for uncached windows when needed.
@MainActor
public final class ThumbnailProvider {
    private var cache: [CGWindowID: NSImage] = [:]
    private var lastCapturedNs: [CGWindowID: UInt64] = [:]
    /// Windows detected as currently off-stage (e.g. shrunk into macOS Stage Manager sidebar strip)
    /// whose full-resolution cached thumbnails should be preserved without wasting WindowServer IPC.
    private var offStageWindowIDs = Set<CGWindowID>()
    /// Cooldown for windows whose capture repeatedly yields blank placeholders (e.g., empty solid-color notes)
    /// so we never trigger slow ScreenCaptureKit retries on every Cmd+Tab.
    private var blankCooldownUntilNs: [CGWindowID: UInt64] = [:]
    private var lruOrder: [CGWindowID] = []
    private let maxCacheEntries = 64
    /// Prevents repeated ScreenCaptureKit permission popups in the same session if macOS denies capture.
    private var isCaptureBlocked = false
    private var proactiveTask: Task<Void, Never>?
    private var modifierPreCaptureTask: Task<Void, Never>?
    private var lastModifierPreCaptureNs: UInt64 = 0

    public init() {}

    public func cachedThumbnail(for windowID: CGWindowID) -> NSImage? {
        cache[windowID]
    }

    public func isFresh(_ windowID: CGWindowID, maxAgeMs: Double) -> Bool {
        guard cache[windowID] != nil, let ts = lastCapturedNs[windowID] else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= ts else { return true }
        return Double(now - ts) / 1_000_000.0 <= maxAgeMs
    }

    /// Marks a window as actively on-stage (e.g., when it receives focus), clearing any off-stage/blank cooldowns.
    public func markWindowActive(_ windowID: CGWindowID) {
        offStageWindowIDs.remove(windowID)
        blankCooldownUntilNs.removeValue(forKey: windowID)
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
        offStageWindowIDs.remove(windowID)
        blankCooldownUntilNs.removeValue(forKey: windowID)
        lruOrder.removeAll { $0 == windowID }
    }

    public func clearCache() {
        cache.removeAll()
        lastCapturedNs.removeAll()
        offStageWindowIDs.removeAll()
        blankCooldownUntilNs.removeAll()
        lruOrder.removeAll()
    }

    public func resetCaptureBlocked() {
        isCaptureBlocked = false
    }

    /// Speculative pre-capture triggered when the trigger modifier (e.g. Command) is pressed
    /// ~30-150ms before Tab. Refreshes stale on-stage windows via fast WindowServer capture
    /// so thumbnails are already fresh before Cmd+Tab arrives.
    public func preCaptureOnModifierDown(
        windowIDs: [CGWindowID],
        windowSizes: [CGWindowID: CGSize] = [:],
        minIntervalMs: Double = 150,
        freshnessMs: Double = 220
    ) {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return
        }

        let now = DispatchTime.now().uptimeNanoseconds
        if lastModifierPreCaptureNs > 0 && Double(now - lastModifierPreCaptureNs) / 1_000_000.0 < minIntervalMs {
            return
        }

        // Skip known Stage Manager off-stage windows (with cached full-res thumbnails) and blank-cooldown windows
        let stale = windowIDs.filter { wid in
            if offStageWindowIDs.contains(wid) && cache[wid] != nil {
                return false
            }
            if isInBlankCooldown(wid, nowNs: now) {
                return false
            }
            return !isFresh(wid, maxAgeMs: freshnessMs)
        }
        guard !stale.isEmpty else { return }

        lastModifierPreCaptureNs = now
        modifierPreCaptureTask?.cancel()
        modifierPreCaptureTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.captureHardwareBatch(
                windowIDs: stale,
                windowSizes: windowSizes,
                targetWidth: 560,
                targetHeight: 350,
                onBatchUpdate: nil
            )
        }
    }

    /// Proactively captures a single active on-screen window (debounced or immediate) so its live snapshot
    /// is already cached before Stage Manager / another Space occludes it.
    public func scheduleProactiveCapture(
        for windowID: CGWindowID,
        expectedSize: CGSize? = nil,
        delayMs: Int = 260
    ) {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), windowID != kCGNullWindowID else {
            return
        }
        offStageWindowIDs.remove(windowID)
        let sizes: [CGWindowID: CGSize] = expectedSize.map { [windowID: $0] } ?? [:]

        if delayMs == 0 {
            Task { [weak self] in
                guard let self else { return }
                let captured = await self.captureHardwareBatch(
                    windowIDs: [windowID],
                    windowSizes: sizes,
                    targetWidth: 560,
                    targetHeight: 350,
                    onBatchUpdate: nil
                )
                if captured.isEmpty && !self.isCaptureBlocked {
                    await self.captureSCKBatch(
                        windowIDs: [windowID],
                        targetWidth: 560,
                        targetHeight: 350,
                        onBatchUpdate: nil
                    )
                }
            }
            return
        }

        proactiveTask?.cancel()
        proactiveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            let captured = await self.captureHardwareBatch(
                windowIDs: [windowID],
                windowSizes: sizes,
                targetWidth: 560,
                targetHeight: 350,
                onBatchUpdate: nil
            )
            if captured.isEmpty && !Task.isCancelled && !self.isCaptureBlocked {
                await self.captureSCKBatch(
                    windowIDs: [windowID],
                    targetWidth: 560,
                    targetHeight: 350,
                    onBatchUpdate: nil
                )
            }
        }
    }

    /// Warms the cache in the background for a set of windows (e.g., on app launch).
    public func warmUp(windowIDs: [CGWindowID], windowSizes: [CGWindowID: CGSize] = [:]) {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let hwCaptured = await self.captureHardwareBatch(
                windowIDs: windowIDs,
                windowSizes: windowSizes,
                targetWidth: 560,
                targetHeight: 350,
                onBatchUpdate: nil
            )
            let hwCapturedIDs = Set(hwCaptured.keys)
            let missing = windowIDs.filter { !hwCapturedIDs.contains($0) && self.cache[$0] == nil }
            if !missing.isEmpty && !self.isCaptureBlocked {
                await self.captureSCKBatch(
                    windowIDs: missing,
                    targetWidth: 560,
                    targetHeight: 350,
                    onBatchUpdate: nil
                )
            }
        }
    }

    /// Ultra-fast hybrid thumbnail refresh for an active switcher session:
    /// - Skips already-fresh windows (e.g. from modifier-down pre-capture or background freshness keeper)
    ///   and known Stage Manager off-stage / minimized / hidden windows that already have valid full-res caches.
    /// - Captures remaining stale on-stage / uncached windows via direct WindowServer capture (~5ms/win),
    ///   processes them in parallel, and delivers all updates in ONE batched callback.
    /// - Falls back asynchronously to ScreenCaptureKit only for genuinely uncached windows that fast capture missed.
    public func refreshThumbnailsBatch(
        for windowIDs: [CGWindowID],
        onScreenWindowIDs: Set<CGWindowID>,
        activeWindowID: CGWindowID? = nil,
        windowSizes: [CGWindowID: CGSize] = [:],
        activeFreshnessMs: Double = 250,
        backgroundFreshnessMs: Double = 1500,
        targetWidth: Int = 560,
        targetHeight: Int = 350,
        onBatchUpdate: @escaping @MainActor ([CGWindowID: NSImage]) -> Void,
        onComplete: (@MainActor (ThumbnailRefreshStats) -> Void)? = nil
    ) -> Task<Void, Never> {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            onComplete?(ThumbnailRefreshStats(
                totalWindows: windowIDs.count,
                alreadyFreshCount: 0,
                hwCapturedCount: 0,
                sckFallbackCount: 0,
                usedHardwareCapture: false
            ))
            return Task {}
        }

        if let activeWindowID {
            offStageWindowIDs.remove(activeWindowID)
        }

        let now = DispatchTime.now().uptimeNanoseconds
        var urgentIDs: [CGWindowID] = []
        urgentIDs.reserveCapacity(windowIDs.count)
        for wid in windowIDs {
            if isInBlankCooldown(wid, nowNs: now) {
                continue
            }
            let hasCache = cache[wid] != nil
            if !hasCache {
                urgentIDs.append(wid)
            } else if wid == activeWindowID {
                if !isFresh(wid, maxAgeMs: activeFreshnessMs) {
                    urgentIDs.append(wid)
                }
            } else if onScreenWindowIDs.contains(wid) && !offStageWindowIDs.contains(wid) {
                if !isFresh(wid, maxAgeMs: backgroundFreshnessMs) {
                    urgentIDs.append(wid)
                }
            }
        }

        let alreadyFreshCount = windowIDs.count - urgentIDs.count
        if urgentIDs.isEmpty {
            onComplete?(ThumbnailRefreshStats(
                totalWindows: windowIDs.count,
                alreadyFreshCount: alreadyFreshCount,
                hwCapturedCount: 0,
                sckFallbackCount: 0,
                usedHardwareCapture: PrivateAPIs.supportsHardwareCapture
            ))
            return Task {}
        }

        return Task { [weak self] in
            guard let self else { return }

            if PrivateAPIs.supportsHardwareCapture {
                let hwUpdates = await self.captureHardwareBatch(
                    windowIDs: urgentIDs,
                    windowSizes: windowSizes,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight,
                    onBatchUpdate: onBatchUpdate
                )

                guard !Task.isCancelled else { return }

                let hwCapturedIDs = Set(hwUpdates.keys)
                let hwCount = hwCapturedIDs.count
                let nowAfterHW = DispatchTime.now().uptimeNanoseconds
                let missingUncached = urgentIDs.filter {
                    !hwCapturedIDs.contains($0)
                        && self.cache[$0] == nil
                        && !self.isInBlankCooldown($0, nowNs: nowAfterHW)
                }
                if missingUncached.isEmpty {
                    onComplete?(ThumbnailRefreshStats(
                        totalWindows: windowIDs.count,
                        alreadyFreshCount: alreadyFreshCount,
                        hwCapturedCount: hwCount,
                        sckFallbackCount: 0,
                        usedHardwareCapture: true
                    ))
                    return
                }

                let sckCount = await self.captureSCKBatch(
                    windowIDs: missingUncached,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight,
                    onBatchUpdate: onBatchUpdate
                )
                guard !Task.isCancelled else { return }
                onComplete?(ThumbnailRefreshStats(
                    totalWindows: windowIDs.count,
                    alreadyFreshCount: alreadyFreshCount,
                    hwCapturedCount: hwCount,
                    sckFallbackCount: sckCount,
                    usedHardwareCapture: true
                ))
            } else {
                let sckCount = await self.captureSCKBatch(
                    windowIDs: urgentIDs,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight,
                    onBatchUpdate: onBatchUpdate
                )
                guard !Task.isCancelled else { return }
                onComplete?(ThumbnailRefreshStats(
                    totalWindows: windowIDs.count,
                    alreadyFreshCount: alreadyFreshCount,
                    hwCapturedCount: 0,
                    sckFallbackCount: sckCount,
                    usedHardwareCapture: false
                ))
            }
        }
    }

    /// Backwards-compatible per-window callback wrapper.
    public func refreshThumbnails(
        for windowIDs: [CGWindowID],
        targetWidth: Int = 560,
        targetHeight: Int = 350,
        onThumbnail: @escaping @MainActor (CGWindowID, NSImage) -> Void
    ) -> Task<Void, Never> {
        refreshThumbnailsBatch(
            for: windowIDs,
            onScreenWindowIDs: Set(windowIDs),
            activeWindowID: windowIDs.first,
            activeFreshnessMs: 0,
            backgroundFreshnessMs: 0,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            onBatchUpdate: { updates in
                for (wid, img) in updates {
                    onThumbnail(wid, img)
                }
            }
        )
    }

    // MARK: - Capture Backends

    /// Direct WindowServer capture + parallel single-pass pixel processing.
    /// Automatically records off-stage windows (e.g., Stage Manager sidebar strips) so subsequent
    /// Cmd+Tab presses never waste WindowServer IPC trying to recapture them while off-stage.
    private func captureHardwareBatch(
        windowIDs: [CGWindowID],
        windowSizes: [CGWindowID: CGSize],
        targetWidth: Int,
        targetHeight: Int,
        onBatchUpdate: (@MainActor ([CGWindowID: NSImage]) -> Void)?
    ) async -> [CGWindowID: NSImage] {
        guard !windowIDs.isEmpty, PrivateAPIs.supportsHardwareCapture else { return [:] }

        let requests: [(id: CGWindowID, expectedSize: CGSize?)] = windowIDs.map { wid in
            (id: wid, expectedSize: windowSizes[wid])
        }

        let (processedCGs, detectedOffStage, detectedBlank): ([CGWindowID: CGImage], Set<CGWindowID>, Set<CGWindowID>) = await Task.detached(priority: .userInitiated) {
            if Task.isCancelled { return ([:], [], []) }
            let (rawMap, offStage) = PrivateAPIs.captureWindowsFast(windows: requests)
            if rawMap.isEmpty || Task.isCancelled {
                return ([:], offStage, [])
            }

            let pairs = Array(rawMap)
            if pairs.count == 1 {
                let (wid, raw) = pairs[0]
                if let img = ThumbnailQuality.processThumbnail(raw, maxWidth: targetWidth, maxHeight: targetHeight) {
                    return ([wid: img], offStage, [])
                }
                return ([:], offStage, [wid])
            }

            final class ProcessedSlots: @unchecked Sendable {
                var results: [(CGWindowID, CGImage?)]
                init(count: Int) { self.results = Array(repeating: (0, nil), count: count) }
            }
            let box = ProcessedSlots(count: pairs.count)
            DispatchQueue.concurrentPerform(iterations: pairs.count) { idx in
                let (wid, raw) = pairs[idx]
                let processed = ThumbnailQuality.processThumbnail(raw, maxWidth: targetWidth, maxHeight: targetHeight)
                box.results[idx] = (wid, processed)
            }

            var out: [CGWindowID: CGImage] = [:]
            out.reserveCapacity(pairs.count)
            var blank = Set<CGWindowID>()
            for (wid, img) in box.results {
                if let img {
                    out[wid] = img
                } else {
                    blank.insert(wid)
                }
            }
            return (out, offStage, blank)
        }.value

        guard !Task.isCancelled else { return [:] }

        let now = DispatchTime.now().uptimeNanoseconds
        for wid in detectedOffStage {
            offStageWindowIDs.insert(wid)
        }
        // Apply 5s cooldown for windows whose live WindowServer surface is a blank placeholder
        // so we never trigger redundant SCK retries on every Cmd+Tab.
        for wid in detectedBlank {
            blankCooldownUntilNs[wid] = now + 5_000_000_000
        }

        guard !processedCGs.isEmpty else { return [:] }

        var nsImages: [CGWindowID: NSImage] = [:]
        nsImages.reserveCapacity(processedCGs.count)
        for (wid, cgImg) in processedCGs {
            offStageWindowIDs.remove(wid)
            blankCooldownUntilNs.removeValue(forKey: wid)
            let image = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            store(image, for: wid, capturedAtNs: now)
            nsImages[wid] = image
        }
        onBatchUpdate?(nsImages)
        return nsImages
    }

    /// ScreenCaptureKit parallel fallback with in-task pixel processing (off the consumer loop).
    @discardableResult
    private func captureSCKBatch(
        windowIDs: [CGWindowID],
        targetWidth: Int,
        targetHeight: Int,
        onBatchUpdate: (@MainActor ([CGWindowID: NSImage]) -> Void)?
    ) async -> Int {
        guard !windowIDs.isEmpty else { return 0 }
        let alreadyCachedIDs = Set(cache.keys)
        let maxConcurrency = 4

        let (succeeded, capturedCount): (Bool, Int) = await Task.detached(priority: .userInitiated) { [weak self] () -> (Bool, Int) in
            let scContent: SCShareableContent
            do {
                scContent = try await SCShareableContent.excludingDesktopWindows(
                    true,
                    onScreenWindowsOnly: false
                )
            } catch {
                return (false, 0)
            }

            if Task.isCancelled { return (true, 0) }

            let scByID = Dictionary(
                uniqueKeysWithValues: scContent.windows.map { ($0.windowID, $0) }
            )

            let prioritized: [SCWindow] = windowIDs
                .compactMap { scByID[$0] }
                .filter { $0.frame.width >= 50 && $0.frame.height >= 50 }
                .sorted { lhs, rhs in
                    if lhs.isOnScreen != rhs.isOnScreen {
                        return lhs.isOnScreen
                    }
                    let lhsCached = alreadyCachedIDs.contains(lhs.windowID)
                    let rhsCached = alreadyCachedIDs.contains(rhs.windowID)
                    if lhsCached != rhsCached {
                        return !lhsCached
                    }
                    return false
                }

            guard !prioritized.isEmpty else { return (true, 0) }

            let jobs: [CaptureJob] = prioritized.map { scWindow in
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = Self.makeConfig(
                    windowFrame: scWindow.frame,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight
                )
                return CaptureJob(windowID: scWindow.windowID, filter: filter, config: config)
            }

            var totalDelivered = 0
            await withTaskGroup(of: (CGWindowID, CGImage?)?.self) { group in
                var nextIndex = 0

                func enqueueNext() {
                    guard nextIndex < jobs.count, !Task.isCancelled else { return }
                    let job = jobs[nextIndex]
                    nextIndex += 1

                    group.addTask {
                        if Task.isCancelled { return nil }
                        guard let raw = try? await SCScreenshotManager.captureImage(
                            contentFilter: job.filter,
                            configuration: job.config
                        ) else {
                            return (job.windowID, nil)
                        }
                        // Run single-pass trim & blank check in parallel inside each worker task
                        let processed = ThumbnailQuality.processThumbnail(
                            raw,
                            maxWidth: targetWidth,
                            maxHeight: targetHeight
                        )
                        return (job.windowID, processed)
                    }
                }

                for _ in 0..<min(maxConcurrency, jobs.count) {
                    enqueueNext()
                }

                for await outcome in group {
                    enqueueNext()
                    guard !Task.isCancelled,
                          let (wid, processed) = outcome,
                          let processed else {
                        continue
                    }

                    totalDelivered += 1
                    await MainActor.run { [weak self] in
                        let image = NSImage(
                            cgImage: processed,
                            size: NSSize(width: processed.width, height: processed.height)
                        )
                        let ts = DispatchTime.now().uptimeNanoseconds
                        self?.store(image, for: wid, capturedAtNs: ts)
                        onBatchUpdate?([wid: image])
                    }
                }
            }

            return (true, totalDelivered)
        }.value

        if !succeeded {
            isCaptureBlocked = true
        }
        return capturedCount
    }

    private struct CaptureJob: @unchecked Sendable {
        let windowID: CGWindowID
        let filter: SCContentFilter
        let config: SCStreamConfiguration
    }

    private nonisolated static func makeConfig(
        windowFrame: CGRect,
        targetWidth: Int,
        targetHeight: Int
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let aspect = windowFrame.width / max(1, windowFrame.height)
        let boxAspect = Double(targetWidth) / Double(targetHeight)
        if aspect >= boxAspect {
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

    private func store(_ image: NSImage, for windowID: CGWindowID, capturedAtNs: UInt64) {
        cache[windowID] = image
        lastCapturedNs[windowID] = capturedAtNs
        lruOrder.removeAll { $0 == windowID }
        lruOrder.append(windowID)
        while lruOrder.count > maxCacheEntries, let evicted = lruOrder.first {
            lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
            lastCapturedNs.removeValue(forKey: evicted)
        }
    }
}
