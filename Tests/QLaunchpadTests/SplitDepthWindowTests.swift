import AppKit
import Metal
import QuartzCore
import ScreenCaptureKit
import XCTest

@testable import QLaunchpad

@MainActor
final class SplitDepthWindowTests: XCTestCase {
    private struct Submission: Equatable {
        let generation: UInt64
        let result: FolderDepthBlurSubmissionResult
        let progress: CGFloat
    }

    private struct WindowFrame {
        let width: Int
        let height: Int
        let rgba: [UInt8]

        var centralHorizontalSharpness: Double {
            let minX = width / 4
            let maxX = width * 3 / 4
            let minY = height / 4
            let maxY = height * 3 / 4
            var total = 0
            var count = 0

            for y in minY..<maxY {
                for x in (minX + 1)..<maxX {
                    let current = luminance(x: x, y: y)
                    let previous = luminance(x: x - 1, y: y)
                    total += abs(current - previous)
                    count += 1
                }
            }
            return count == 0 ? 0 : Double(total) / Double(count)
        }

        func meanAbsoluteDifference(from other: WindowFrame) -> Double {
            guard width == other.width, height == other.height else { return .infinity }
            guard !rgba.isEmpty else { return 0 }
            var total = 0
            for index in rgba.indices {
                total += abs(Int(rgba[index]) - Int(other.rgba[index]))
            }
            return Double(total) / Double(rgba.count)
        }

        private func luminance(x: Int, y: Int) -> Int {
            let index = (y * width + x) * 4
            let red = Int(rgba[index])
            let green = Int(rgba[index + 1])
            let blue = Int(rgba[index + 2])
            return (red * 299 + green * 587 + blue * 114) / 1000
        }
    }

    private final class SyntheticTextureRenderer {
        private let device: MTLDevice
        private let scale: CGFloat
        private(set) var error: Error?
        private var retainedSources: [MTLTexture] = []

        init(device: MTLDevice, scale: CGFloat) {
            self.device = device
            self.scale = scale
        }

        func render(commandBuffer: MTLCommandBuffer, target: MTLTexture) {
            guard error == nil else { return }
            do {
                let source = try makeSource(
                    width: target.width,
                    height: target.height,
                    pixelFormat: target.pixelFormat
                )
                retainedSources.append(source)
                guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                    throw SyntheticTextureError.cannotCreateBlitEncoder
                }
                blit.copy(
                    from: source,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: .init(x: 0, y: 0, z: 0),
                    sourceSize: .init(width: target.width, height: target.height, depth: 1),
                    to: target,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: .init(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
            } catch {
                self.error = error
            }
        }

        private func makeSource(
            width: Int,
            height: Int,
            pixelFormat: MTLPixelFormat
        ) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: width,
                height: height,
                mipmapped: false
            )
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw SyntheticTextureError.cannotCreateSourceTexture
            }

