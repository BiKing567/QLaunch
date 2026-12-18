import CoreGraphics
import Foundation

/// Normalizes custom application icons to macOS Launchpad proportions (`824x824`
/// superellipse plate centered in a `1024x1024` canvas) and fills transparent
/// regions with white in Light Mode and black in Dark Mode.
public enum CustomAppIconRenderer {
    public static let plateInsetRatio: CGFloat = 100.0 / 1024.0
    public static let plateSizeRatio: CGFloat = 824.0 / 1024.0
    public static let transparentLogoInnerPaddingRatio: CGFloat = 0.11

    private static let squircleExponent: CGFloat = 4.8
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    private enum LayoutMode {
        case opaqueFullBleed
        case existingSquircle
        case transparentFullBleedCutout
        case transparentArtwork
    }

    private struct ArtworkTone {
        let meanLuminance: Double
        let meanChroma: Double
        let contrastWithBlackRatio: Double
        let contrastWithWhiteRatio: Double
        let isNearMonochrome: Bool

        init(
            meanLuminance: Double = 0,
            meanChroma: Double = 0,
            contrastWithBlackRatio: Double = 0,
            contrastWithWhiteRatio: Double = 0,
            isNearMonochrome: Bool = true
        ) {
            self.meanLuminance = meanLuminance
            self.meanChroma = meanChroma
            self.contrastWithBlackRatio = contrastWithBlackRatio
            self.contrastWithWhiteRatio = contrastWithWhiteRatio
            self.isNearMonochrome = isNearMonochrome
        }
    }

    private struct SourceAnalysis {
        let mode: LayoutMode
        let cropRect: CGRect
        let transparentRatio: Double
        let tone: ArtworkTone

        init(
            mode: LayoutMode,
            cropRect: CGRect,
            transparentRatio: Double = 0,
            tone: ArtworkTone = ArtworkTone()
        ) {
            self.mode = mode
            self.cropRect = cropRect
            self.transparentRatio = transparentRatio
            self.tone = tone
        }
    }

    public static func isDarkAppearanceName(_ name: String) -> Bool {
        name.localizedCaseInsensitiveContains("dark")
    }

