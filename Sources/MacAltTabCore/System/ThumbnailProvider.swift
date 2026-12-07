import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Fast heuristic to detect blank/purged GPU placeholder frames (e.g. solid gray/black or transparent
/// captures returned by WindowServer for off-stage/occluded WebKit/Metal windows) while preserving
/// transparent/vibrancy windows (e.g. Ghostty with `background-opacity = 0`) and sparse terminals.
public enum ThumbnailQuality {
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

        // Signal 1: Color diversity among strong-alpha pixels (a >= 200) using unpremultiplied RGB
        // so anti-aliased edges and faint drop shadows never trigger false positives.
        var refStrongR = -1
        var refStrongG = -1
        var refStrongB = -1
        var variedStrongCount = 0

        // Signal 2: Color diversity among strictly interior semi-transparent pixels (self and 4 neighbors
        // have a >= 96), catching translucent terminals (e.g. background-opacity = 0.4..0.75) with text
        // while staying immune to outer shadow/anti-alias blending on solid placeholders.
        var refInteriorR = -1
        var refInteriorG = -1
        var refInteriorB = -1
        var variedInteriorCount = 0

        // Signal 3: Horizontal multi-run structure on transparent backgrounds (a < 40 <-> a >= 120).
        // A convex solid/rounded placeholder has at most 1 visible run per row, whereas even a single
        // line of monochrome text on an opacity=0 terminal produces multiple rows with >= 3 glyph runs.
        var multiRunRows = 0

        for y in 0..<sampleHeight {
            let rowOffset = y * bytesPerRow
            var runsInRow = 0
            var inVisibleRun = false
            var sawGapSinceLastRun = true

            for x in 0..<sampleWidth {
                let offset = rowOffset + x * 4
                let a = Int(pixels[offset + 3])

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

                let pr = Int(pixels[offset])
                let pg = Int(pixels[offset + 1])
                let pb = Int(pixels[offset + 2])
                let r = min(255, (pr * 255 + a / 2) / a)
                let g = min(255, (pg * 255 + a / 2) / a)
                let b = min(255, (pb * 255 + a / 2) / a)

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

                // Check strictly interior pixels (avoiding 1px outer anti-aliased boundary)
                if x > 0 && x + 1 < sampleWidth && y > 0 && y + 1 < sampleHeight {
                    let leftA = pixels[offset - 4 + 3]
                    let rightA = pixels[offset + 4 + 3]
                    let upA = pixels[offset - bytesPerRow + 3]
                    let downA = pixels[offset + bytesPerRow + 3]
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

        let colorSpace = CGColorSpaceCreateDeviceRGB()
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

        // Scan bounds (memory buffer row 0 is top of image, matching CGImage.cropping coordinates)
        var minY = height
        var maxY = -1
        var minX = width
        var maxX = -1
        var opaquePixelCount = 0

        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            var rowHasOpaque = false
            for x in 0..<width {
                if pixels[rowOffset + x * 4 + 3] >= alphaThreshold {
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

        guard minX <= maxX, minY <= maxY else { return cgImage }

        let cropWidth = maxX - minX + 1
        let cropHeight = maxY - minY + 1

        // Only crop if we actually trimmed meaningful margin and retained a valid image
        guard cropWidth >= 16, cropHeight >= 16 else { return cgImage }
        if minX == 0 && minY == 0 && cropWidth == width && cropHeight == height {
            return cgImage
        }

        // Guard against transparent-background windows (e.g. Ghostty with background-opacity = 0):
        // A real opaque window with shadow padding keeps a solid opaque body (>= 60% fill inside the
        // cropped rect) and retains a substantial share of the capture frame (>= 45% of each dimension).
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

/// Captures and caches live window preview thumbnails using ScreenCaptureKit (macOS 14+).
/// Uses parallel bounded capture, blank-placeholder protection, and proactive caching of active windows.
@MainActor
public final class ThumbnailProvider {
    private var cache: [CGWindowID: NSImage] = [:]
    private var lruOrder: [CGWindowID] = []
    private let maxCacheEntries = 64
    /// Prevents repeated ScreenCaptureKit permission popups in the same session if macOS denies capture.
    private var isCaptureBlocked = false
    private var proactiveTask: Task<Void, Never>?

    public init() {}

    public func cachedThumbnail(for windowID: CGWindowID) -> NSImage? {
        cache[windowID]
    }

    public func invalidate(windowID: CGWindowID) {
        cache.removeValue(forKey: windowID)
        lruOrder.removeAll { $0 == windowID }
    }

    public func clearCache() {
        cache.removeAll()
        lruOrder.removeAll()
    }

    public func resetCaptureBlocked() {
        isCaptureBlocked = false
    }

    /// Proactively captures a single active on-screen window (debounced) so its live snapshot
    /// is already cached before Stage Manager / another Space occludes it.
    public func scheduleProactiveCapture(
        for windowID: CGWindowID,
        delayMs: Int = 260
    ) {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), windowID != kCGNullWindowID else {
            return
        }

        proactiveTask?.cancel()
        proactiveTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self else { return }
            await self.captureBatch(
                windowIDs: [windowID],
                targetWidth: 640,
                targetHeight: 400,
                onThumbnail: nil
            )
        }
    }

    /// Warms the cache in the background for a set of windows (e.g., on app launch).
    public func warmUp(windowIDs: [CGWindowID]) {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return
        }
        Task { [weak self] in
            await self?.captureBatch(
                windowIDs: windowIDs,
                targetWidth: 640,
                targetHeight: 400,
                onThumbnail: nil
            )
        }
    }

    /// Asynchronously refreshes thumbnails for the specified window IDs in parallel (bounded concurrency),
    /// prioritizing on-screen and uncached windows first, and calling `onThumbnail` on MainActor as each completes.
    public func refreshThumbnails(
        for windowIDs: [CGWindowID],
        targetWidth: Int = 640,
        targetHeight: Int = 400,
        onThumbnail: @escaping @MainActor (CGWindowID, NSImage) -> Void
    ) -> Task<Void, Never> {
        guard !isCaptureBlocked, CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return Task {}
        }

        return Task { [weak self] in
            await self?.captureBatch(
                windowIDs: windowIDs,
                targetWidth: targetWidth,
                targetHeight: targetHeight,
                onThumbnail: onThumbnail
            )
        }
    }

    private func captureBatch(
        windowIDs: [CGWindowID],
        targetWidth: Int,
        targetHeight: Int,
        onThumbnail: (@MainActor (CGWindowID, NSImage) -> Void)?
    ) async {
        let alreadyCachedIDs = Set(cache.keys)
        let maxConcurrency = 4

        let results = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            let scContent: SCShareableContent
            do {
                scContent = try await SCShareableContent.excludingDesktopWindows(
                    true,
                    onScreenWindowsOnly: false
                )
            } catch {
                return false
            }

            if Task.isCancelled { return true }

            let scByID = Dictionary(
                uniqueKeysWithValues: scContent.windows.map { ($0.windowID, $0) }
            )

            // Prioritize: 1) on-screen windows (always fast & live), 2) uncached windows, 3) cached off-screen windows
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

            guard !prioritized.isEmpty else { return true }

            let jobs: [CaptureJob] = prioritized.map { scWindow in
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = Self.makeConfig(
                    windowFrame: scWindow.frame,
                    targetWidth: targetWidth,
                    targetHeight: targetHeight
                )
                return CaptureJob(windowID: scWindow.windowID, filter: filter, config: config)
            }

            await withTaskGroup(of: (CGWindowID, CGImage?)?.self) { group in
                var nextIndex = 0

                func enqueueNext() {
                    guard nextIndex < jobs.count, !Task.isCancelled else { return }
                    let job = jobs[nextIndex]
                    nextIndex += 1

                    group.addTask {
                        if Task.isCancelled { return nil }
                        let cgImage = try? await SCScreenshotManager.captureImage(
                            contentFilter: job.filter,
                            configuration: job.config
                        )
                        return (job.windowID, cgImage)
                    }
                }

                for _ in 0..<min(maxConcurrency, jobs.count) {
                    enqueueNext()
                }

                for await outcome in group {
                    enqueueNext()
                    guard !Task.isCancelled,
                          let (wid, cgImage) = outcome,
                          let cgImage else {
                        continue
                    }

                    // Trim any invisible WindowServer/Stage Manager shadow or transparent padding first
                    let trimmed = ThumbnailQuality.trimmingTransparentMargins(cgImage)

                    // Reject purged blank/solid-color placeholders so we never overwrite a good
                    // cached thumbnail or display an empty gray box.
                    if ThumbnailQuality.isLikelyBlankPlaceholder(trimmed) {
                        continue
                    }

                    await MainActor.run { [weak self] in
                        let image = NSImage(
                            cgImage: trimmed,
                            size: NSSize(width: trimmed.width, height: trimmed.height)
                        )
                        self?.store(image, for: wid)
                        onThumbnail?(wid, image)
                    }
                }
            }

            return true
        }.value

        if !results {
            // Avoid triggering repeated system Screen Recording prompts on every Cmd+Tab
            isCaptureBlocked = true
        }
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
        config.captureResolution = .best
        return config
    }

    private func store(_ image: NSImage, for windowID: CGWindowID) {
        cache[windowID] = image
        lruOrder.removeAll { $0 == windowID }
        lruOrder.append(windowID)
        while lruOrder.count > maxCacheEntries, let evicted = lruOrder.first {
            lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
