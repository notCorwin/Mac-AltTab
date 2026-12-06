import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Fast heuristic to detect blank/purged GPU placeholder frames (e.g. solid gray/black or transparent
/// captures returned by WindowServer for off-stage/occluded WebKit/Metal windows).
public enum ThumbnailQuality {
    /// Returns `true` if the image appears to be completely transparent or a flat single-color placeholder
    /// with virtually no visual detail.
    public static func isLikelyBlankPlaceholder(_ cgImage: CGImage) -> Bool {
        let sampleSize = 16
        let bytesPerRow = sampleSize * 4
        var pixels = [UInt8](repeating: 0, count: sampleSize * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        let totalPixels = sampleSize * sampleSize
        var opaqueCount = 0
        var refR: Int = -1
        var refG: Int = -1
        var refB: Int = -1
        var variedCount = 0

        for i in 0..<totalPixels {
            let offset = i * 4
            let a = pixels[offset + 3]
            // Ignore transparent corner/border pixels (e.g. macOS window rounded corners)
            guard a >= 200 else { continue }

            opaqueCount += 1
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])

            if refR < 0 {
                refR = r
                refG = g
                refB = b
                continue
            }

            if abs(r - refR) > 5 || abs(g - refG) > 5 || abs(b - refB) > 5 {
                variedCount += 1
                if variedCount >= 4 {
                    return false
                }
            }
        }

        // Completely transparent or fewer than 4 opaque pixels -> blank
        if opaqueCount < max(4, totalPixels / 20) {
            return true
        }

        // Fewer than 4 varied pixels across all opaque samples -> flat solid-color placeholder
        return variedCount < 4
    }

    /// Crops away transparent margins and translucent macOS drop-shadow padding around a captured window image,
    /// returning the tight opaque window content so thumbnails always fill their card cleanly.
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

        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            var rowHasOpaque = false
            for x in 0..<width {
                if pixels[rowOffset + x * 4 + 3] >= alphaThreshold {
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
