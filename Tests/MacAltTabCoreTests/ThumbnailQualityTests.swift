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
}
