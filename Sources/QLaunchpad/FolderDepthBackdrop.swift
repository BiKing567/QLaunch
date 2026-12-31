import AppKit
import Metal
import MetalPerformanceShaders
import QuartzCore

struct UnifiedBackdropBlur: Sendable {
    let startY: CGFloat
    let endY: CGFloat
    let rootIntensity: CGFloat
    let maximumRadius: CGFloat

    func intensityRange(progress: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        let p = min(max(progress, 0), 1)
        return (p + (1 - p) * min(max(rootIntensity, 0), 1), p)
    }
}

/// The depth surface is baked off-main and must not become visible until the
/// owning transition has a frame ready to present with it. `updateProgress`
/// marks the surface revealed; hide/dismiss clear that state so a later bake
/// cannot expose a stale drawable.
struct FolderDepthRevealPolicy: Equatable {
    private(set) var isRevealed = false

    mutating func reveal() {
        isRevealed = true
    }

    mutating func hide() {
        isRevealed = false
    }

    func contentOpacity(isReady: Bool, isHidden: Bool) -> Float {
        guard isReady, !isHidden, isRevealed else { return 0 }
        return 1
    }
}

/// Dedicated worker that executes Gaussian blur and CAMetalLayer presentation
/// on a private serial queue so drawable waits never block the main thread.
private final class BackdropBlurWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.biking567.qlaunch.backdrop-blur", qos: .userInteractive)
    private var isBlurInFlight = false
    private var inFlightProgress: Float?
    private var pendingProgress: Float?
    private var blurKernels: [Int: MPSImageGaussianBlur] = [:]
    private var activeGeneration: UInt64 = 0

    private struct PrewarmKey: Equatable {
        let deviceID: ObjectIdentifier
        let scale: CGFloat
        let pixelFormat: MTLPixelFormat
    }
    private var lastPrewarmKey: PrewarmKey?

    func reset(generation: UInt64) {
        queue.async {
            self.activeGeneration = generation
            self.pendingProgress = nil
            self.inFlightProgress = nil
            self.isBlurInFlight = false
        }
    }

    func purgeKernels() {
        queue.async {
            self.blurKernels.removeAll(keepingCapacity: true)
            self.lastPrewarmKey = nil
        }
    }

    private func blurKernel(device: MTLDevice, sigma: Float) -> MPSImageGaussianBlur {
        let key = Int((sigma * 10).rounded())
        if let cached = blurKernels[key] {
            return cached
        }
        let blur = MPSImageGaussianBlur(device: device, sigma: sigma)
        blurKernels[key] = blur
        return blur
    }

    func prewarmKernels(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        scale: CGFloat,
        pixelFormat: MTLPixelFormat = .rgba16Float
    ) {
        let key = PrewarmKey(
            deviceID: ObjectIdentifier(device),
            scale: scale,
            pixelFormat: pixelFormat
        )
        queue.async { [weak self] in
            guard let self else { return }
            if self.lastPrewarmKey == key && !self.blurKernels.isEmpty {
                return
            }
            self.lastPrewarmKey = key

            let blurRadius: Float = 16.0
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: 16,
                height: 16,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite]
            let dummySrc = device.makeTexture(descriptor: desc)
            let dummyDst = device.makeTexture(descriptor: desc)
            let cb = commandQueue?.makeCommandBuffer()

            for step in 1...10 {
                let p = Float(step) / 10.0
                let sigma = blurRadius * Float(scale) * p
                let blur = self.blurKernel(device: device, sigma: sigma)
                if let dummySrc, let dummyDst, let cb {
                    blur.encode(commandBuffer: cb, sourceTexture: dummySrc, destinationTexture: dummyDst)
                }
            }
            cb?.commit()
        }
    }

    func schedule(
        progress: Float,
        generation: UInt64,
        scale: CGFloat,
        rawTex: MTLTexture,
        metalLayer: CAMetalLayer,
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        onSubmission: (@Sendable (UInt64, Bool) -> Void)? = nil
    ) {
        queue.async {
            guard generation == self.activeGeneration else {
                onSubmission?(generation, false)
                return
            }
            if self.isBlurInFlight {
                if let inFlight = self.inFlightProgress, abs(inFlight - progress) <= 0.0001 {
                    onSubmission?(generation, false)
                    return
                }
                if let pending = self.pendingProgress, abs(pending - progress) <= 0.0001 {
                    onSubmission?(generation, false)
                    return
                }
                self.pendingProgress = progress
                onSubmission?(generation, false)
                return
            }
            self.isBlurInFlight = true
            self.inFlightProgress = progress
            self.executeBlur(
                progress: progress,
                generation: generation,
                scale: scale,
                rawTex: rawTex,
                metalLayer: metalLayer,
                device: device,
                commandQueue: commandQueue,
                onSubmission: onSubmission
            )
        }
    }

    private func executeBlur(
        progress: Float,
        generation: UInt64,
        scale: CGFloat,
        rawTex: MTLTexture,
        metalLayer: CAMetalLayer,
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        onSubmission: (@Sendable (UInt64, Bool) -> Void)? = nil
    ) {
        guard generation == self.activeGeneration else {
            onSubmission?(generation, false)
            return
        }

        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            isBlurInFlight = false
            inFlightProgress = nil
            pendingProgress = nil
            onSubmission?(generation, false)
            return
        }

        let blurRadiusPoints: Float = 16.0
        let sigma = blurRadiusPoints * Float(scale) * progress

        if sigma < 0.2 {
            if let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(
                    from: rawTex,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: rawTex.width, height: rawTex.height, depth: 1),
                    to: drawable.texture,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
            }
        } else {
            let blur = blurKernel(device: device, sigma: sigma)
            blur.encode(commandBuffer: commandBuffer, sourceTexture: rawTex, destinationTexture: drawable.texture)
        }

        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { [weak self] _ in
            onSubmission?(generation, true)
            guard let self else { return }
            self.queue.async {
                guard generation == self.activeGeneration else { return }
                self.isBlurInFlight = false
                self.inFlightProgress = nil
                if let nextProgress = self.pendingProgress {
                    self.pendingProgress = nil
                    self.isBlurInFlight = true
                    self.inFlightProgress = nextProgress
                    self.executeBlur(
                        progress: nextProgress,
                        generation: generation,
                        scale: scale,
                        rawTex: rawTex,
                        metalLayer: metalLayer,
                        device: device,
                        commandQueue: commandQueue
                    )
                }
            }
        }
        commandBuffer.commit()
    }
}

