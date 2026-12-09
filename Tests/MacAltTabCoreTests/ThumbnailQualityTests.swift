import AppKit
import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("ThumbnailQuality")
struct ThumbnailQualityTests {
    private func makeTestImage(
        width: Int = 160,
        height: Int = 100,
        draw: (CGContext) -> Void
    ) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        draw(ctx)
        return ctx.makeImage()!
    }

    @Test("Detects solid gray and solid black placeholders as blank")
    func detectsSolidPlaceholders() {
        let solidGray = makeTestImage { ctx in
            ctx.setFillColor(CGColor(red: 0.35, green: 0.35, blue: 0.35, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(solidGray))

        let solidBlack = makeTestImage { ctx in
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(solidBlack))
    }

    @Test("Detects rounded gray placeholder with transparent corners as blank")
    func detectsRoundedPlaceholder() {
        let roundedGray = makeTestImage { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 160, height: 100))
            let path = CGPath(
                roundedRect: CGRect(x: 8, y: 8, width: 144, height: 84),
                cornerWidth: 16,
                cornerHeight: 16,
                transform: nil
            )
            ctx.setFillColor(CGColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1))
            ctx.addPath(path)
            ctx.fillPath()
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(roundedGray))
    }

    @Test("Detects completely transparent image as blank")
    func detectsTransparentImage() {
        let empty = makeTestImage { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(empty))
    }

    @Test("Accepts real dark window screenshot with titlebar and content")
    func acceptsRealDarkWindow() {
        let realDark = makeTestImage { ctx in
            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
            // Titlebar
            ctx.setFillColor(CGColor(red: 0.18, green: 0.18, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 82, width: 160, height: 18))
            // Code/text lines
            ctx.setFillColor(CGColor(red: 0.65, green: 0.72, blue: 0.85, alpha: 1))
            ctx.fill(CGRect(x: 16, y: 60, width: 72, height: 6))
            ctx.fill(CGRect(x: 16, y: 46, width: 96, height: 6))
        }
        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(realDark))
    }

    @Test("Trims transparent and faint drop-shadow margins while preserving top-left orientation")
    func trimsTransparentAndShadowMargins() {
        // 200x140 canvas with 30px transparent/shadow border around a 140x80 opaque window content
        let padded = makeTestImage(width: 200, height: 140) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 200, height: 140))
            // Faint drop shadow (alpha ~ 50) outside the real window bounds
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.2))
            ctx.fill(CGRect(x: 15, y: 15, width: 170, height: 110))
            // Actual opaque window content at [x: 30..<170, y: 30..<110]
            ctx.setFillColor(CGColor(red: 0.2, green: 0.25, blue: 0.3, alpha: 1.0))
            ctx.fill(CGRect(x: 30, y: 30, width: 140, height: 80))
            // Bright red marker near top of window (high CGContext Y => top of image)
            ctx.setFillColor(CGColor(red: 1.0, green: 0.1, blue: 0.1, alpha: 1.0))
            ctx.fill(CGRect(x: 35, y: 95, width: 20, height: 12))
        }

        let trimmed = ThumbnailQuality.trimmingTransparentMargins(padded)
        #expect(trimmed.width == 140)
        #expect(trimmed.height == 80)
        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(trimmed))
    }

    @Test("Rejects rounded gray placeholder even with drop shadow and uniform semi-transparent box")
    func rejectsShadowedAndTranslucentPlaceholders() {
        let shadowedRounded = makeTestImage(width: 240, height: 160) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 240, height: 160))
            // Faint drop shadow behind rounded placeholder
            let shadowPath = CGPath(
                roundedRect: CGRect(x: 16, y: 12, width: 208, height: 132),
                cornerWidth: 16,
                cornerHeight: 16,
                transform: nil
            )
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.2))
            ctx.addPath(shadowPath)
            ctx.fillPath()

            let bodyPath = CGPath(
                roundedRect: CGRect(x: 24, y: 20, width: 192, height: 120),
                cornerWidth: 14,
                cornerHeight: 14,
                transform: nil
            )
            ctx.setFillColor(CGColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1.0))
            ctx.addPath(bodyPath)
            ctx.fillPath()
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(shadowedRounded))

        let flatTranslucent = makeTestImage(width: 240, height: 160) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 240, height: 160))
            ctx.setFillColor(CGColor(red: 0.15, green: 0.15, blue: 0.18, alpha: 0.55))
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
        }
        #expect(ThumbnailQuality.isLikelyBlankPlaceholder(flatTranslucent))
    }

    @Test("Preserves transparent Ghostty-style terminal with titlebar and prompt uncropped")
    func preservesTransparentTerminalWithTitlebar() {
        let ghostty = makeTestImage(width: 640, height: 400) { ctx in
            // Fully transparent terminal body (background-opacity = 0)
            ctx.clear(CGRect(x: 0, y: 0, width: 640, height: 400))
            // Translucent titlebar at top
            ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 0.85))
            ctx.fill(CGRect(x: 0, y: 372, width: 640, height: 28))
            // Traffic light dots
            ctx.setFillColor(CGColor(red: 1.0, green: 0.37, blue: 0.34, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: 12, y: 380, width: 12, height: 12))
            ctx.setFillColor(CGColor(red: 1.0, green: 0.74, blue: 0.18, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: 32, y: 380, width: 12, height: 12))
            ctx.setFillColor(CGColor(red: 0.15, green: 0.79, blue: 0.25, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: 52, y: 380, width: 12, height: 12))
            // Sparse prompt glyphs near top-left
            ctx.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 1.0))
            for i in 0..<12 {
                ctx.fill(CGRect(x: 16 + i * 10, y: 344, width: 6, height: 12))
            }
        }

        let trimmed = ThumbnailQuality.trimmingTransparentMargins(ghostty)
        #expect(trimmed.width == 640)
        #expect(trimmed.height == 400)
        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(trimmed))
    }

    @Test("Preserves borderless transparent terminal with monochrome text")
    func preservesBorderlessTransparentTerminal() {
        let borderless = makeTestImage(width: 640, height: 400) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 640, height: 400))
            // Only white monochrome glyphs on completely transparent background
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            for i in 0..<14 {
                ctx.fill(CGRect(x: 20 + i * 12, y: 356, width: 6, height: 14))
            }
        }

        let trimmed = ThumbnailQuality.trimmingTransparentMargins(borderless)
        #expect(trimmed.width == 640)
        #expect(trimmed.height == 400)
        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(trimmed))
    }

    @Test("Preserves semi-transparent terminal with text (background-opacity = 0.5)")
    func preservesSemiTransparentTerminal() {
        let translucent = makeTestImage(width: 640, height: 400) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 640, height: 400))
            ctx.setFillColor(CGColor(red: 0.1, green: 0.11, blue: 0.14, alpha: 0.5))
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            // Text glyphs drawn over semi-transparent background
            ctx.setFillColor(CGColor(red: 0.9, green: 0.92, blue: 0.96, alpha: 0.95))
            for i in 0..<16 {
                ctx.fill(CGRect(x: 20 + i * 10, y: 340, width: 6, height: 12))
            }
        }

        let trimmed = ThumbnailQuality.trimmingTransparentMargins(translucent)
        #expect(trimmed.width == 640)
        #expect(trimmed.height == 400)
        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(trimmed))
    }

    @Test("Accepts sparse opaque dark terminal with single prompt line")
    func acceptsSparseOpaqueTerminal() {
        let sparseOpaque = makeTestImage(width: 640, height: 400) { ctx in
            ctx.setFillColor(CGColor(red: 0.09, green: 0.1, blue: 0.12, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            ctx.setFillColor(CGColor(red: 0.85, green: 0.88, blue: 0.95, alpha: 1.0))
            for i in 0..<10 {
                ctx.fill(CGRect(x: 18 + i * 10, y: 360, width: 6, height: 12))
            }
        }

        #expect(!ThumbnailQuality.isLikelyBlankPlaceholder(sparseOpaque))
    }

    @Test("Single-pass processThumbnail downscales, trims shadow padding, rejects blanks, and preserves Ghostty")
    func singlePassProcessThumbnailPipeline() {
        // 1. Large opaque window with shadow padding -> downscaled and trimmed
        let paddedLarge = makeTestImage(width: 1200, height: 800) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 1200, height: 800))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.2))
            ctx.fill(CGRect(x: 40, y: 40, width: 1120, height: 720))
            ctx.setFillColor(CGColor(red: 0.16, green: 0.18, blue: 0.22, alpha: 1.0))
            ctx.fill(CGRect(x: 100, y: 100, width: 1000, height: 600))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.92, blue: 0.98, alpha: 1.0))
            ctx.fill(CGRect(x: 140, y: 580, width: 420, height: 32))
        }
        let processed = ThumbnailQuality.processThumbnail(paddedLarge, maxWidth: 560, maxHeight: 350)
        #expect(processed != nil)
        if let processed {
            #expect(processed.width <= 560)
            #expect(processed.height <= 350)
            // Shadow border trimmed so width is significantly tighter than scaled 525px full canvas
            #expect(processed.width < 480)
        }

        // 2. Solid gray placeholder -> rejected as nil
        let blank = makeTestImage(width: 640, height: 400) { ctx in
            ctx.setFillColor(CGColor(red: 0.3, green: 0.3, blue: 0.3, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        }
        #expect(ThumbnailQuality.processThumbnail(blank) == nil)

        // 3. Transparent Ghostty-style terminal -> preserved uncropped
        let ghostty = makeTestImage(width: 640, height: 400) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 640, height: 400))
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            for i in 0..<14 {
                ctx.fill(CGRect(x: 20 + i * 12, y: 356, width: 6, height: 14))
            }
        }
        let processedGhostty = ThumbnailQuality.processThumbnail(ghostty, maxWidth: 560, maxHeight: 350)
        #expect(processedGhostty != nil)
        if let processedGhostty {
            #expect(processedGhostty.width == 560)
            #expect(processedGhostty.height == 350)
        }
        // 4. Full-bleed opaque window (fast edge-probe path) -> preserved at scaled size, not rejected
        let fullBleedOpaque = makeTestImage(width: 1200, height: 750) { ctx in
            ctx.setFillColor(CGColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 750))
            ctx.setFillColor(CGColor(red: 0.85, green: 0.25, blue: 0.35, alpha: 1.0))
            ctx.fill(CGRect(x: 40, y: 650, width: 500, height: 48))
        }
        let processedFullBleed = ThumbnailQuality.processThumbnail(fullBleedOpaque, maxWidth: 480, maxHeight: 300)
        #expect(processedFullBleed != nil)
        if let processedFullBleed {
            #expect(processedFullBleed.width == 480)
            #expect(processedFullBleed.height == 300)
        }
    }

    @Test("Detects Stage Manager sidebar strip bounds without false positives on active windows")
    func detectsStageManagerStripBounds() {
        let stripRects = [
            CGRect(x: -262, y: 258, width: 191, height: 164),
            CGRect(x: -262, y: 602, width: 191, height: 152),
            CGRect(x: 16, y: 420, width: 188, height: 146)
        ]

        // Exact twin matches (auto-hidden negative X and visible sidebar X)
        #expect(WindowDiscovery.isStageManagerStripBounds(
            CGRect(x: -262, y: 602, width: 191, height: 152),
            logicalSize: CGSize(width: 1710, height: 1008),
            stripRects: stripRects
        ))
        #expect(WindowDiscovery.isStageManagerStripBounds(
            CGRect(x: 16, y: 420, width: 188, height: 146),
            logicalSize: nil,
            stripRects: stripRects
        ))

        // Stacked secondary window shrunken far below its logical AX size
        #expect(WindowDiscovery.isStageManagerStripBounds(
            CGRect(x: -248, y: 614, width: 180, height: 144),
            logicalSize: CGSize(width: 1280, height: 833),
            stripRects: stripRects
        ))

        // Active full-size on-stage window must NOT be flagged
        #expect(!WindowDiscovery.isStageManagerStripBounds(
            CGRect(x: 0, y: 44, width: 1710, height: 1008),
            logicalSize: CGSize(width: 1710, height: 1008),
            stripRects: stripRects
        ))

        // No Stage Manager strip rects present -> never flagged
        #expect(!WindowDiscovery.isStageManagerStripBounds(
            CGRect(x: 16, y: 420, width: 188, height: 146),
            logicalSize: CGSize(width: 1280, height: 833),
            stripRects: []
        ))
    }

    @Test("SkyLight full-size capture options use nominalResolution by default and bestResolution only for small windows")
    func skyLightFullSizeCaptureOptionsIncludeStageManagerFix() {
        let opts = PrivateAPIs.skyLightFullSizeCaptureOptions
        #expect((opts & (1 << 11)) != 0) // ignoreGlobalClipShape
        #expect((opts & (1 << 9)) != 0)  // nominalResolution (4x fewer pixels than bestResolution)
        #expect((opts & (1 << 19)) != 0) // fullSize (bypasses Stage Manager 3D skew)

        // Normal desktop window stays on nominalResolution
        let normalOpts = PrivateAPIs.skyLightCaptureOptions(for: CGSize(width: 1440, height: 900))
        #expect(normalOpts == opts)

        // Very small utility window promotes to bestResolution for crisp Retina rendering
        let smallOpts = PrivateAPIs.skyLightCaptureOptions(for: CGSize(width: 360, height: 240))
        #expect((smallOpts & (1 << 11)) != 0)
        #expect((smallOpts & (1 << 8)) != 0)  // bestResolution
        #expect((smallOpts & (1 << 19)) != 0)
    }

    @Test("ThumbnailProvider allows Stage Manager capture with SkyLight fullSize and skips without it")
    @MainActor
    func thumbnailProviderStageManagerCapturePolicy() {
        let provider = ThumbnailProvider()
        let offStageID: CGWindowID = 90001
        let onStageID: CGWindowID = 90002

        provider.updateStageManagerOffStage([offStageID])
        #expect(provider.isStageManagerOffStage(offStageID))
        #expect(!provider.isStageManagerOffStage(onStageID))

        // With SkyLight fullSize (1 << 19), Stage Manager sidebar windows are captured flat and full-size
        #expect(!provider.shouldSkipStageManagerCapture(offStageID, supportsFullSizeCapture: true))
        // Without SkyLight fullSize, Stage Manager sidebar windows are skipped to prevent tilted captures
        #expect(provider.shouldSkipStageManagerCapture(offStageID, supportsFullSizeCapture: false))
        #expect(!provider.shouldSkipStageManagerCapture(onStageID, supportsFullSizeCapture: false))

        // Focusing the window brings it back on-stage and clears off-stage state
        provider.markWindowActive(offStageID)
        #expect(!provider.isStageManagerOffStage(offStageID))
        #expect(!provider.shouldSkipStageManagerCapture(offStageID, supportsFullSizeCapture: false))
    }

    @Test("Plan A two-wave capture prioritizes active and uncached visible cards while deferring stale or dirty background cards")
    @MainActor
    func planATwoWaveCapturePolicy() {
        let provider = ThumbnailProvider()
        let dummyImage = NSImage(size: NSSize(width: 100, height: 60))
        let windows: [CGWindowID] = [101, 102, 103, 104, 105, 106]
        let onScreen = Set(windows)
        let baseNs: UInt64 = 100_000_000_000 // 100s monotonic baseline

        // 1. Cold start (empty cache, visibleLimit = 4, window 104 off-screen):
        // Active + uncached on-screen visible cards go to Wave 1 (active first);
        // uncached off-screen visible cards and overflow go to Wave 2 so off-screen WindowServer stalls never block Wave 1.
        let coldOnScreen = Set<CGWindowID>([101, 102, 103, 105, 106])
        let coldPlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: coldOnScreen,
            activeWindowID: 103,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs
        )
        #expect(coldPlan.priorityIDs == [103, 101, 102])
        #expect(coldPlan.deferredIDs == [104, 105, 106])

        // Populate cache for all windows at baseNs
        for wid in windows {
            provider.store(dummyImage, for: wid, capturedAtNs: baseNs)
        }

        // 2. Rapid repeat (<600ms): zero captures
        let rapidPlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: onScreen,
            activeWindowID: 101,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs + 300_000_000
        )
        #expect(rapidPlan.priorityIDs.isEmpty)
        #expect(rapidPlan.deferredIDs.isEmpty)

        // 3. Normal daily switch (10s elapsed, <60s background freshness): ONLY active window recaptured
        let dailyPlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: onScreen,
            activeWindowID: 101,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs + 10_000_000_000
        )
        #expect(dailyPlan.priorityIDs == [101])
        #expect(dailyPlan.deferredIDs.isEmpty)

        // 4. Mouse-switched dirty window (user focused 103 via mouse then switched to 101, 10s elapsed):
        // Active 101 goes to Wave 1; dirty background 103 goes to Wave 2; untouched windows stay cached.
        provider.markWindowActive(103)
        let dirtyPlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: onScreen,
            activeWindowID: 101,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs + 10_000_000_000
        )
        #expect(dirtyPlan.priorityIDs == [101])
        #expect(dirtyPlan.deferredIDs == [103])

        // 5. Long idle (>60s elapsed): Active window alone in Wave 1 (fast ~15-38ms delivery);
        // dirty visible window first, then stale visible background windows, then overflow in Wave 2.
        let longIdlePlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: onScreen,
            activeWindowID: 101,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs + 75_000_000_000
        )
        #expect(longIdlePlan.priorityIDs == [101])
        #expect(longIdlePlan.deferredIDs == [103, 102, 104, 105, 106])

        // Storing a fresh capture for 103 clears its dirty flag
        provider.store(dummyImage, for: 103, capturedAtNs: baseNs + 10_000_000_000)
        let postStorePlan = provider.planCaptureWaves(
            for: windows,
            onScreenWindowIDs: onScreen,
            activeWindowID: 101,
            activeFreshnessMs: 600,
            backgroundFreshnessMs: 60_000,
            visibleLimit: 4,
            nowNs: baseNs + 12_000_000_000
        )
        #expect(postStorePlan.priorityIDs == [101])
        #expect(postStorePlan.deferredIDs.isEmpty)
    }
}
