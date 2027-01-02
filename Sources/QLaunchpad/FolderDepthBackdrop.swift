import AppKit
import CoreImage
import Metal
import MetalPerformanceShaders
import QuartzCore

enum SplitDepthExperiment {
    static let environmentKey = "QL_SPLIT_DEPTH"

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[environmentKey] == "1"
    }

    static func shouldUse(
        isHalfScreen: Bool,
        isQuality: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isHalfScreen && isQuality && isEnabled(environment: environment)
    }
}

enum SplitDepthRoute: Equatable {
    case legacy
    case split
}

enum SplitDepthPhase: Equatable {
    case idle
    case legacy
    case preparing
    case active
    case fallback
}

/// Tracks which half-screen depth route owns the current transition. The old
/// group stays authoritative until the MPS surface is ready, and every async
/// result must still match the current generation.
struct SplitDepthPresentationState: Equatable {
    private(set) var generation: UInt64 = 0
    private(set) var route: SplitDepthRoute = .legacy
    private(set) var phase: SplitDepthPhase = .idle
    private(set) var progress: CGFloat = 0
    private(set) var wantsSplit = false

    @discardableResult
    mutating func begin(splitRequested: Bool) -> UInt64 {
        generation &+= 1
        wantsSplit = splitRequested
        route = .legacy
        phase = splitRequested ? .preparing : .legacy
        progress = 0
        return generation
    }

    mutating func updateProgress(_ progress: CGFloat) {
        self.progress = min(1, max(0, progress))
    }

    @discardableResult
    mutating func backdropReady(generation: UInt64) -> Bool {
        guard generation == self.generation,
              wantsSplit,
              phase == .preparing else {
            return false
        }
        route = .split
        phase = .active
        return true
    }

    @discardableResult
    mutating func fail(generation: UInt64) -> Bool {
        guard generation == self.generation,
              wantsSplit,
              phase == .preparing || phase == .active else {
            return false
        }
        route = .legacy
        phase = .fallback
        return true
    }

    @discardableResult
    mutating func submissionCompleted(
        generation: UInt64,
        result: FolderDepthBlurSubmissionResult
    ) -> Bool {
        guard result == .failed else { return false }
        return fail(generation: generation)
    }

    mutating func reset() {
        generation &+= 1
        route = .legacy
        phase = .idle
        progress = 0
        wantsSplit = false
    }
}

enum FolderDepthBlurSubmissionResult: Equatable, Sendable {
    case presented
    case deferred
    case failed
    case stale
}

enum BackdropBlurMode: Equatable {
    case legacy
    case split
}

enum SplitDepthBlurPolicy {
    static let maximumCachedKernels = 64

    static func sigma(progress: Float, scale: CGFloat) -> Float {
        guard progress.isFinite, scale.isFinite, progress > 0, scale > 0 else {
            return 0
        }
        let raw = Float(ScrollEdgeBlur.maximumRadius)
            * Float(scale)
            * min(progress, 1)
        guard raw.isFinite else { return 0 }
        return normalizedSigma(raw)
    }

    static func normalizedSigma(_ raw: Float) -> Float {
        guard raw.isFinite, raw > 0 else { return 0 }
        guard raw >= 0.5 else { return raw }
        return (raw * 2).rounded() / 2
    }
}

struct SplitDepthBlurKernelKey: Hashable {
    let deviceID: ObjectIdentifier
    let sigmaBits: UInt32

    init(deviceID: ObjectIdentifier, sigma: Float) {
        self.deviceID = deviceID
        self.sigmaBits = sigma.bitPattern
    }
}