/// Dedicated backdrop view that manages the receding and blurred root icons during folder expansion.
///
/// Hierarchy (bottom to top):
/// 1. DesktopBackgroundView (wallpaper - crisp, untouched)
/// 2. FolderDepthBackdropView (sinking, blurred root icons, folders and labels)
/// 3. FullScreenDimView (uniform dim wash across wallpaper and backdrop icons)
/// 4. FolderGlassHostView (foreground native Liquid Glass card)
/// 5. LaunchpadMetalView (folder internal icons & title in razor-sharp focus)
/// 6. Overlay chrome (search bar, page indicators)
@MainActor
final class FolderDepthBackdropView: NSView {
    private let containerLayer = CALayer()
    private let metalLayer = CAMetalLayer()

    private var rawTexture: MTLTexture?
    private weak var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var cachedPixelSize: CGSize = .zero
    private var currentScale: CGFloat = 2.0
    private var verticalOverscan: CGFloat = 0
    private var depthHandledByParent = false
    private var revealPolicy = FolderDepthRevealPolicy()

    /// The receding root is scaled to 85% and translated 22pt. Allocate
    /// enough source content to cover that exposed region plus the 3σ
    /// Gaussian support, so the old viewport edge never enters the panel.
    static func requiredVerticalOverscan(viewportHeight: CGFloat) -> CGFloat {
        guard viewportHeight.isFinite, viewportHeight > 0 else { return 0 }
        return ceil(((1 - 0.85) * viewportHeight / 2 + 22) / 0.85 + 3 * 16)
    }

    var onReadyChange: (@MainActor (Bool) -> Void)?
    private(set) var isReady = false
    private(set) var isBaking = false
    private(set) var bakeFailed = false

    private let worker = BackdropBlurWorker()
    private var generation: UInt64 = 0
    private var lastScheduledWorkerProgress: Float?

    private struct BackdropPrewarmKey: Equatable {
        let deviceID: ObjectIdentifier
        let scale: CGFloat
        let pixelFormat: MTLPixelFormat
    }
    private var lastPrewarmKey: BackdropPrewarmKey?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func currentQualityUsesUnorm8() -> Bool {
        let raw = UserDefaults.standard.string(forKey: "iconRenderQuality")
        return raw != "quality"
    }

    private func targetPixelFormat() -> MTLPixelFormat {
        currentQualityUsesUnorm8() ? .bgra8Unorm : .rgba16Float
    }

    private func targetColorSpace() -> CGColorSpace? {
        CGColorSpace(
            name: currentQualityUsesUnorm8()
                ? CGColorSpace.displayP3
                : CGColorSpace.extendedLinearDisplayP3
        )
    }