    public static func makeSquirclePath(in rect: CGRect, segments: Int = 128) -> CGPath {
        let path = CGMutablePath()
        let count = max(16, segments)
        let cx = rect.midX
        let cy = rect.midY
        let a = rect.width * 0.5
        let b = rect.height * 0.5
        let power = 2.0 / squircleExponent

        for i in 0..<count {
            let theta = (CGFloat(i) / CGFloat(count)) * (.pi * 2.0)
            let cosT = cos(theta)
            let sinT = sin(theta)
            let x = cx + a * (cosT >= 0 ? 1.0 : -1.0) * pow(abs(cosT), power)
            let y = cy + b * (sinT >= 0 ? 1.0 : -1.0) * pow(abs(sinT), power)
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        path.closeSubpath()
        return path
    }

    public static func render(_ source: CGImage, pixelSize: Int, isDark: Bool) -> CGImage? {
        guard pixelSize > 0, source.width > 0, source.height > 0 else { return nil }

        let analysis = analyze(source)
        let size = CGFloat(pixelSize)
        let plateInset = size * plateInsetRatio
        let plateSize = size * plateSizeRatio
        let plateRect = CGRect(x: plateInset, y: plateInset, width: plateSize, height: plateSize)
        let squirclePath = makeSquirclePath(in: plateRect)

        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        ctx.interpolationQuality = .high

        let darkBase = CGColor(colorSpace: displayP3, components: [0, 0, 0, 1])!
        let lightBase = CGColor(colorSpace: displayP3, components: [1, 1, 1, 1])!
        let preferredBaseColor = isDark ? darkBase : lightBase

        let collidesWithDarkBase = analysis.tone.contrastWithBlackRatio < 0.18
            && analysis.tone.meanLuminance < 0.22
        let collidesWithLightBase = analysis.tone.contrastWithWhiteRatio < 0.18
            && analysis.tone.meanLuminance > 0.78
        let collidesWithPreferredBase = isDark ? collidesWithDarkBase : collidesWithLightBase

        var baseColor = preferredBaseColor
        var invertArtwork = false

        if analysis.transparentRatio >= 0.01, collidesWithPreferredBase {
            if analysis.mode == .transparentArtwork, analysis.tone.isNearMonochrome {
                // Keep the appearance-matched base and invert monochrome artwork so it stays visible.
                baseColor = preferredBaseColor
                invertArtwork = true
            } else {
                // Keep artwork colors intact and flip the plate to the high-contrast opposite.
                baseColor = isDark ? lightBase : darkBase
            }
        }

        // Subtle macOS icon drop shadow matching native Launchpad icons.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -size * (10.0 / 1024.0)),
            blur: size * (14.0 / 1024.0),
            color: CGColor(gray: 0, alpha: 0.28)
        )
        ctx.addPath(squirclePath)
        ctx.setFillColor(baseColor)
        ctx.fillPath()
        ctx.restoreGState()

        // Clip to the continuous squircle plate and fill the appearance-adaptive base.
        ctx.saveGState()
        ctx.addPath(squirclePath)
        ctx.clip()

        ctx.setFillColor(baseColor)
        ctx.fill(plateRect)

        if !analysis.cropRect.isEmpty, let cropped = source.cropping(to: analysis.cropRect) {
            let artwork = invertArtwork ? (invertRGB(cropped) ?? cropped) : cropped
            let drawRect = targetDrawRect(
                for: analysis.mode,
                croppedWidth: CGFloat(cropped.width),
                croppedHeight: CGFloat(cropped.height),
                plateRect: plateRect
            )
            ctx.draw(artwork, in: drawRect)
        }

        if pixelSize >= 64 {
            ctx.addPath(squirclePath)
            ctx.setLineWidth(max(1.0, size * (2.0 / 1024.0)))
            ctx.setStrokeColor(CGColor(gray: isDark ? 1.0 : 0.0, alpha: isDark ? 0.12 : 0.06))
            ctx.strokePath()
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }

    private static func targetDrawRect(
        for mode: LayoutMode,
        croppedWidth: CGFloat,
        croppedHeight: CGFloat,
        plateRect: CGRect
    ) -> CGRect {
        guard croppedWidth > 0, croppedHeight > 0 else { return plateRect }
        switch mode {
        case .opaqueFullBleed:
            // Aspect-fill inside the clipped squircle so non-square images are never stretched.
            let scale = max(plateRect.width / croppedWidth, plateRect.height / croppedHeight)
            let w = croppedWidth * scale
            let h = croppedHeight * scale
            return CGRect(
                x: plateRect.midX - w * 0.5,
                y: plateRect.midY - h * 0.5,
                width: w,
                height: h
            )

        case .existingSquircle, .transparentFullBleedCutout:
            // Fit tightly within the squircle plate without extra padding.
            return aspectFitRect(width: croppedWidth, height: croppedHeight, in: plateRect)

        case .transparentArtwork:
            let inset = plateRect.width * transparentLogoInnerPaddingRatio
            let safeBox = plateRect.insetBy(dx: inset, dy: inset)
            return aspectFitRect(width: croppedWidth, height: croppedHeight, in: safeBox)
        }
    }

    private static func aspectFitRect(width: CGFloat, height: CGFloat, in bounds: CGRect) -> CGRect {
        let scale = min(bounds.width / width, bounds.height / height)
        let w = width * scale
        let h = height * scale
        return CGRect(
            x: bounds.midX - w * 0.5,
            y: bounds.midY - h * 0.5,
            width: w,
            height: h
        )
    }

    private static func analyze(_ source: CGImage) -> SourceAnalysis {
        let srcW = source.width
        let srcH = source.height
        let fullRect = CGRect(x: 0, y: 0, width: srcW, height: srcH)

        let maxSide = 256
        let longSide = max(srcW, srcH)
        let scale = longSide > maxSide ? CGFloat(maxSide) / CGFloat(longSide) : 1.0
        let aw = max(1, Int((CGFloat(srcW) * scale).rounded()))
        let ah = max(1, Int((CGFloat(srcH) * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: aw,
            height: ah,
            bitsPerComponent: 8,
            bytesPerRow: aw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ), let data = ctx.data else {
            return SourceAnalysis(mode: .opaqueFullBleed, cropRect: fullRect)
        }

        ctx.clear(CGRect(x: 0, y: 0, width: aw, height: ah))
        ctx.interpolationQuality = .low
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: aw, height: ah))

        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let totalPixels = aw * ah
        var transparentCount = 0

        var cMinX = aw, cMaxX = -1, cMinY = ah, cMaxY = -1
        var sMinX = aw, sMaxX = -1, sMinY = ah, sMaxY = -1

        for y in 0..<ah {
            for x in 0..<aw {
                let a = ptr[(y * aw + x) * 4 + 3]
                if a < 250 {
                    transparentCount += 1
                }
                if a > 8 {
                    if x < cMinX { cMinX = x }
                    if x > cMaxX { cMaxX = x }
                    if y < cMinY { cMinY = y }
                    if y > cMaxY { cMaxY = y }
                }
                if a >= 160 {
                    if x < sMinX { sMinX = x }
                    if x > sMaxX { sMaxX = x }
                    if y < sMinY { sMinY = y }
                    if y > sMaxY { sMaxY = y }
                }
            }
        }

        guard cMaxX >= cMinX, cMaxY >= cMinY else {
            return SourceAnalysis(mode: .transparentArtwork, cropRect: .zero)
        }

        let transparentRatio = Double(transparentCount) / Double(max(1, totalPixels))
        let tone = analyzeTone(
            ptr: ptr, aw: aw,
            minX: cMinX, maxX: cMaxX, minY: cMinY, maxY: cMaxY
        )
        if transparentRatio < 0.01 {
            return SourceAnalysis(
                mode: .opaqueFullBleed,
                cropRect: fullRect,
                transparentRatio: transparentRatio,
                tone: tone
            )
        }

        if sMaxX >= sMinX, sMaxY >= sMinY {
            let sw = sMaxX - sMinX + 1
            let sh = sMaxY - sMinY + 1
            let solidAspect = CGFloat(sw) / CGFloat(max(1, sh))
            if (0.90...1.11).contains(solidAspect), sw >= 8, sh >= 8 {
                var insideTotal = 0
                var insideOpaque = 0
                let halfW = Double(sw) * 0.5
                let halfH = Double(sh) * 0.5
                let cx = Double(sMinX) + halfW
                let cy = Double(sMinY) + halfH
                let exp = Double(squircleExponent)
                for y in sMinY...sMaxY {
                    for x in sMinX...sMaxX {
                        let nx = abs((Double(x) + 0.5 - cx) / halfW)
                        let ny = abs((Double(y) + 0.5 - cy) / halfH)
                        if pow(nx, exp) + pow(ny, exp) <= 1.0 {
                            insideTotal += 1
                            if ptr[(y * aw + x) * 4 + 3] >= 200 {
                                insideOpaque += 1
                            }
                        }
                    }
                }
                if insideTotal > 0, Double(insideOpaque) / Double(insideTotal) >= 0.94 {
                    let crop = mapAnalysisRectToSource(
                        minX: sMinX, maxX: sMaxX, minY: sMinY, maxY: sMaxY,
                        aw: aw, ah: ah, srcW: srcW, srcH: srcH
                    )
                    return SourceAnalysis(
                        mode: .existingSquircle,
                        cropRect: crop,
                        transparentRatio: transparentRatio,
                        tone: tone
                    )
                }
            }
        }

        let cw = cMaxX - cMinX + 1
        let ch = cMaxY - cMinY + 1
        let contentAspect = CGFloat(cw) / CGFloat(max(1, ch))
        if (0.90...1.11).contains(contentAspect), cw >= 8, ch >= 8 {
            if edgesLookFullBleed(
                ptr: ptr, aw: aw,
                minX: cMinX, maxX: cMaxX, minY: cMinY, maxY: cMaxY
            ) {
                let crop = mapAnalysisRectToSource(
                    minX: cMinX, maxX: cMaxX, minY: cMinY, maxY: cMaxY,
                    aw: aw, ah: ah, srcW: srcW, srcH: srcH
                )
                return SourceAnalysis(
                    mode: .transparentFullBleedCutout,
                    cropRect: crop,
                    transparentRatio: transparentRatio,
                    tone: tone
                )
            }
        }

        let crop = mapAnalysisRectToSource(
            minX: cMinX, maxX: cMaxX, minY: cMinY, maxY: cMaxY,
            aw: aw, ah: ah, srcW: srcW, srcH: srcH
        )
        return SourceAnalysis(
            mode: .transparentArtwork,
            cropRect: crop,
            transparentRatio: transparentRatio,
            tone: tone
        )
    }

    private static func analyzeTone(
        ptr: UnsafePointer<UInt8>,
        aw: Int,
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int
    ) -> ArtworkTone {
        guard maxX >= minX, maxY >= minY else { return ArtworkTone() }

        var totalWeight = 0.0
        var luminanceSum = 0.0
        var chromaSum = 0.0
        var blackContrastWeight = 0.0
        var whiteContrastWeight = 0.0

        for y in minY...maxY {
            for x in minX...maxX {
                let offset = (y * aw + x) * 4
                let a = Int(ptr[offset + 3])
                guard a >= 40 else { continue }

                let weight = Double(a) / 255.0
                let alpha = Double(a)
                let r = min(1.0, Double(ptr[offset]) / alpha)
                let g = min(1.0, Double(ptr[offset + 1]) / alpha)
                let b = min(1.0, Double(ptr[offset + 2]) / alpha)

                let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let maxChannel = max(r, g, b)
                let minChannel = min(r, g, b)

                totalWeight += weight
                luminanceSum += luminance * weight
                chromaSum += (maxChannel - minChannel) * weight
                if luminance >= 0.18 || maxChannel >= 0.28 {
                    blackContrastWeight += weight
                }
                if luminance <= 0.82 || minChannel <= 0.72 {
                    whiteContrastWeight += weight
                }
            }
        }

        guard totalWeight > 0 else { return ArtworkTone() }
        let meanChroma = chromaSum / totalWeight
        return ArtworkTone(
            meanLuminance: luminanceSum / totalWeight,
            meanChroma: meanChroma,
            contrastWithBlackRatio: blackContrastWeight / totalWeight,
            contrastWithWhiteRatio: whiteContrastWeight / totalWeight,
            isNearMonochrome: meanChroma < 0.12
        )
    }

    private static func invertRGB(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ), let data = ctx.data else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let ptr = data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<(width * height) {
            let offset = i * 4
            let a = Int(ptr[offset + 3])
            ptr[offset] = UInt8(max(0, a - Int(ptr[offset])))
            ptr[offset + 1] = UInt8(max(0, a - Int(ptr[offset + 1])))
            ptr[offset + 2] = UInt8(max(0, a - Int(ptr[offset + 2])))
        }
        return ctx.makeImage()
    }