struct SplitDepthBlurKernelCache<Value> {
    private var storage: [SplitDepthBlurKernelKey: Value] = [:]
    private var recency: [SplitDepthBlurKernelKey] = []
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }

    mutating func value(forKey key: SplitDepthBlurKernelKey) -> Value? {
        guard let value = storage[key] else { return nil }
        markMostRecentlyUsed(key)
        return value
    }

    mutating func insert(_ value: Value, forKey key: SplitDepthBlurKernelKey) {
        storage[key] = value
        markMostRecentlyUsed(key)
        while storage.count > capacity, let evicted = recency.first {
            recency.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }

    mutating func removeAll(keepingCapacity: Bool = true) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        recency.removeAll(keepingCapacity: keepingCapacity)
    }

    private mutating func markMostRecentlyUsed(_ key: SplitDepthBlurKernelKey) {
        if let index = recency.firstIndex(of: key) {
            recency.remove(at: index)
        }
        recency.append(key)
    }
}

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
    private var pendingBlurMode: BackdropBlurMode?
    private var pendingOnSubmission: (@Sendable (UInt64, FolderDepthBlurSubmissionResult) -> Void)?
    private var blurKernels: [Int: MPSImageGaussianBlur] = [:]
    private var splitBlurKernels = SplitDepthBlurKernelCache<MPSImageGaussianBlur>(
        capacity: SplitDepthBlurPolicy.maximumCachedKernels
    )
    private var activeGeneration: UInt64 = 0

    private struct PrewarmKey: Equatable {
        let deviceID: ObjectIdentifier
        let scale: CGFloat
        let pixelFormat: MTLPixelFormat
        let blurMode: BackdropBlurMode
    }
    private var lastPrewarmKey: PrewarmKey?

    func reset(generation: UInt64) {
        queue.async {
            self.activeGeneration = generation
            self.pendingProgress = nil
            self.pendingBlurMode = nil
            self.pendingOnSubmission = nil
            self.inFlightProgress = nil
            self.isBlurInFlight = false
        }
    }

    func purgeKernels() {
        queue.async {
            self.blurKernels.removeAll(keepingCapacity: true)
            self.splitBlurKernels.removeAll(keepingCapacity: true)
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

    private func splitBlurKernel(device: MTLDevice, sigma: Float) -> MPSImageGaussianBlur {
        let key = SplitDepthBlurKernelKey(
            deviceID: ObjectIdentifier(device),
            sigma: sigma
        )
        if let cached = splitBlurKernels.value(forKey: key) {
            return cached
        }
        let blur = MPSImageGaussianBlur(device: device, sigma: sigma)
        splitBlurKernels.insert(blur, forKey: key)
        return blur
    }

    func prewarmKernels(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        scale: CGFloat,
        pixelFormat: MTLPixelFormat = .rgba16Float,
        blurMode: BackdropBlurMode = .legacy
    ) {
        let key = PrewarmKey(
            deviceID: ObjectIdentifier(device),
            scale: scale,
            pixelFormat: pixelFormat,
            blurMode: blurMode
        )
        queue.async { [weak self] in
            guard let self else { return }
            let hasCachedKernels: Bool
            switch blurMode {
            case .legacy:
                hasCachedKernels = !self.blurKernels.isEmpty
            case .split:
                hasCachedKernels = self.splitBlurKernels.count > 0
            }
            if self.lastPrewarmKey == key && hasCachedKernels {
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
                let blur: MPSImageGaussianBlur
                switch blurMode {
                case .legacy:
                    let sigma = blurRadius * Float(scale) * p
                    blur = self.blurKernel(device: device, sigma: sigma)
                case .split:
                    let sigma = SplitDepthBlurPolicy.sigma(progress: p, scale: scale)
                    blur = self.splitBlurKernel(device: device, sigma: sigma)
                }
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
        blurMode: BackdropBlurMode = .legacy,
        onSubmission: (@Sendable (UInt64, FolderDepthBlurSubmissionResult) -> Void)? = nil
    ) {
        queue.async {
            guard generation == self.activeGeneration else {
                onSubmission?(generation, .stale)
                return
            }
            if self.isBlurInFlight {
                if let inFlight = self.inFlightProgress, abs(inFlight - progress) <= 0.0001 {
                    onSubmission?(generation, .deferred)
                    return
                }
                if let pending = self.pendingProgress, abs(pending - progress) <= 0.0001 {
                    onSubmission?(generation, .deferred)
                    return
                }
                self.pendingProgress = progress
                self.pendingBlurMode = blurMode
                self.pendingOnSubmission = onSubmission
                onSubmission?(generation, .deferred)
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
                blurMode: blurMode,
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
        blurMode: BackdropBlurMode,
        onSubmission: (@Sendable (UInt64, FolderDepthBlurSubmissionResult) -> Void)? = nil
    ) {
        guard generation == self.activeGeneration else {
            onSubmission?(generation, .stale)
            return
        }

        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            isBlurInFlight = false
            inFlightProgress = nil
            pendingProgress = nil
            pendingBlurMode = nil
            pendingOnSubmission = nil
            onSubmission?(generation, .failed)
            return
        }

        let sigma: Float
        switch blurMode {
        case .legacy:
            let blurRadiusPoints: Float = 16.0
            sigma = blurRadiusPoints * Float(scale) * progress
        case .split:
            sigma = SplitDepthBlurPolicy.sigma(progress: progress, scale: scale)
        }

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
            let blur: MPSImageGaussianBlur
            switch blurMode {
            case .legacy:
                blur = blurKernel(device: device, sigma: sigma)
            case .split:
                blur = splitBlurKernel(device: device, sigma: sigma)
            }
            blur.encode(commandBuffer: commandBuffer, sourceTexture: rawTex, destinationTexture: drawable.texture)
        }

        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { [weak self] _ in
            let result: FolderDepthBlurSubmissionResult =
                commandBuffer.status == .completed ? .presented : .failed
            onSubmission?(generation, result)
            guard let self else { return }
            self.queue.async {
                guard generation == self.activeGeneration else { return }
                self.isBlurInFlight = false
                self.inFlightProgress = nil
                if let nextProgress = self.pendingProgress {
                    self.pendingProgress = nil
                    let nextBlurMode = self.pendingBlurMode ?? blurMode
                    self.pendingBlurMode = nil
                    let nextSubmission = self.pendingOnSubmission
                    self.pendingOnSubmission = nil
                    self.isBlurInFlight = true
                    self.inFlightProgress = nextProgress
                    self.executeBlur(
                        progress: nextProgress,
                        generation: generation,
                        scale: scale,
                        rawTex: rawTex,
                        metalLayer: metalLayer,
                        device: device,
                        commandQueue: commandQueue,
                        blurMode: nextBlurMode,
                        onSubmission: nextSubmission
                    )
                } else {
                    self.pendingBlurMode = nil
                    self.pendingOnSubmission = nil
                }
            }
        }
        commandBuffer.commit()
    }
}

@MainActor
enum SplitDepthHierarchy {
    static func install(
        split: Bool,
        surface: NSView,
        depthGroup: FolderDepthGroup,
        folderGroup: FolderGlassHostView,
        backdrop: FolderDepthBackdropView
    ) {
        withoutImplicitAnimations {
            if depthGroup.superview !== surface {
                surface.addSubview(depthGroup)
            }
            if split {
                if folderGroup.superview !== depthGroup {
                    depthGroup.addSubview(folderGroup)
                }
                if backdrop.superview !== surface {
                    surface.addSubview(backdrop, positioned: .below, relativeTo: depthGroup)
                }
            } else {
                if folderGroup.superview !== depthGroup {
                    depthGroup.addSubview(folderGroup)
                }
                if backdrop.superview !== depthGroup {
                    depthGroup.addSubview(backdrop)
                }
            }
        }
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
    private let sharpFallbackLayer = CALayer()
    private let metalLayer = CAMetalLayer()

    private var rawTexture: MTLTexture?
    private weak var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var cachedPixelSize: CGSize = .zero
    private var currentScale: CGFloat = 2.0
    private var verticalOverscan: CGFloat = 0
    private var depthHandledByParent = false
    private var blurMode: BackdropBlurMode = .legacy
    private var revealPolicy = FolderDepthRevealPolicy()
    private var presentationGeneration: UInt64 = 0
    private(set) var depthProgress: CGFloat = 0

    /// The receding root is scaled to 85% and translated 22pt. Allocate
    /// enough source content to cover that exposed region plus the 3σ
    /// Gaussian support, so the old viewport edge never enters the panel.
    static func requiredVerticalOverscan(viewportHeight: CGFloat) -> CGFloat {
        guard viewportHeight.isFinite, viewportHeight > 0 else { return 0 }
        return ceil(((1 - 0.85) * viewportHeight / 2 + 22) / 0.85 + 3 * 16)
    }

    var onReadyChange: (@MainActor (Bool) -> Void)?
    var onSubmissionResult: (
        @MainActor (UInt64, FolderDepthBlurSubmissionResult, CGFloat) -> Void
    )?
    private(set) var isReady = false
    private(set) var isBaking = false
    private(set) var bakeFailed = false
    var usesInternalMPSBlur: Bool { !depthHandledByParent }
    var currentPresentationGeneration: UInt64 { presentationGeneration }

    private let worker = BackdropBlurWorker()
    private var generation: UInt64 = 0
    private var lastScheduledWorkerProgress: Float?

    var currentBakeGeneration: UInt64 { generation }

    private struct BackdropPrewarmKey: Equatable {
        let deviceID: ObjectIdentifier
        let scale: CGFloat
        let pixelFormat: MTLPixelFormat
        let blurMode: BackdropBlurMode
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
        let contentBounds = CGRect(x: 0, y: 0, width: rect.width,
                                   height: rect.height + 2 * verticalOverscan)
        metalLayer.bounds = contentBounds
        sharpFallbackLayer.bounds = contentBounds
        // The enlarged source is centered on the same logical viewport.
        // Its top is -overscan and the sink pivot does not move.
        metalLayer.position = center
        sharpFallbackLayer.position = center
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
            metalLayer.isHidden = false
            sharpFallbackLayer.isHidden = true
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
        sharpFallbackLayer.isOpaque = false
        sharpFallbackLayer.masksToBounds = false
        sharpFallbackLayer.contentsGravity = .resize
        sharpFallbackLayer.isHidden = true

        metalLayer.isOpaque = false
        applyLayerConfiguration()
        metalLayer.framebufferOnly = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
        metalLayer.presentsWithTransaction = false
        metalLayer.masksToBounds = false

        containerLayer.addSublayer(sharpFallbackLayer)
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
    func prewarm(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        boundsSize _: CGSize,
        scale: CGFloat,
        blurMode: BackdropBlurMode = .legacy
    ) {
        let format = targetPixelFormat()
        let key = BackdropPrewarmKey(
            deviceID: ObjectIdentifier(device),
            scale: scale,
            pixelFormat: format,
            blurMode: blurMode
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
            pixelFormat: format,
            blurMode: blurMode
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
        defersReveal: Bool = false,
        submissionToken: UInt64 = 0,
        blurMode: BackdropBlurMode = .legacy,
        renderPass: (MTLCommandBuffer, MTLTexture) -> Void
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.currentScale = scale
        self.verticalOverscan = max(0, verticalOverscan)
        self.depthHandledByParent = depthHandledByParent
        self.blurMode = blurMode
        self.presentationGeneration = submissionToken
        self.depthProgress = min(1, max(0, initialProgress))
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
        if initialProgress >= 1, !defersReveal {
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
            blurMode: blurMode,
            onSubmission: { [weak self] gen, result in
                Task { @MainActor [weak self] in
                    self?.applySubmissionResult(
                        workerGeneration: gen,
                        submissionToken: submissionToken,
                        result: result,
                        progress: initialProgress,
                        keepVisible: keepVisible
                    )
                }
            }
        )
    }

    func applySubmissionResult(
        workerGeneration: UInt64,
        submissionToken: UInt64,
        result: FolderDepthBlurSubmissionResult,
        progress: CGFloat,
        keepVisible: Bool
    ) {
        guard workerGeneration == generation else { return }
        onSubmissionResult?(submissionToken, result, progress)
        // A failure callback can install the parent-blur fallback and advance
        // this generation. Do not continue into local failure cleanup after a
        // newer presentation state has taken ownership of the layers.
        guard workerGeneration == generation else { return }

        switch result {
        case .presented:
            isBaking = false
            isReady = true
            bakeFailed = false
            withoutImplicitAnimations {
                sharpFallbackLayer.isHidden = true
                sharpFallbackLayer.contents = nil
                metalLayer.isHidden = false
                isHidden = false
                containerLayer.opacity = revealPolicy.contentOpacity(
                    isReady: true,
                    isHidden: false
                )
            }
            onReadyChange?(true)
        case .failed:
            if keepVisible {
                // Keep the previous presented depth surface rather than
                // blanking the open folder background on a failed rebake.
                isBaking = false
                bakeFailed = true
                onReadyChange?(false)
            } else {
                failBake()
            }
        case .deferred, .stale:
            break
        }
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
        let clampedProgress = min(1, max(0, progress))
        depthProgress = clampedProgress
        guard isReady || isBaking else { return }

        revealPolicy.reveal()
        let local = clampedProgress
        let token = presentationGeneration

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
                commandQueue: commandQueue,
                blurMode: blurMode,
                onSubmission: { [weak self] gen, result in
                    Task { @MainActor [weak self] in
                        guard let self, gen == self.generation else { return }
                        self.onSubmissionResult?(token, result, local)
                    }
                }
            )
        }

        let sink = Self.sinkTransform(progress: progress)
        let transformChanged = !CATransform3DEqualToTransform(containerLayer.transform, sink.transform)
        let opacityChanged = containerLayer.opacity != 1.0
        if transformChanged || opacityChanged {
            withoutImplicitAnimations {
                if transformChanged {
                    containerLayer.transform = sink.transform
                }
                if opacityChanged {
                    containerLayer.opacity = 1.0
                }
            }
        }
    }

    var isShowingSharpBitmapFallback: Bool {
        isReady && !sharpFallbackLayer.isHidden && sharpFallbackLayer.contents != nil
    }

    private func makeSharpBitmap() -> CGImage? {
        guard let rawTexture,
              let commandQueue,
              let colorSpace = targetColorSpace() else {
            return nil
        }
        let options: [CIImageOption: Any] = [
            .colorSpace: colorSpace
        ]
        guard let input = CIImage(mtlTexture: rawTexture, options: options) else {
            return nil
        }
        let oriented = input.oriented(.downMirrored)
        let context = CIContext(mtlCommandQueue: commandQueue, options: [
            .cacheIntermediates: false,
            .workingColorSpace: colorSpace
        ])
        let format: CIFormat = rawTexture.pixelFormat == .rgba16Float ? .RGBAh : .RGBA8
        return context.createCGImage(
            oriented,
            from: oriented.extent,
            format: format,
            colorSpace: colorSpace
        )
    }

    /// Restores the already-rendered sharp root bitmap when MPS blur fails.
    /// The containing old group then applies its CI blur at the live progress,
    /// so the fallback cannot stack MPS and CI on the same pixels.
    @discardableResult
    func restoreSharpBitmapForParentBlur(progress: CGFloat) -> Bool {
        generation &+= 1
        worker.reset(generation: generation)
        depthHandledByParent = true
        lastScheduledWorkerProgress = nil
        isBaking = false

        guard let sharpImage = makeSharpBitmap() else {
            revealPolicy.hide()
            withoutImplicitAnimations {
                isReady = false
                isHidden = true
                metalLayer.isHidden = true
                sharpFallbackLayer.isHidden = true
                sharpFallbackLayer.contents = nil
                containerLayer.opacity = 0
            }
            bakeFailed = true
            return false
        }

        revealPolicy.reveal()
        bakeFailed = true
        let local = min(max(progress, 0), 1)
        depthProgress = local
        let sink = Self.sinkTransform(progress: local)
        withoutImplicitAnimations {
            sharpFallbackLayer.contents = sharpImage
            sharpFallbackLayer.contentsScale = currentScale
            sharpFallbackLayer.isHidden = false
            metalLayer.isHidden = true
            isReady = true
            isHidden = false
            containerLayer.transform = sink.transform
            containerLayer.opacity = 1
        }
        return true
    }

    /// Synchronously hides the backdrop layers in the current transaction.
    func hideVisuals() {
        revealPolicy.hide()
        withoutImplicitAnimations {
            isHidden = true
            containerLayer.transform = CATransform3DIdentity
            containerLayer.opacity = 0
            sharpFallbackLayer.isHidden = true
            sharpFallbackLayer.contents = nil
            metalLayer.isHidden = false
        }
    }

    private func releaseSurfaces() {
        cachedPixelSize = .zero
        rawTexture = nil
        lastScheduledWorkerProgress = nil
        depthHandledByParent = false
        depthProgress = 0
        verticalOverscan = 0
        withoutImplicitAnimations {
            metalLayer.drawableSize = CGSize(width: 1, height: 1)
            sharpFallbackLayer.contents = nil
            sharpFallbackLayer.isHidden = true
            metalLayer.isHidden = false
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
