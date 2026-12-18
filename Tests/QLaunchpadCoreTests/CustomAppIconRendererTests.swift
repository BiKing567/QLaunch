import CoreGraphics
import XCTest
@testable import QLaunchpadCore

final class CustomAppIconRendererTests: XCTestCase {
    private struct RGBA: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    func testOpaqueRectangularImageAdaptsToSquircleWithoutStretching() throws {
        // 400x200 solid red rectangle (2:1 wide)
        let src = try makeTestCGImage(width: 400, height: 200) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        }

        let rendered = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        XCTAssertEqual(rendered.width, 256)
        XCTAssertEqual(rendered.height, 256)

        let pixels = try extractRGBA(from: rendered)
        // Outer corners are transparent (macOS 100/1024 margin + squircle clipping)
        XCTAssertEqual(pixels[pixelOffset(x: 2, y: 2, width: 256) + 3], 0)
        XCTAssertEqual(pixels[pixelOffset(x: 253, y: 253, width: 256) + 3], 0)

        // Center and inner plate edge are opaque red (aspect-fill crops horizontally instead of showing white bars)
        let center = pixel(atX: 128, y: 128, in: pixels, width: 256)
        XCTAssertEqual(center.a, 255)
        XCTAssertGreaterThan(center.r, 200)
        XCTAssertLessThan(center.g, 40)