    private static func edgesLookFullBleed(
        ptr: UnsafePointer<UInt8>,
        aw: Int,
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int
    ) -> Bool {
        let cw = maxX - minX + 1
        let ch = maxY - minY + 1
        let xStart = minX + cw / 4
        let xEnd = maxX - cw / 4
        let yStart = minY + ch / 4
        let yEnd = maxY - ch / 4
        guard xEnd >= xStart, yEnd >= yStart else { return false }

        func stripCoverage(xs: ClosedRange<Int>, ys: ClosedRange<Int>) -> Double {
            var total = 0
            var opaque = 0
            for y in ys {
                for x in xs {
                    total += 1
                    if ptr[(y * aw + x) * 4 + 3] >= 200 {
                        opaque += 1
                    }
                }
            }
            return total > 0 ? Double(opaque) / Double(total) : 0
        }

        let topEnd = min(maxY, minY + 1)
        let bottomStart = max(minY, maxY - 1)
        let leftEnd = min(maxX, minX + 1)
        let rightStart = max(minX, maxX - 1)

        return stripCoverage(xs: xStart...xEnd, ys: minY...topEnd) >= 0.65
            && stripCoverage(xs: xStart...xEnd, ys: bottomStart...maxY) >= 0.65
            && stripCoverage(xs: minX...leftEnd, ys: yStart...yEnd) >= 0.65
            && stripCoverage(xs: rightStart...maxX, ys: yStart...yEnd) >= 0.65
    }

    private static func mapAnalysisRectToSource(
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int,
        aw: Int,
        ah: Int,
        srcW: Int,
        srcH: Int
    ) -> CGRect {
        let scaleX = CGFloat(srcW) / CGFloat(aw)
        let scaleY = CGFloat(srcH) / CGFloat(ah)
        let x0 = max(0, Int(floor(CGFloat(minX) * scaleX)))
        let y0 = max(0, Int(floor(CGFloat(minY) * scaleY)))
        let x1 = min(srcW, Int(ceil(CGFloat(maxX + 1) * scaleX)))
        let y1 = min(srcH, Int(ceil(CGFloat(maxY + 1) * scaleY)))
        guard x1 > x0, y1 > y0 else { return .zero }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}
