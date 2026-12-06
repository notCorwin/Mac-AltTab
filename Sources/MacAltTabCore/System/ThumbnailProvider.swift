import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Captures and caches live window preview thumbnails using ScreenCaptureKit (macOS 14+).
/// Never triggers permission prompts automatically; gracefully returns nil when Screen Recording isn't granted.
@MainActor
public final class ThumbnailProvider {
    private var cache: [CGWindowID: NSImage] = [:]
    private var lruOrder: [CGWindowID] = []
    private let maxCacheEntries = 48
    /// Prevents repeated ScreenCaptureKit permission popups in the same session if macOS denies capture.
    private var isCaptureBlocked = false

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

    /// Asynchronously refreshes thumbnails for the specified window IDs, calling `onThumbnail` on MainActor
    /// as each preview completes.
    public func refreshThumbnails(
        for windowIDs: [CGWindowID],
        targetWidth: Int = 480,
        targetHeight: Int = 300,
        onThumbnail: @escaping @MainActor (CGWindowID, NSImage) -> Void
    ) -> Task<Void, Never> {
        guard !isCaptureBlocked else {
            return Task {}
        }
        guard CGPreflightScreenCaptureAccess(), !windowIDs.isEmpty else {
            return Task {}
        }

        return Task.detached(priority: .userInitiated) { [weak self] in
            let scContent: SCShareableContent
            do {
                scContent = try await SCShareableContent.excludingDesktopWindows(
                    true,
                    onScreenWindowsOnly: false
                )
            } catch {
                // Avoid triggering repeated system Screen Recording prompts on every Cmd+Tab
                await MainActor.run { [weak self] in
                    self?.isCaptureBlocked = true
                }
                return
            }

            if Task.isCancelled { return }

            let scByID = Dictionary(
                uniqueKeysWithValues: scContent.windows.map { ($0.windowID, $0) }
            )

            for wid in windowIDs {
                if Task.isCancelled { return }
                guard let scWindow = scByID[wid] else { continue }
                guard scWindow.frame.width >= 50, scWindow.frame.height >= 50 else { continue }

                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = SCStreamConfiguration()

                let aspect = scWindow.frame.width / max(1, scWindow.frame.height)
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

                do {
                    let cgImage = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    if Task.isCancelled { return }
                    await MainActor.run { [weak self] in
                        let image = NSImage(
                            cgImage: cgImage,
                            size: NSSize(width: cgImage.width, height: cgImage.height)
                        )
                        self?.store(image, for: wid)
                        onThumbnail(wid, image)
                    }
                } catch {
                    continue
                }
            }
        }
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