        let topInsidePlate = pixel(atX: 128, y: 36, in: pixels, width: 256)
        XCTAssertEqual(topInsidePlate.a, 255)
        XCTAssertGreaterThan(topInsidePlate.r, 200)
    }

    func testTransparentLogoFillsWhiteInLightModeAndBlackInDarkModeWithAdaptiveScaling() throws {
        // 256x256 transparent canvas with a small 64x32 wide blue logo centered inside
        let src = try makeTestCGImage(width: 256, height: 256) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(CGColor(red: 0, green: 0.45, blue: 1.0, alpha: 1))
            ctx.fill(CGRect(x: 96, y: 112, width: 64, height: 32))
        }

        let light = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))

        let lightPixels = try extractRGBA(from: light)
        let darkPixels = try extractRGBA(from: dark)

        // Inside the plate above the logo (y=42, x=128) should be white in Light Mode, black in Dark Mode
        let lightBg = pixel(atX: 128, y: 42, in: lightPixels, width: 256)
        XCTAssertEqual(lightBg, RGBA(r: 255, g: 255, b: 255, a: 255))

        let darkBg = pixel(atX: 128, y: 42, in: darkPixels, width: 256)
        XCTAssertEqual(darkBg, RGBA(r: 0, g: 0, b: 0, a: 255))

        // Verify adaptive scaling: the 64x32 (2:1) logo should be scaled up to fill the safe box width (~160px)
        // while preserving its 2:1 aspect ratio (~160x80).
        let blueBounds = boundingBox(in: lightPixels, width: 256, height: 256) { rgba in
            rgba.a == 255 && rgba.b > 200 && rgba.r < 120
        }
        let bw = blueBounds.maxX - blueBounds.minX + 1
        let bh = blueBounds.maxY - blueBounds.minY + 1
        XCTAssertGreaterThan(bw, 140)
        XCTAssertLessThan(bw, 180)
        XCTAssertGreaterThan(bh, 65)
        XCTAssertLessThan(bh, 95)
        XCTAssertEqual(Double(bw) / Double(bh), 2.0, accuracy: 0.15)
    }

    func testOrientationIsNotFlippedVertically() throws {
        // Asymmetric transparent image: green block ONLY in top-left quadrant (in CGContext row 0 = top)
        let src = try makeTestCGImage(width: 200, height: 200) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 200, height: 200))
            ctx.setFillColor(CGColor(red: 0, green: 0.85, blue: 0.2, alpha: 1))
            // Note: CGContext origin is bottom-left, so y=100..200 is the TOP half in image space.
            ctx.fill(CGRect(x: 20, y: 120, width: 60, height: 60))
        }

        let rendered = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let pixels = try extractRGBA(from: rendered)

        // Since crop only has the green block, it fills the centered logo box; verify with a
        // full-canvas asymmetric image where both top-left (green) and bottom-right (white/clear) exist:
        let fullSrc = try makeTestCGImage(width: 200, height: 200) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            ctx.setFillColor(CGColor(red: 0, green: 0.85, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 120, width: 80, height: 80)) // top-left in rendered image
        }
        let fullRendered = try XCTUnwrap(CustomAppIconRenderer.render(fullSrc, pixelSize: 256, isDark: false))
        let fullPixels = try extractRGBA(from: fullRendered)
        let topLeft = pixel(atX: 64, y: 64, in: fullPixels, width: 256)
        let bottomRight = pixel(atX: 192, y: 192, in: fullPixels, width: 256)
        XCTAssertGreaterThan(topLeft.g, 180)
        XCTAssertLessThan(topLeft.r, 80)
        XCTAssertEqual(bottomRight, RGBA(r: 255, g: 255, b: 255, a: 255))
        _ = pixels
    }

    func testFullBleedWithTransparentCenterCutoutFillsCenterByAppearance() throws {
        // Opaque red border around a transparent center square
        let src = try makeTestCGImage(width: 200, height: 200) { ctx in
            ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            ctx.clear(CGRect(x: 60, y: 60, width: 80, height: 80))
        }

        let light = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))

        let lightPixels = try extractRGBA(from: light)
        let darkPixels = try extractRGBA(from: dark)

        // Center cutout fills white in Light Mode, black in Dark Mode
        XCTAssertEqual(pixel(atX: 128, y: 128, in: lightPixels, width: 256), RGBA(r: 255, g: 255, b: 255, a: 255))
        XCTAssertEqual(pixel(atX: 128, y: 128, in: darkPixels, width: 256), RGBA(r: 0, g: 0, b: 0, a: 255))

        // Outer border fills edge-to-edge inside plate (x=128, y=36)
        let edgeLight = pixel(atX: 128, y: 36, in: lightPixels, width: 256)
        XCTAssertGreaterThan(edgeLight.r, 180)
        XCTAssertLessThan(edgeLight.g, 60)
    }

    func testExistingMacOSSquircleIconDoesNotShrinkWithInnerBorder() throws {
        // Construct a 256x256 already-formatted macOS squircle icon (100/1024 margin, 824/1024 solid purple plate)
        let src = try makeTestCGImage(width: 256, height: 256) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            let inset = 256.0 * CustomAppIconRenderer.plateInsetRatio
            let plate = 256.0 * CustomAppIconRenderer.plateSizeRatio
            let path = CustomAppIconRenderer.makeSquirclePath(in: CGRect(x: inset, y: inset, width: plate, height: plate))
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0.55, green: 0.2, blue: 0.85, alpha: 1))
            ctx.fillPath()
        }

        let rendered = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let pixels = try extractRGBA(from: rendered)

        // Near top edge of the squircle plate (y=32, x=128) must be purple, NOT a white inner border
        let topPlate = pixel(atX: 128, y: 32, in: pixels, width: 256)
        XCTAssertGreaterThan(topPlate.b, 150)
        XCTAssertLessThan(topPlate.g, 100)
    }

    func testBlackMonochromeLogoOnTransparentInvertsOnDarkBaseInDarkMode() throws {
        // 256x256 transparent canvas with a wide black monochrome logo centered inside
        let src = try makeTestCGImage(width: 256, height: 256) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 68, y: 93, width: 120, height: 70))
        }

        let light = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))

        let lightPixels = try extractRGBA(from: light)
        let darkPixels = try extractRGBA(from: dark)

        // Light Mode remains black logo on white plate
        let lightLogo = pixel(atX: 128, y: 128, in: lightPixels, width: 256)
        XCTAssertEqual(lightLogo.a, 255)
        XCTAssertLessThan(lightLogo.r, 40)
        XCTAssertEqual(pixel(atX: 128, y: 42, in: lightPixels, width: 256), RGBA(r: 255, g: 255, b: 255, a: 255))

        // Dark Mode keeps the dark plate but inverts the black logo to bright artwork
        let darkLogo = pixel(atX: 128, y: 128, in: darkPixels, width: 256)
        XCTAssertEqual(darkLogo.a, 255)
        XCTAssertGreaterThan(darkLogo.r, 200)
        XCTAssertGreaterThan(darkLogo.g, 200)
        XCTAssertGreaterThan(darkLogo.b, 200)
        XCTAssertEqual(pixel(atX: 128, y: 42, in: darkPixels, width: 256), RGBA(r: 0, g: 0, b: 0, a: 255))
    }

    func testWhiteMonochromeLogoOnTransparentInvertsOnLightBaseInLightMode() throws {
        // 256x256 transparent canvas with a wide white monochrome logo centered inside
        let src = try makeTestCGImage(width: 256, height: 256) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 68, y: 93, width: 120, height: 70))
        }

        let light = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))

        let lightPixels = try extractRGBA(from: light)
        let darkPixels = try extractRGBA(from: dark)

        // Light Mode keeps the white plate but inverts the white logo to dark artwork
        let lightLogo = pixel(atX: 128, y: 128, in: lightPixels, width: 256)
        XCTAssertEqual(lightLogo.a, 255)
        XCTAssertLessThan(lightLogo.r, 40)
        XCTAssertLessThan(lightLogo.g, 40)
        XCTAssertLessThan(lightLogo.b, 40)
        XCTAssertEqual(pixel(atX: 128, y: 42, in: lightPixels, width: 256), RGBA(r: 255, g: 255, b: 255, a: 255))

        // Dark Mode remains white logo on black plate
        let darkLogo = pixel(atX: 128, y: 128, in: darkPixels, width: 256)
        XCTAssertEqual(darkLogo.a, 255)
        XCTAssertGreaterThan(darkLogo.r, 200)
        XCTAssertEqual(pixel(atX: 128, y: 42, in: darkPixels, width: 256), RGBA(r: 0, g: 0, b: 0, a: 255))
    }

    func testFullBleedBlackShapeWithTransparentCutoutUsesWhiteBaseInDarkMode() throws {
        // Opaque black full-bleed square with a transparent center cutout
        let src = try makeTestCGImage(width: 200, height: 200) { ctx in
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            ctx.clear(CGRect(x: 60, y: 60, width: 80, height: 80))
        }

        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))
        let darkPixels = try extractRGBA(from: dark)

        // Center cutout must contrast against the black body rather than matching it
        let center = pixel(atX: 128, y: 128, in: darkPixels, width: 256)
        XCTAssertEqual(center.a, 255)
        XCTAssertGreaterThan(center.r, 240)
        XCTAssertGreaterThan(center.g, 240)
        XCTAssertGreaterThan(center.b, 240)

        let edge = pixel(atX: 128, y: 36, in: darkPixels, width: 256)
        XCTAssertLessThan(edge.r, 40)
        XCTAssertLessThan(edge.g, 40)
        XCTAssertLessThan(edge.b, 40)
    }

    func testFullBleedWhiteShapeWithTransparentCutoutUsesBlackBaseInLightMode() throws {
        // Opaque white full-bleed square with a transparent center cutout
        let src = try makeTestCGImage(width: 200, height: 200) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            ctx.clear(CGRect(x: 60, y: 60, width: 80, height: 80))
        }

        let light = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: false))
        let lightPixels = try extractRGBA(from: light)

        // Center cutout must contrast against the white body rather than matching it
        let center = pixel(atX: 128, y: 128, in: lightPixels, width: 256)
        XCTAssertEqual(center.a, 255)
        XCTAssertLessThan(center.r, 40)
        XCTAssertLessThan(center.g, 40)
        XCTAssertLessThan(center.b, 40)

        let edge = pixel(atX: 128, y: 36, in: lightPixels, width: 256)
        XCTAssertGreaterThan(edge.r, 240)
        XCTAssertGreaterThan(edge.g, 240)
        XCTAssertGreaterThan(edge.b, 240)
    }

    func testDarkColoredLogoOnTransparentUsesLightBaseInDarkMode() throws {
        // Very dark navy (non-monochrome) wide logo on transparent canvas
        let src = try makeTestCGImage(width: 256, height: 256) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(CGColor(red: 0.02, green: 0.04, blue: 0.18, alpha: 1))
            ctx.fill(CGRect(x: 68, y: 93, width: 120, height: 70))
        }

        let dark = try XCTUnwrap(CustomAppIconRenderer.render(src, pixelSize: 256, isDark: true))
        let darkPixels = try extractRGBA(from: dark)

        // Base flips to light so the dark blue artwork remains visible in its original hue
        let bg = pixel(atX: 128, y: 42, in: darkPixels, width: 256)
        XCTAssertGreaterThan(bg.r, 240)
        XCTAssertGreaterThan(bg.g, 240)
        XCTAssertGreaterThan(bg.b, 240)

        let logo = pixel(atX: 128, y: 128, in: darkPixels, width: 256)
        XCTAssertEqual(logo.a, 255)
        XCTAssertGreaterThan(logo.b, logo.r + 15)
        XCTAssertGreaterThan(logo.b, 25)
    }

    // MARK: - Helpers

    private func makeTestCGImage(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
        )
        draw(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    private func extractRGBA(from image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
        )
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = try XCTUnwrap(ctx.data?.assumingMemoryBound(to: UInt8.self))
        return Array(UnsafeBufferPointer(start: ptr, count: w * h * 4))
    }

    private func pixelOffset(x: Int, y: Int, width: Int) -> Int {
        (y * width + x) * 4
    }

    private func pixel(atX x: Int, y: Int, in buffer: [UInt8], width: Int) -> RGBA {
        let offset = pixelOffset(x: x, y: y, width: width)
        return RGBA(
            r: buffer[offset],
            g: buffer[offset + 1],
            b: buffer[offset + 2],
            a: buffer[offset + 3]
        )
    }

    private func boundingBox(
        in buffer: [UInt8],
        width: Int,
        height: Int,
        predicate: (RGBA) -> Bool
    ) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let p = pixel(atX: x, y: y, in: buffer, width: width)
                if predicate(p) {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        return (minX, maxX, minY, maxY)
    }
}