    private func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func layoutLayers(in rect: CGRect) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        containerLayer.bounds = rect
        containerLayer.position = center
        metalLayer.bounds = CGRect(x: 0, y: 0, width: rect.width,
                                   height: rect.height + 2 * verticalOverscan)
        // The enlarged source is centered on the same logical viewport.
        // Its top is -overscan and the sink pivot does not move.
        metalLayer.position = center
    }

    private func pixelDimensions(for boundsSize: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        (
            max(1, Int((boundsSize.width * scale).rounded())),
            max(1, Int((boundsSize.height * scale).rounded()))
        )
    }

    private func failBake() {
        revealPolicy.hide()
        lastScheduledWorkerProgress = nil
        withoutImplicitAnimations {
            isReady = false
            isHidden = true
            containerLayer.opacity = 0
        }
        isBaking = false
        bakeFailed = true
        onReadyChange?(false)
    }

    private func applyLayerConfiguration() {
        let format = targetPixelFormat()
        if metalLayer.pixelFormat != format {
            metalLayer.pixelFormat = format
        }
        metalLayer.colorspace = targetColorSpace()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        containerLayer.masksToBounds = false
        containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        metalLayer.isOpaque = false
        applyLayerConfiguration()
        metalLayer.framebufferOnly = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
        metalLayer.presentsWithTransaction = false
        metalLayer.masksToBounds = false

        containerLayer.addSublayer(metalLayer)
        layer?.addSublayer(containerLayer)

        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        withoutImplicitAnimations {
            applyLayerConfiguration()
            let savedTransform = containerLayer.transform
            containerLayer.transform = CATransform3DIdentity
            layoutLayers(in: bounds)
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            currentScale = scale
            if !isHidden && (isReady || isBaking), let rawTexture {
                // Keep the MPS source and destination dimensions matched even
                // if the window is resizing before its new backdrop is baked.
                metalLayer.drawableSize = CGSize(width: rawTexture.width, height: rawTexture.height)
            }
            containerLayer.transform = savedTransform
        }
    }

    /// Allocates or reuses the texture matching the exact Retina framebuffer dimensions and pixel format.
    private func ensureTexture(
        device: MTLDevice,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> MTLTexture? {
        let format = targetPixelFormat()
        let size = CGSize(width: pixelWidth, height: pixelHeight)
        if cachedPixelSize == size, let raw = rawTexture, raw.pixelFormat == format {
            return raw
        }

        cachedPixelSize = size
        rawTexture = nil

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private

        guard let tex = device.makeTexture(descriptor: desc) else {
            return nil
        }

        rawTexture = tex
        return tex
    }

    /// Prewarms Gaussian blur shaders ahead of time without pre-allocating full-screen surfaces.
    func prewarm(device: MTLDevice, commandQueue: MTLCommandQueue, boundsSize _: CGSize, scale: CGFloat) {
        let format = targetPixelFormat()
        let key = BackdropPrewarmKey(
            deviceID: ObjectIdentifier(device),
            scale: scale,
            pixelFormat: format
        )
        if lastPrewarmKey == key {
            return
        }
        lastPrewarmKey = key

        self.device = device
        self.commandQueue = commandQueue
        self.currentScale = scale
        applyLayerConfiguration()
        metalLayer.device = device
        worker.prewarmKernels(
            device: device,
            commandQueue: commandQueue,
            scale: scale,
            pixelFormat: format
        )
    }

    /// Bakes the sharp root grid once into the offscreen texture.
    func bake(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        boundsSize: CGSize,
        scale: CGFloat,
        initialProgress: CGFloat = 0.0,
        verticalOverscan: CGFloat = 0,
        depthHandledByParent: Bool = false,
        renderPass: (MTLCommandBuffer, MTLTexture) -> Void
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.currentScale = scale
        self.verticalOverscan = max(0, verticalOverscan)
        self.depthHandledByParent = depthHandledByParent
        applyLayerConfiguration()
        generation &+= 1
        let currentGen = generation
        lastScheduledWorkerProgress = nil
        worker.reset(generation: currentGen)

        let paddedSize = CGSize(width: boundsSize.width, height: boundsSize.height + 2 * self.verticalOverscan)
        let (pixelWidth, pixelHeight) = pixelDimensions(for: paddedSize, scale: scale)

        guard let rawTex = ensureTexture(
            device: device,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        ) else {
            failBake()
            return
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            failBake()
            return
        }

        // Render the root grid (excluding the opening folder) into rawTex
        renderPass(commandBuffer, rawTex)
        commandBuffer.commit()

        metalLayer.device = device
        metalLayer.drawableSize = CGSize(width: pixelWidth, height: pixelHeight)

        // A rebake while the folder is already open keeps the previous depth
        // surface visible until the replacement is ready. A fresh bake stays
        // hidden until updateProgress reveals it in the presenting transaction.
        let keepVisible = isReady && !isHidden && revealPolicy.isRevealed
        let targetBounds = CGRect(origin: .zero, size: boundsSize)
        withoutImplicitAnimations {
            let savedTransform = containerLayer.transform
            if !keepVisible {
                containerLayer.transform = CATransform3DIdentity
            }
            layoutLayers(in: targetBounds)
            if keepVisible {
                containerLayer.transform = savedTransform
            } else {
                isHidden = true
                containerLayer.opacity = 0
            }
        }

        if !keepVisible {
            revealPolicy.hide()
            isReady = false
        }
        // Already-open / non-animated backgrounds are baked at their final
        // progress and must become visible as soon as the bake completes even
        // if no transition tick calls updateProgress.
        if initialProgress >= 1 {
            revealPolicy.reveal()
        }
        isBaking = true
        bakeFailed = false

        let clampedInitProgress = depthHandledByParent
            ? 0
            : Float(min(max(initialProgress, 0), 1))
        lastScheduledWorkerProgress = clampedInitProgress
        worker.schedule(
            progress: clampedInitProgress,
            generation: currentGen,
            scale: scale,
            rawTex: rawTex,
            metalLayer: metalLayer,
            device: device,
            commandQueue: commandQueue,
            onSubmission: { [weak self] gen, success in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard gen == self.generation else { return }
                    if success {
                        self.isBaking = false
                        self.isReady = true
                        self.bakeFailed = false
                        self.withoutImplicitAnimations {
                            self.isHidden = false
                            self.containerLayer.opacity = self.revealPolicy.contentOpacity(
                                isReady: true,
                                isHidden: false
                            )
                        }
                        self.onReadyChange?(true)
                    } else if keepVisible {
                        // Keep the previous presented depth surface rather than
                        // blanking the open folder background on a failed rebake.
                        self.isBaking = false
                        self.bakeFailed = true
                        self.onReadyChange?(false)
                    } else {
                        self.failBake()
                    }
                }
            }
        )
    }

    /// Canonical sink transform calculation shared across backdrop and background folder views.
    static func sinkTransform(progress: CGFloat) -> (scale: CGFloat, offsetY: CGFloat, transform: CATransform3D) {
        let local = min(max(progress, 0), 1)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scale = reduceMotion ? 1.0 : (1.0 - 0.15 * local)
        let offsetY = reduceMotion ? 0.0 : (22.0 * local)
        let transform = CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1.0),
            CATransform3DMakeTranslation(0, offsetY, 0)
        )
        return (scale, offsetY, transform)
    }

    /// Updates the depth backdrop animation progress (0 = fully closed/resting root, 1 = fully open folder).
    func updateProgress(_ progress: CGFloat) {
        guard isReady || isBaking else { return }

        revealPolicy.reveal()
        let local = min(max(progress, 0), 1)

        let targetProgress = Float(local)
        if !depthHandledByParent,
           let rawTex = rawTexture, let device, let commandQueue,
           lastScheduledWorkerProgress.map({ abs($0 - targetProgress) > 0.0001 }) ?? true {
            lastScheduledWorkerProgress = targetProgress
            worker.schedule(
                progress: targetProgress,
                generation: generation,
                scale: currentScale,
                rawTex: rawTex,
                metalLayer: metalLayer,
                device: device,
                commandQueue: commandQueue
            )
        }

        let sink = Self.sinkTransform(progress: progress)
        withoutImplicitAnimations {
            containerLayer.transform = sink.transform
            containerLayer.opacity = 1.0
        }
    }

    /// Synchronously hides the backdrop layers in the current transaction.
    func hideVisuals() {
        revealPolicy.hide()
        withoutImplicitAnimations {
            isHidden = true
            containerLayer.transform = CATransform3DIdentity
            containerLayer.opacity = 0
        }
    }

    private func releaseSurfaces() {
        cachedPixelSize = .zero
        rawTexture = nil
        lastScheduledWorkerProgress = nil
        depthHandledByParent = false
        verticalOverscan = 0
        withoutImplicitAnimations {
            metalLayer.drawableSize = CGSize(width: 1, height: 1)
        }
    }

    /// Dismisses the backdrop when the folder is fully closed.
    func dismiss() {
        generation &+= 1
        worker.reset(generation: generation)
        hideVisuals()
        releaseSurfaces()
        isReady = false
        isBaking = false
        bakeFailed = false
        onReadyChange?(false)
    }

    /// Releases cached textures on memory pressure or when quality changes.
    func purgeTextures() {
        generation &+= 1
        worker.reset(generation: generation)
        worker.purgeKernels()
        lastPrewarmKey = nil
        hideVisuals()
        releaseSurfaces()
        isReady = false
        isBaking = false
        bakeFailed = false
        onReadyChange?(false)
    }
}