            let cellWidth = max(2, Int((28 * scale).rounded()))
            let stripeWidth = max(1, Int((14 * scale).rounded()))
            switch pixelFormat {
            case .bgra8Unorm:
                var pixels = [UInt8](repeating: 0, count: width * height * 4)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = (y * width + x) * 4
                        if isBright(x: x, cellWidth: cellWidth, stripeWidth: stripeWidth) {
                            pixels[offset] = 72
                            pixels[offset + 1] = 224
                            pixels[offset + 2] = 245
                        } else {
                            pixels[offset] = 34
                            pixels[offset + 1] = 20
                            pixels[offset + 2] = 12
                        }
                        pixels[offset + 3] = 255
                    }
                }
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: pixels,
                    bytesPerRow: width * 4
                )
            case .rgba16Float:
                var pixels = [Float16](repeating: 0, count: width * height * 4)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = (y * width + x) * 4
                        if isBright(x: x, cellWidth: cellWidth, stripeWidth: stripeWidth) {
                            pixels[offset] = 245.0 / 255.0
                            pixels[offset + 1] = 224.0 / 255.0
                            pixels[offset + 2] = 72.0 / 255.0
                        } else {
                            pixels[offset] = 12.0 / 255.0
                            pixels[offset + 1] = 20.0 / 255.0
                            pixels[offset + 2] = 34.0 / 255.0
                        }
                        pixels[offset + 3] = 1
                    }
                }
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: pixels,
                    bytesPerRow: width * MemoryLayout<Float16>.stride * 4
                )
            default:
                throw SyntheticTextureError.unsupportedPixelFormat(pixelFormat)
            }
            return texture
        }

        private func isBright(x: Int, cellWidth: Int, stripeWidth: Int) -> Bool {
            (x % cellWidth) < stripeWidth
        }
    }

    private enum SyntheticTextureError: Error {
        case cannotCreateBlitEncoder
        case cannotCreateSourceTexture
        case unsupportedPixelFormat(MTLPixelFormat)
    }

    private enum WindowCaptureError: Error {
        case windowUnavailable(CGWindowID)
    }

    func testBackdropPresentsReversesAndRestoresSharpPixelsInOwnWindow() async throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw XCTSkip("Metal command queue unavailable")
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("Display unavailable")
        }

        let size = CGSize(width: 240, height: 160)
        let bounds = CGRect(origin: .zero, size: size)
        let backdrop = FolderDepthBackdropView(frame: bounds)
        let window = NSWindow(
            contentRect: bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.contentView = backdrop
        window.setFrameOrigin(
            NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY)
        )
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
        let scale = window.backingScaleFactor
        let renderer = SyntheticTextureRenderer(device: device, scale: scale)
        var submissions: [Submission] = []
        var readyStates: [Bool] = []
        let token: UInt64 = 77

        backdrop.onSubmissionResult = { generation, result, progress in
            submissions.append(
                Submission(generation: generation, result: result, progress: progress)
            )
        }
        backdrop.onReadyChange = { readyStates.append($0) }

        backdrop.bake(
            device: device,
            commandQueue: commandQueue,
            boundsSize: size,
            scale: scale,
            initialProgress: 0,
            defersReveal: true,
            submissionToken: token,
            renderPass: renderer.render
        )
        XCTAssertNil(renderer.error)
        let initialPresented = await waitForPresented(
            progress: 0,
            submissions: { submissions },
            failed: { backdrop.bakeFailed }
        )
        XCTAssertTrue(initialPresented, "The synthetic Metal texture must present successfully")
        XCTAssertEqual(backdrop.currentPresentationGeneration, token)
        XCTAssertTrue(backdrop.isReady)
        XCTAssertFalse(backdrop.isBaking)
        XCTAssertFalse(backdrop.bakeFailed)
        XCTAssertEqual(backdrop.depthProgress, 0, accuracy: 0.000_001)
        XCTAssertEqual(readyStates.last, true)

        backdrop.updateProgress(0)
        CATransaction.flush()
        let layers = try XCTUnwrap(BackdropLayers(backdrop: backdrop))
        XCTAssertFalse(backdrop.isHidden)
        XCTAssertEqual(layers.container.opacity, 1, accuracy: 0.001)
        XCTAssertFalse(layers.metal.isHidden)
        XCTAssertTrue(layers.fallback.isHidden)

        let baseline = try await captureWhen(
            window: window,
            width: Int(size.width),
            height: Int(size.height),
            timeout: .seconds(3)
        ) { $0.centralHorizontalSharpness > 1 }

        backdrop.updateProgress(1)
        CATransaction.flush()
        XCTAssertTrue(
            CATransform3DEqualToTransform(
                layers.container.transform,
                FolderDepthBackdropView.sinkTransform(progress: 1).transform
            )
        )
        let openPresented = await waitForPresented(
            progress: 1,
            submissions: { submissions },
            failed: { backdrop.bakeFailed }
        )
        XCTAssertTrue(openPresented)
        let fullyOpen = try await captureWhen(
            window: window,
            width: Int(baseline.width),
            height: Int(baseline.height),
            timeout: .seconds(3)
        ) { frame in
            frame.centralHorizontalSharpness
                < baseline.centralHorizontalSharpness * 0.7
        }
        XCTAssertLessThan(
            fullyOpen.centralHorizontalSharpness,
            baseline.centralHorizontalSharpness * 0.7,
            "MPS blur must soften the synthetic stripes at full depth"
        )

        backdrop.updateProgress(0.28)
        CATransaction.flush()
        XCTAssertTrue(
            CATransform3DEqualToTransform(
                layers.container.transform,
                FolderDepthBackdropView.sinkTransform(progress: 0.28).transform
            )
        )
        let reversePresented = await waitForPresented(
            progress: 0.28,
            submissions: { submissions },
            failed: { backdrop.bakeFailed }
        )
        XCTAssertTrue(reversePresented)
        let reversed = try await captureWhen(
            window: window,
            width: Int(baseline.width),
            height: Int(baseline.height),
            timeout: .seconds(3)
        ) { frame in
            frame.centralHorizontalSharpness
                > fullyOpen.centralHorizontalSharpness * 1.35
        }
        XCTAssertGreaterThan(
            reversed.centralHorizontalSharpness,
            fullyOpen.centralHorizontalSharpness * 1.35,
            "Reversing the animation must recover sharper stripe edges"
        )

        backdrop.updateProgress(0)
        CATransaction.flush()
        let closedPresented = await waitForPresented(
            progress: 0,
            submissions: { submissions },
            failed: { backdrop.bakeFailed }
        )
        XCTAssertTrue(closedPresented)
        let closed = try await captureWhen(
            window: window,
            width: Int(baseline.width),
            height: Int(baseline.height),
            timeout: .seconds(3)
        ) { frame in
            frame.meanAbsoluteDifference(from: baseline) < 4
        }
        XCTAssertLessThan(
            closed.meanAbsoluteDifference(from: baseline),
            4,
            "Closing the animation must restore the original sharp frame"
        )
        XCTAssertGreaterThan(
            closed.centralHorizontalSharpness,
            reversed.centralHorizontalSharpness * 1.15
        )

        XCTAssertTrue(backdrop.restoreSharpBitmapForParentBlur(progress: 0.58))
        CATransaction.flush()
        XCTAssertTrue(backdrop.isShowingSharpBitmapFallback)
        XCTAssertTrue(backdrop.isReady)
        XCTAssertTrue(backdrop.depthProgress == 0.58)
        XCTAssertFalse(layers.fallback.isHidden)
        XCTAssertNotNil(layers.fallback.contents)
        XCTAssertTrue(layers.metal.isHidden)
        XCTAssertTrue(
            CATransform3DEqualToTransform(
                layers.container.transform,
                FolderDepthBackdropView.sinkTransform(progress: 0.58).transform
            )
        )
        let sharpFallback = try await captureWhen(
            window: window,
            width: Int(baseline.width),
            height: Int(baseline.height),
            timeout: .seconds(3)
        ) { frame in
            frame.centralHorizontalSharpness
                > fullyOpen.centralHorizontalSharpness * 1.5
        }
        XCTAssertGreaterThan(
            sharpFallback.centralHorizontalSharpness,
            fullyOpen.centralHorizontalSharpness * 1.5,
            "The sharp bitmap fallback must not retain the failed MPS blur"
        )

        backdrop.dismiss()
        CATransaction.flush()
        XCTAssertTrue(backdrop.isHidden)
        XCTAssertFalse(backdrop.isReady)
        XCTAssertFalse(backdrop.isBaking)
        XCTAssertFalse(backdrop.bakeFailed)
        XCTAssertFalse(backdrop.isShowingSharpBitmapFallback)
        XCTAssertEqual(backdrop.depthProgress, 0, accuracy: 0.000_001)
        XCTAssertEqual(layers.container.opacity, 0, accuracy: 0.001)
        XCTAssertTrue(CATransform3DIsIdentity(layers.container.transform))
        XCTAssertTrue(layers.fallback.isHidden)
        XCTAssertNil(layers.fallback.contents)
        XCTAssertFalse(layers.metal.isHidden)

        let dismissed = try await captureWhen(
            window: window,
            width: Int(baseline.width),
            height: Int(baseline.height),
            timeout: .seconds(3)
        ) { frame in
            frame.centralHorizontalSharpness < baseline.centralHorizontalSharpness * 0.25
        }
        XCTAssertLessThan(
            dismissed.centralHorizontalSharpness,
            baseline.centralHorizontalSharpness * 0.25,
            "Dismiss must remove the depth surface from the independent window"
        )
    }

    @MainActor
    private struct BackdropLayers {
        let container: CALayer
        let metal: CAMetalLayer
        let fallback: CALayer

        init?(backdrop: FolderDepthBackdropView) {
            guard let layers = allLayers(in: backdrop.layer),
                  let metal = layers.compactMap({ $0 as? CAMetalLayer }).first,
                  let container = metal.superlayer,
                  let fallback = container.sublayers?.first(where: { $0 !== metal }) else {
                return nil
            }
            self.container = container
            self.metal = metal
            self.fallback = fallback
        }
    }

    private static func allLayers(in layer: CALayer?) -> [CALayer]? {
        guard let layer else { return nil }
        return [layer] + (layer.sublayers ?? []).flatMap { allLayers(in: $0) ?? [] }
    }

    private func allLayers(in layer: CALayer?) -> [CALayer]? {
        Self.allLayers(in: layer)
    }

    private func waitForPresented(
        progress: CGFloat,
        submissions: () -> [Submission],
        failed: () -> Bool,
        timeout: Duration = .seconds(8)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if submissions().contains(where: {
                $0.result == .presented && abs($0.progress - progress) < 0.002
            }) {
                return true
            }
            if failed() {
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func captureWhen(
        window: NSWindow,
        width: Int,
        height: Int,
        timeout: Duration,
        predicate: (WindowFrame) -> Bool
    ) async throws -> WindowFrame {
        let windowNumber = CGWindowID(window.windowNumber)
        let deadline = ContinuousClock.now + timeout
        var latestFrame: WindowFrame?
        var latestError: Error?

        while ContinuousClock.now < deadline {
            do {
                let image = try await captureOwnWindow(
                    windowNumber: windowNumber,
                    width: width,
                    height: height
                )
                let frame = try makeWindowFrame(from: image)
                latestFrame = frame
                if predicate(frame) {
                    return frame
                }
            } catch {
                latestError = error
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        if let latestFrame {
            return latestFrame
        }
        if let latestError {
            throw latestError
        }
        throw WindowCaptureError.windowUnavailable(windowNumber)
    }

    private func captureOwnWindow(
        windowNumber: CGWindowID,
        width: Int,
        height: Int
    ) async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        guard let window = content.windows.first(where: { $0.windowID == windowNumber }) else {
            throw WindowCaptureError.windowUnavailable(windowNumber)
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        return try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
    }

    private func makeWindowFrame(from image: CGImage) throws -> WindowFrame {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        pixels.withUnsafeMutableBytes { rawBuffer in
            guard let context = CGContext(
                data: rawBuffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return WindowFrame(width: width, height: height, rgba: pixels)
    }
}
