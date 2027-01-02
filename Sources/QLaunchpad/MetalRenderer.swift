import AppKit
import Metal
import MetalKit
import CoreImage
import QuartzCore
import QLaunchpadCore
import simd
import UniformTypeIdentifiers

extension AppLabelSize {
    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let size = Self(rawValue: rawValue) else {
            return .medium
        }
        return size
    }
}

// MARK: - GPU instance layout (four float4/uint4 slots, 64-byte stride)

/// One quad. Keeping every field at 16-byte alignment makes the Swift and Metal
/// layouts identical and also lets individual sprites be addressed safely by a
/// byte offset in a frame-local buffer.
struct SpriteInstance {
    /// xy = center (top-left view pts), zw = size (pts)
    var centerSize: SIMD4<Float>
    /// xy = atlas UV origin (top-left), zw = atlas UV size
    var uvRect: SIMD4<Float>
    /// x = kind (0 focus plate, 1 icon, 2 pressed icon, 3 text), y = alpha,
    /// z = 1 snap text origin + size to framebuffer pixels, w = rotation radians
    var kindAlpha: SIMD4<Float>
    /// x = primary texture array slice, y = crossfade target texture array slice
    var textureSlices: SIMD4<UInt32> = .zero

    static func focus(center: CGPoint, size: CGFloat, alpha: Float) -> SpriteInstance {
        SpriteInstance(
            centerSize: SIMD4(Float(center.x), Float(center.y), Float(size), Float(size)),
            uvRect: SIMD4(0, 0, 1, 1),
            kindAlpha: SIMD4(0, alpha, 0, 0),
            textureSlices: .zero
        )
    }

    static func icon(
        center: CGPoint,
        size: CGFloat,
        uv: SIMD4<Float>,
        alpha: Float,
        pressed: Bool,
        rotation: CGFloat = 0,
        slice: UInt32 = 0,
        nextSlice: UInt32 = 0
    ) -> SpriteInstance {
        SpriteInstance(
            centerSize: SIMD4(Float(center.x), Float(center.y), Float(size), Float(size)),
            uvRect: uv,
            kindAlpha: SIMD4(pressed ? 2 : 1, alpha, 0, Float(rotation)),
            textureSlices: SIMD4(slice, nextSlice, 0, 0)
        )
    }

    static func label(
        center: CGPoint,
        size: CGSize,
        uv: SIMD4<Float>,
        alpha: Float,
        snapToPixels: Bool
    ) -> SpriteInstance {
        SpriteInstance(
            centerSize: SIMD4(Float(center.x), Float(center.y), Float(size.width), Float(size.height)),
            uvRect: uv,
            kindAlpha: SIMD4(3, alpha, snapToPixels ? 1 : 0, 0),
            textureSlices: .zero
        )
    }

}

struct FrameUniforms {
    var viewport: SIMD2<Float>
    /// Framebuffer pixels. Text snap uses `drawable / viewport`.
    var drawable: SIMD2<Float>
    /// x: icon filter mode (1 = quality binomial, 0 = performance).
    var mode: SIMD2<Float> = .zero
}

struct TextBatch {
    let sheet: Int
    let range: Range<Int>
}

/// Reject stale native folder snapshots after a newer GPU frame or an
/// immediate update (folder morph, layout change, or panel dismissal).
struct FolderPlateFrameGate {
    private var issued: UInt64 = 0
    private var applied: UInt64 = 0

    mutating func issue() -> UInt64 {
        issued &+= 1
        return issued
    }

    mutating func invalidate() {
        applied = issue()
    }

    mutating func accept(_ frame: UInt64) -> Bool {
        guard frame > applied, frame <= issued else { return false }
        applied = frame
        return true
    }
}

/// Presentation timing rules for the half-screen root grid. Native glass
/// plates and the Metal drawable must be committed together whenever the root
/// contains folders or is switching away from the cached shared document.
enum HalfScreenRootPresentationPolicy {
    static func requiresSynchronizedPresentation(
        hasFolder: Bool,
        isResizing: Bool,
        handoffPending: Bool
    ) -> Bool {
        hasFolder || isResizing || handoffPending
    }

    static func allowsSharedRootScheduling(isResizing: Bool) -> Bool {
        !isResizing
    }
}

/// Commits one half-screen resize step in the event that produced it. A
/// paused/event-driven MTKView only schedules its delegate draw for a later
/// run-loop pass (`needsDisplay` + `displayIfNeeded` does not flush it), while
/// the layer bounds already stretch the previous Metal drawable. Keeping the
/// native folder plates on that deferred timeline made them trail the stretched
/// Metal icons. Calling `draw()` invokes the renderer synchronously so the
/// folder plate frames and the new drawable share the same Core Animation
/// transaction.
@MainActor
enum HalfScreenResizeFrameCommit {
    static func apply(
        panelFrame: CGRect,
        host: LaunchpadHostView,
        window: NSWindow,
        container: NSView,
        metalView: MTKView
    ) {
        host.panelSize = panelFrame.size
        window.setFrame(HalfScreenPanelMetrics.windowFrame(for: panelFrame), display: false)
        // Compensate for any WindowServer frame quantization so the visible
        // panel's center stays exactly on the target screen center.
        let actualOrigin = window.frame.origin
        host.panelCenterInHost = CGPoint(
            x: panelFrame.midX - actualOrigin.x,
            y: panelFrame.midY - actualOrigin.y
        )
        host.layoutSubtreeIfNeeded()
        render(container: container, metalView: metalView)
        window.displayIfNeeded()
    }

    static func render(container: NSView, metalView: MTKView) {
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        metalView.draw()
    }
}

/// Bounded document cache: keep the existing renderer outside this limit.
enum SharedRootDocumentBudget {
    static func permits(widthPixels: Int, heightPixels: Int, documentHeight: CGFloat,
                        viewportHeight: CGFloat, bytesPerPixel: Int) -> Bool {
        guard widthPixels > 0, heightPixels > 0, widthPixels <= 16384, heightPixels <= 16384,
              documentHeight.isFinite, viewportHeight.isFinite, viewportHeight > 0,
              documentHeight >= viewportHeight, documentHeight <= viewportHeight * 3,
              bytesPerPixel == 4 || bytesPerPixel == 8 else { return false }
        return widthPixels * heightPixels * bytesPerPixel <= 64 * 1024 * 1024
    }
}

struct AppListSignature: Equatable, Sendable {
    let ids: [String]

    init(apps: [AppInfo]) {
        ids = apps.map(\.id)
    }

    init(items: [LaunchpadItem]) {
        ids = items.map(\.id)
    }

    func matches(_ apps: [AppInfo]) -> Bool {
        guard ids.count == apps.count else { return false }
        return zip(ids, apps).allSatisfy { $0 == $1.id }
    }

    func matches(_ items: [LaunchpadItem]) -> Bool {
        guard ids.count == items.count else { return false }
        return zip(ids, items).allSatisfy { $0 == $1.id }
    }
}

/// Stable identity of the bundle data used to build icon resources. App IDs can
/// remain unchanged when a rescan resolves the primary copy to a different path.
struct AppResourceSignature: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let id: String
        let sourcePath: String
    }

    let entries: [Entry]

    init(apps: [AppInfo]) {
        entries = apps.map {
            Entry(id: $0.id, sourcePath: $0.resourceSourcePath)
        }
    }

    func matches(_ apps: [AppInfo]) -> Bool {
        guard entries.count == apps.count else { return false }
        return zip(entries, apps).allSatisfy { entry, app in
            entry.id == app.id
                && entry.sourcePath == app.resourceSourcePath
        }
    }
}

struct TextAtlasSignature: Equatable, Sendable {
    let apps: AppListSignature
    let displayNames: [String]
    let scale: CGFloat
    let options: TextAtlas.Options

    init(apps: [AppInfo], scale: CGFloat, options: TextAtlas.Options) {
        self.apps = AppListSignature(apps: apps)
        self.displayNames = apps.map { $0.name.isEmpty ? $0.bundleIdentifier : $0.name }
        self.scale = scale
        self.options = options
    }

    func matches(_ displayedApps: [AppInfo], scale: CGFloat, options: TextAtlas.Options) -> Bool {
        self.scale == scale && self.options == options && apps.matches(displayedApps)
            && zip(displayNames, displayedApps).allSatisfy { entry in
                entry.0 == (entry.1.name.isEmpty ? entry.1.bundleIdentifier : entry.1.name)
            }
    }
}

/// Identity of the icon GPU cache window (catalog + visible list + page + quality).
struct IconPrewarmSignature: Equatable, Sendable {
    let catalog: AppResourceSignature
    /// Folder membership affects flattened folder textures independently of
    /// the application catalog or the list that happened to be visible when
    /// the prewarm job was scheduled.
    let folders: [AppFolder]
    /// Root / folder / search list currently shown (search changes this without
    /// changing the full catalog).
    let display: AppListSignature
    let page: Int
    let quality: String
    /// Capacity changes alter the low-memory page window even at the same pixel size.
    let layout: String
    /// Point-size changes can invalidate every texture without changing quality.
    let pixelSize: Int
    /// Global custom icon changes (including reset-all) alter baked pixels even
    /// when catalog/appearance/layout stay the same.
    let customIconGlobalRevision: UInt64
}

/// Reusable GPU storage for one in-flight frame. A slot is not written again
/// until Metal completes the command buffer that references it.
final class FrameResources {
    let availability = DispatchSemaphore(value: 1)
    var iconBuffer: MTLBuffer?
    var iconCapacity = 0
    var textBuffer: MTLBuffer?
    var textCapacity = 0
}

/// AppKit overlay for selection affordances. It ignores hits so Metal keeps
/// ownership of every mouse gesture.
final class SelectionOverlayView: NSView {
    var marqueeRect: CGRect? { didSet { needsDisplay = true } }
    var badge: (center: CGPoint, count: Int, progress: CGFloat)? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let rect = marqueeRect {
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
            path.fill()
            path.lineWidth = 1.5
            NSColor.controlAccentColor.setStroke()
            path.stroke()
        }
        if let badge {
            let radius = 23 * max(0.01, badge.progress)
            let rect = CGRect(x: badge.center.x - radius, y: badge.center.y - radius,
                              width: radius * 2, height: radius * 2)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: rect).fill()
            let title = String(badge.count) as NSString
            let font = NSFont.boldSystemFont(ofSize: 22 * badge.progress)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
            let size = title.size(withAttributes: attributes)
            title.draw(at: CGPoint(x: badge.center.x - size.width / 2,
                                   y: badge.center.y - size.height / 2), withAttributes: attributes)
        }
    }
}

// MARK: - Launchpad Metal view

@MainActor
protocol LaunchpadFolderCoordinating: AnyObject {
    var isHalfScreenResizing: Bool { get }
    func installSharedRootDocument(_ image: CGImage, plates: [FolderPlateModel], height: CGFloat)
    func sharedRootDocumentReady() -> Bool
    func setSharedRootDocumentVisible(_ visible: Bool)
    func updateSharedRootDocumentOffset(_ offset: Double)
    func discardSharedRootDocument()
    func updateFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float) -> Set<String>
    func updateScrolledFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float, pageOffset: Double)
    func updateFolderTitleTransition(_ state: FolderTitleTransitionState?)
    func bakeFolderTransitionBackdrop(
        folderID: String,
        generation: UInt64,
        rootItems: [LaunchpadItem],
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool
    )
    func updateFolderTransitionProgress(_ progress: CGFloat)
    var hasMotionComposite: Bool { get }
    @discardableResult
    func beginFolderMotionComposite(excluding folderID: String) -> Bool
    func endFolderMotionComposite()
    func folderTransitionWillSettle(generation: UInt64)
    func folderTransitionDidEnd(generation: UInt64)
    func dismissFolderDepthBackdrop()
    var isDepthBackdropActive: Bool { get }
    var isDepthBackdropBaking: Bool { get }
    var isDepthBackdropFailed: Bool { get }
    func areClosingFolderPreviewsReady(for folderID: String) -> Bool
    func lookupFolderPreviewImages(for folderID: String) -> [String: CGImage]
    func lookupForegroundFolderPreviewImages(for folderID: String) -> [String: CGImage]
}

@MainActor
final class LaunchpadMetalView: MTKView, MTKViewDelegate {
    let folderDrawableProvider = FolderDrawableProvider()
    private let presentationTimeTrace = MetalPresentationTimeTrace.fromEnvironment()
    var hasDrawnFolderFrame = false
    let store: AppStore
    lazy var appRenameEditor = AppRenameEditor(store: store)
    lazy var appNoteEditor = AppNoteEditor(store: store)
    lazy var appUninstallCoordinator: AppUninstallCoordinator = {
        let coordinator = AppUninstallCoordinator(store: store)
        coordinator.onExecutionStateChanged = { [weak self] executing in
            self?.onUninstallExecutionChanged?(executing)
        }
        return coordinator
    }()
    let commandQueue: MTLCommandQueue
    private lazy var scrollBlurContext = CIContext(mtlCommandQueue: commandQueue, options: [
        .cacheIntermediates: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    ])
    private var scrollBlurBand: MTLTexture?

    /// Apply Apple's variable-radius blur to the upper band only. The unfiltered
    /// part of the drawable stays in its original Metal pixel format and color space.
    private func renderScrollBlur(on texture: MTLTexture, command: MTLCommandBuffer, gridHeight: CGFloat) {
        let intensity = rootScrollEdgeBlurIntensity(pageOffset: currentPageOffset, gridHeight: gridHeight)
        applyScrollEdgeBlur(on: texture, command: command, intensity: intensity, verticalOverscan: 0)
    }

    /// Root offset remains captured throughout folder morphs; the model page
    /// offset is reset to zero as soon as the folder opens.
    func rootScrollEdgeBlurIntensity(pageOffset: Double, gridHeight: CGFloat) -> CGFloat {
        guard store.isHalfScreenMode, !GridLayoutPreset.current.isInfiniteCanvas else { return 0 }
        if let transition = folderTransition {
            if IconRenderQuality.current == .quality, folderCoordinator?.isDepthBackdropActive == true {
                return 0 // Depth texture already carries the baseline edge blur.
            }
            return ScrollEdgeBlur.intensity(offset: transition.rootPageOffset, gridHeight: gridHeight)
                * ScrollEdgeBlur.rootTransitionWeight(progress: transition.progress)
        }
        if let pending = pendingFolderOpen {
            return ScrollEdgeBlur.intensity(offset: pending.rootPageOffset, gridHeight: gridHeight)
        }
        guard store.usesVerticalGrid, store.openedFolderID == nil else { return 0 }
        return ScrollEdgeBlur.intensity(offset: pageOffset, gridHeight: gridHeight)
    }

    func nativeRootScrollEdgeBlurIntensity(pageOffset: Double, gridHeight: CGFloat) -> CGFloat {
        if store.isHalfScreenMode, let transition = folderTransition,
           IconRenderQuality.current == .quality, folderCoordinator?.isDepthBackdropActive == true {
            return ScrollEdgeBlur.intensity(offset: transition.rootPageOffset, gridHeight: gridHeight)
        }
        return rootScrollEdgeBlurIntensity(pageOffset: pageOffset, gridHeight: gridHeight)
    }

    private func applyScrollEdgeBlur(on texture: MTLTexture, command: MTLCommandBuffer,
                                     intensity: CGFloat, verticalOverscan: CGFloat) {
        guard intensity > 0, !texture.isFramebufferOnly, bounds.height > 0 else { return }
        let scale = CGFloat(texture.height) / (bounds.height + 2 * verticalOverscan)
        let header = LaunchpadFieldHitArea.topInset + store.safeInsets.top
            + LaunchpadFieldHitArea.fieldSize.height + 12
        let end = min(texture.height, Int(ceil((verticalOverscan + ScrollEdgeBlur.endY(header: header)) * scale)))
        guard end > 1 else { return }
        if scrollBlurBand?.width != texture.width || scrollBlurBand?.height != end ||
            scrollBlurBand?.pixelFormat != texture.pixelFormat {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: texture.pixelFormat, width: texture.width, height: end,
                mipmapped: false
            )
            descriptor.storageMode = .private
            descriptor.usage = [.shaderWrite, .shaderRead, .renderTarget]
            scrollBlurBand = texture.device.makeTexture(descriptor: descriptor)
        }
        let colorSpace = CGColorSpace(name: texture.pixelFormat == .bgra8Unorm
            ? CGColorSpace.displayP3 : CGColorSpace.extendedLinearDisplayP3)!
        guard let band = scrollBlurBand,
              let image = CIImage(mtlTexture: texture, options: [.colorSpace: colorSpace]) else { return }
        let extent = CGRect(x: 0, y: 0, width: texture.width, height: end)
        // For a texture rendered into a temporary band and copied back, row zero
        // maps to the top of the Metal drawable. The blur mask decreases toward
        // the last copied row, where the radius reaches zero.
        guard let mask = CIFilter(name: "CISmoothLinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: min(CGFloat(end - 1), (verticalOverscan + ScrollEdgeBlur.startY(header: header)) * scale)),
            "inputPoint1": CIVector(x: 0, y: CGFloat(end)),
            "inputColor0": CIColor.white,
            "inputColor1": CIColor.black
        ])?.outputImage else { return }
        let blurred = image.clampedToExtent()
            .applyingFilter("CIMaskedVariableBlur", parameters: [
                "inputMask": mask.cropped(to: extent),
                kCIInputRadiusKey: ScrollEdgeBlur.maximumRadius * scale * intensity
            ]).cropped(to: extent)
        scrollBlurContext.render(blurred, to: band, commandBuffer: command,
                                 bounds: extent, colorSpace: colorSpace)
        guard let copy = command.makeBlitCommandEncoder() else { return }
        copy.copy(from: band, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: end, depth: 1),
                  to: texture, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
        copy.endEncoding()
    }
    let iconPipelineFloat16: MTLRenderPipelineState
    let textPipelineFloat16: MTLRenderPipelineState
    let iconPipelineUnorm8: MTLRenderPipelineState
    let textPipelineUnorm8: MTLRenderPipelineState
    let iconTextures: IconTextureStore
    let fallbackTexture: MTLTexture
    let textAtlas: TextAtlas

    var iconSampler: MTLSamplerState!
    var textSampler: MTLSamplerState!

    var currentPageOffset = 0.0
    var lastRenderQuality = IconRenderQuality.current
    var lastCatalogSignature: AppResourceSignature?
    /// Last observed app display names. App IDs and bundle paths stay stable
    /// during a custom rename, so text caches and visible items need this
    /// separate signal to refresh immediately.
    var lastAppDisplayNames: [String: String] = [:]
    /// Folder metadata covered by the current resource-prewarm plan. Page-only
    /// changes must not invalidate a full-catalog resident bake.
    var lastResourceFolders: [AppFolder]?
    var lastTextSignature: TextAtlasSignature?
    var pendingTextSignature: TextAtlasSignature?
    var cachedResidentTextAtlasItems: [LaunchpadItem]? {
        didSet { cachedResidentLabelApps = nil }
    }
    private var cachedResidentLabelApps: [AppInfo]?
    var folderAppInfoCache: [String: (name: String, app: AppInfo)] = [:]
    var textAtlasBuildTask: Task<Void, Never>?
    var lastFrameTime = CACurrentMediaTime()
    /// Prewarm only a sliding page window — full-catalog upload was hundreds of MB.
    var resourcePrewarmSignature: IconPrewarmSignature?
    var resourcePrewarmTask: Task<Void, Never>?
    var firstPagePrepareTask: Task<Void, Never>?
    var isResourcePrewarmingPaused = false
    var lastTextureWindowPage: Int = -1
    /// Low-memory only: IDs whose texture was missing on a previous drawn frame.
    var iconsMissingTexture: Set<String> = []
    /// Low-memory only: fade-in start time after an async bake lands.
    var iconRevealStartedAt: [String: CFTimeInterval] = [:]
    let iconRevealDuration: CFTimeInterval = 0.2
    /// True while a quality switch is filling caches — skip fade so modes compare cleanly.
    var suppressLazyIconReveal = false
    var firstFrameGeneration: UInt = 0
    var firstFrameWaiters: [() -> Void] = []
    var isFirstFrameCompletionScheduled = false
    var lastEffectiveAppearanceName: NSAppearance.Name?
    var pendingAppearanceChange: NSAppearance?
    struct AppearanceCrossfade {
        let fromAppearance: NSAppearance
        let toAppearance: NSAppearance
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let fromProgress: CGFloat
        let generation: UInt64
    }
    var activeAppearanceCrossfade: AppearanceCrossfade?
    var pendingTargetAppearance: NSAppearance?
    var pendingAppearanceGeneration: UInt64 = 0
    var appearancePrepDeadline: CFTimeInterval = 0
    var appearanceCrossfadeProgress: CGFloat = 0
    let appearanceCrossfadeDuration: CFTimeInterval = 0.18

    var isAppearanceCrossfadeActive: Bool {
        activeAppearanceCrossfade != nil
    }

    var onAppearanceCrossfadeProgress: ((CGFloat, NSAppearance, NSAppearance) -> Void)?
    var onAppearanceCrossfadeCompleted: ((NSAppearance) -> Void)?

    let inFlightFrameCount = 3
    let inFlightFrames: [FrameResources]
    var nextFrameIndex = 0
    /// Updated only after a frame is actually submitted. Animation boundaries
    /// therefore keep the blocking handoff path if a redraw has to be retried.
    private var previousSubmittedFrameWasAnimating = false
    var iconDrawTextures: [MTLTexture] = []
    var iconDrawNextTextures: [MTLTexture] = []
    var iconSprites: [SpriteInstance] = []
    var labelsBySheet: [[SpriteInstance]] = []
    var textSprites: [SpriteInstance] = []
    var textBatches: [TextBatch] = []
    var clippedFolderIconCount: Int = 0
    var activeFolderCardMetricsForScissor: FolderCardMetrics? = nil

    var dragSource: Int?
    var draggedAppID: String?
    var isExternalDockDragActive = false
    var externalDockDragAppID: String?
    var externalDockDragPreviewSize: CGFloat = 0
    var isDockOnlyDrag = false
    var dockDragFallbackAppID: String?
    var onExternalDockDragChanged: ((Bool, Bool) -> Void)?
    var onUninstallExecutionChanged: ((Bool) -> Void)?
    var dragGeneration: UInt64 = 0
    var dragDestination: Int?
    var dragStart: CGPoint = .zero
    /// Last sampled AppKit pointer position for editable Dock drag direction.
    var lastDockDragCheckPoint: CGPoint?
    struct DockApproachContext {
        let edge: DockEdge
        let screenSafeInsets: LaunchpadSafeInsets
        let tileSizePreference: CGFloat?
    }
    /// Cached once per drag so the 120fps draw loop never hits CFPreferences.
    var dockApproachContext: DockApproachContext?
    /// Current pointer position in top-left view coordinates.
    var dragPoint: CGPoint = .zero
    /// Keeps the icon under the same part of the pointer that was clicked.
    var dragGrabOffset: CGPoint = .zero
    var edgePageDirection = 0
    var lastEdgePageTurnTime: CFTimeInterval = 0
    var hasCreatedTentativePageDuringDrag = false
    var dragHoverTargetID: String?
    var dragHoverVisualTargetID: String?
    var dragHoverProgress: CGFloat = 0
    var groupingCandidateID: String?
    var groupingCandidateSince: CFTimeInterval = 0
    var lastGroupingMotionPoint: CGPoint?
    var lastGroupingMotionTime: CFTimeInterval = 0
    var groupingMotionSpeed: CGFloat = 0
    /// Passing over a tile continues to reorder. Holding briefly over its center
    /// region locks grouping, matching the familiar Launchpad gesture.
    let groupingAcquireRadiusScale: CGFloat = 0.52
    let groupingReleaseRadiusScale: CGFloat = 0.72
    let groupingDwellDuration: CFTimeInterval = 0.30
    let groupingBreakoutSpeedThreshold: CGFloat = 850
    let groupingSettledSpeedThreshold: CGFloat = 120
    var pendingReorderDestination: Int?
    var pendingReorderSince: CFTimeInterval = 0
    let reorderDwellDuration: CFTimeInterval = 0.12
    let reorderMaxSpeedThreshold: CGFloat = 420
    var didDrag = false
    var isPanningPage = false
    var canvasScale: CGFloat = 1
    var canvasPan: CGPoint = .zero
    var canvasPanStart: CGPoint = .zero
    var canvasStatePreset: GridLayoutPreset?
    var canvasStateItemCount = 0
    var canvasStateSignature: AppListSignature?
    var canvasStateUsesAdaptiveLayout = false
    var canvasStateSize: CGSize = .zero
    var canvasZoomVelocity: CGFloat = 0
    var canvasPanVelocity: CGPoint = .zero
    var canvasEdgePanVelocity: CGPoint = .zero
    /// Current pointer position in the canvas' top-left coordinate system.
    var canvasEdgePointer: CGPoint?
    /// Armed only after the pointer has moved into the safe non-edge zone.
    var canvasEdgePanArmed = false
    var canvasEdgeTrackingArea: NSTrackingArea?
    var spaceKeyMonitor: Any?
    var isSpaceKeyDown = false
    var isSpacePanning = false
    var isMouseDown = false

    var isTextInputActive: Bool {
        guard let window else { return false }
        return window.firstResponder is NSTextView
    }

    var isSpacePanActive: Bool {
        GridLayoutPreset.current.isInfiniteCanvas
            && (isSpaceKeyDown || CGEventSource.keyState(.combinedSessionState, key: 49))
            && !isTextInputActive
    }
    var canvasZoomAnchor: CGPoint = .zero
    var canvasRippleCenter: CGPoint = .zero
    var canvasRippleReferenceScale: CGFloat = 1
    var canvasRippleReferencePan: CGPoint = .zero
    var canvasRippleActiveUntil: CFTimeInterval = 0
    var canvasLastZoomInputTime: CFTimeInterval = 0
    var canvasPinchNeedsRipple = false
    var canvasPanSampleTime: CFTimeInterval = 0
    struct CanvasTransformSample {
        let time: CFTimeInterval
        let scale: CGFloat
        let pan: CGPoint
    }
    var canvasTransformHistory: [CanvasTransformSample] = []
    let canvasZoomDamping: CGFloat = 5.2
    let canvasPanDamping: CGFloat = 4.6
    let canvasEdgePanInset: CGFloat = CanvasEdgePan.defaultEdgeInset
    let canvasEdgePanMaximumSpeed: CGFloat = 760
    /// 100% is the shared 128pt world grid; larger canvas presets extend its ceiling.
    var canvasMaximumScale: CGFloat {
        GridLayoutPreset.current.infiniteCanvasMaximumScale
    }
    /// In-memory fullscreen canvas viewport; half-screen persists its own state
    /// under separate keys so the two modes never share a view.
    var fullScreenCanvasState: HalfScreenCanvasState?

    func saveCanvasState(for mode: LaunchpadPanelMode) {
        guard canvasStatePreset?.isInfiniteCanvas == true, !canvasStateUsesAdaptiveLayout else { return }
        let state = HalfScreenCanvasState(scale: canvasScale, pan: canvasPan)
        if mode.isHalfScreen {
            state.save()
        } else {
            fullScreenCanvasState = state
        }
    }

    var pendingCanvasRestore: HalfScreenCanvasState?

    func restoreCanvasState(for mode: LaunchpadPanelMode) {
        canvasStatePreset = nil
        let state: HalfScreenCanvasState?
        if mode.isHalfScreen {
            state = HalfScreenCanvasState.load()
        } else {
            state = fullScreenCanvasState
        }
        pendingCanvasRestore = state
    }
    let canvasRippleMaximumDelay: CFTimeInterval = 0.42
    let canvasRippleMaximumStrength: CGFloat = 0.28
    let canvasRippleBurstGap: CFTimeInterval = 0.28
    let canvasRippleFadeDuration: CFTimeInterval = 0.24
    var pageIndicatorClick = false
    /// True when this gesture started on an icon in automatic layout and was
    /// converted to a page pan because reorder is disabled.
    var pendingAutoLayoutReorderHint = false
    /// View-space origin of the current empty-area page pan (1:1 with the pointer).
    var panStartPoint: CGPoint = .zero
    var contextMenuApp: AppInfo?
    var contextMenuFolder: AppFolder?
    var contextMenuSelectionIDs: [String] = []
    var contextMenuSelectionFolderIDs: [String] = []
    let selectionOverlay = SelectionOverlayView(frame: .zero)
    var selectedItemIDs: Set<String> = []
    var marqueeStart: CGPoint?
    var marqueePoint: CGPoint?
    var marqueeBaseSelection: Set<String> = []
    var marqueeClickItemID: String?
    var isRightMarquee = false
    var rightMouseStart: CGPoint?
    var multiDragStartedAt: CFTimeInterval?
    var multiReleaseStartedAt: CFTimeInterval?
    var multiReleaseCenter: CGPoint = .zero
    var multiReorderTargetID: String?
    /// Session-only: first successful icon download after launch shows a hint.
    static var didShowIconDownloadHint = false

    var verticalGridBatch: VerticalGridBatch?

    // Keep visual positions separate from the catalog order so reordering an
    // item does not make the surrounding icons jump to their new cells.
    var reorderVisualSlots: [String: Double] = [:] {
        didSet { verticalGridBatch = nil }
    }
    var isReorderAnimationActive = false
    struct VisualSlotsSignature: Equatable {
        let displaySignature: AppListSignature
        let displayedFolderID: String?
        let isSearching: Bool
        let isInfiniteCanvas: Bool
        let isRootCustomPaging: Bool
        let rootPageCapacity: Int
        let customPages: [LaunchpadCustomPage]

        func matches(
            items: [LaunchpadItem],
            displayedFolderID: String?,
            isSearching: Bool,
            isInfiniteCanvas: Bool,
            isRootCustomPaging: Bool,
            rootPageCapacity: Int,
            customPages: [LaunchpadCustomPage]
        ) -> Bool {
            self.displayedFolderID == displayedFolderID
                && self.isSearching == isSearching
                && self.isInfiniteCanvas == isInfiniteCanvas
                && self.isRootCustomPaging == isRootCustomPaging
                && self.rootPageCapacity == rootPageCapacity
                && self.customPages == customPages
                && displaySignature.matches(items)
        }
    }
    var lastVisualSlotsSignature: VisualSlotsSignature?
    let reorderAnimationRate = 20.0

    struct DragReleaseAnimation {
        let itemID: String
        let from: CGPoint
        let startTime: CFTimeInterval
        let fromScale: CGFloat
        let fadeLabel: Bool

        init(
            itemID: String,
            from: CGPoint,
            startTime: CFTimeInterval,
            fromScale: CGFloat = 1.0,
            fadeLabel: Bool = false
        ) {
            self.itemID = itemID
            self.from = from
            self.startTime = startTime
            self.fromScale = fromScale
            self.fadeLabel = fadeLabel
        }
    }
    var dragReleaseAnimation: DragReleaseAnimation?
    let dragReleaseDuration: CFTimeInterval = 0.24

    struct DisplayLinkTarget: Equatable {
        let displayID: CGDirectDisplayID?
        let maxFps: Int
    }
    var displayLink: CADisplayLink?
    private var submittedMorphThisRefresh = false
    var activeDisplayLinkTarget: DisplayLinkTarget?
    weak var preferredDisplayScreen: NSScreen?
    var animatingPresentation = false
    var contentScale: CGFloat = 1
    var contentOffsetY: CGFloat = 0
    /// Start visible so a missed present-notification never leaves a blank grid.
    var contentAlpha: CGFloat = 1
    var iconEntranceProgress: CGFloat = 1
    var presentationPhase: CGFloat = 1
    var isShowingPresentation = false
    var isPrimingPresentationFrame = false
    var isInteractivePresentationActive = false
    var isInteractiveFinishing = false
    var interactivePresentationUpdate: ((CGFloat) -> Void)?
    var interactivePresentationCompletion: (() -> Void)?
    var onInteractiveDismissProgress: ((CGFloat) -> Void)?
    var onInteractiveDismissEnd: ((Bool) -> Void)?
    var currentFolderTitleState: FolderTitleTransitionState?
    weak var folderCoordinator: LaunchpadFolderCoordinating?
    private var deferredFolderPlateGate = FolderPlateFrameGate()

    /// Only the stable visible half-screen root grid uses this presentation
    /// path. Drag/reorder/folder morphs retain their immediate native ownership.
    private var canUseRootFolderTransaction: Bool {
        store.usesVerticalGrid && !store.isSearching && displayedFolderID == nil
            && store.presentation == .visible && contentTransitionPhase == .idle
            && !isFolderTransitionActive && !isPreparingFolderOpen && !isFolderCloseInputLocked
            && !isInteractivePresentationActive && !isPrimingPresentationFrame
            && draggedAppID == nil && dragReleaseAnimation == nil && !store.isDragSessionActive
            && !isExternalDockDragActive && !isReorderAnimationActive
            && !isHiddenSwapchainReleased && window?.isVisible == true
            && displayedItems.contains { if case .folder = $0 { true } else { false } }
    }

    /// Native folder glass and the Metal drawable must be committed in the
    /// same Core Animation transaction. The previous path applied a stale
    /// folder snapshot asynchronously after GPU completion, which made folders
    /// lag their neighbouring icons during resizing and scrolling.
    private var needsSynchronizedRootPresentation: Bool {
        HalfScreenRootPresentationPolicy.requiresSynchronizedPresentation(
            hasFolder: canUseRootFolderTransaction,
            isResizing: folderCoordinator?.isHalfScreenResizing == true,
            handoffPending: sharedRootHandoffPending
        )
    }

    func cancelDeferredFolderPlateUpdates() {
        deferredFolderPlateGate.invalidate()
    }
    var settlingFolderPreviewSeeds: (folderID: String, images: [String: CGImage])?
    var isFolderCloseInputLocked = false
    var isMouseDownSwallowedDuringLock = false
    var isRightMouseDownSwallowedDuringLock = false
    var folderTransitionGeneration: UInt64 = 0

    var isFolderCloseInputBlocked: Bool {
        isFolderCloseInputLocked || folderTransition?.direction == .closing
            || (store.openedFolderID == nil &&
                (displayedFolderID != nil || isFolderTransitionActive || isPreparingFolderOpen))
    }

    var activeFolderTransitionID: String? {
        folderTransition?.folderID
    }

    var activeFolderTransitionRetainedPreviews: [String: CGImage]? {
        folderTransition?.retainedPreviewImagesByAppID
    }
    var pendingFolderTransitionGeneration: UInt64 = 0
    var folderTransitionPresentationGate = FolderTransitionPresentationGate()
    let folderCloseRetry = FolderClosePresentationRetry()
    var pendingFolderTransitionEnd = false
    var pendingFolderMotionCompositeEnd = false

    /// A half-screen close keeps the depth surface until the incoming root
    /// drawable is actually presented. A drawable that was never presented
    /// reports `presentedTime == 0`; do not unlock input or dismiss the depth
    /// surface on that callback.
    nonisolated static func shouldAcceptFolderPresentation(
        presentedTime: CFTimeInterval,
        requiresVisibleRoot: Bool
    ) -> Bool {
        !requiresVisibleRoot || presentedTime > 0
    }
    var standardPinchInteractiveDismissActive = false
    var presentationStyle: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current
    var stationaryDismissedAppID: String?

    let pageSpringResponse: Double = 22
    let edgePageTurnDelay: CFTimeInterval = 0.45
    var presentStartTime: CFTimeInterval = 0
    var presentFrom: CGFloat = 0
    var presentTo: CGFloat = 1
    var presentDurationActive: CFTimeInterval = 1.3

    // Content view transition: sequential fade-out → swap → fade-in.
    var displayedItems: [LaunchpadItem] = []
    /// Folder ID represented by settled `displayedItems`. Nil while the root
    /// grid is showing, including during an opening morph that still draws root.
    var displayedFolderID: String?
    var pendingDisplayItems: [LaunchpadItem]?
    var pendingDisplayFolderID: String?
    var lastDisplaySignature: AppListSignature?
    enum ContentTransitionPhase { case idle, fadingOut, fadingIn }
    var contentTransitionPhase: ContentTransitionPhase = .idle
    var contentTransitionStart: CFTimeInterval = 0
    var contentTransitionAlpha: Float = 1
    var frozenPageOffset: Double = 0
    let contentTransitionHalfDuration: CFTimeInterval = 0.15

    /// iOS SpringBoard-style folder morph. Progress 0 is the collapsed icon;
    /// 1 is the open grid.
    struct FolderTransition {
        typealias Direction = FolderTransitionDirection

        var direction: Direction
        var folderID: String
        var sourceCenter: CGPoint
        var sourceSize: CGFloat
        var rootItems: [LaunchpadItem]
        var folderItems: [LaunchpadItem]
        var rootPageOffset: Double
        var folderPageOffset: Double
        var rootCanvasScale: CGFloat
        var rootCanvasPan: CGPoint
        var rootCanvasAdaptive: Bool
        var startTime: CFTimeInterval
        var duration: CFTimeInterval
        var startProgress: CGFloat
        var targetProgress: CGFloat
        var progress: CGFloat
        var hasDrawnSettledFrame: Bool = false
        var settledWaitStartTime: CFTimeInterval? = nil
        var destinationLayout: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)? = nil
        var retainedPreviewImages: [CGImage] = []
        var retainedPreviewImagesByAppID: [String: CGImage] = [:]
        var attemptsBackgroundMotionComposite: Bool = false
        var didAttemptBackgroundMotionComposite: Bool = false
        var usesBackgroundMotionComposite: Bool = false
        var refreshesBackgroundPlatesBeforeComposite: Bool = false
    }

    struct FolderSourceSnapshot {
        var folderID: String
        var center: CGPoint
        var size: CGFloat
        var rootPageOffset: Double
        var canvasScale: CGFloat
        var canvasPan: CGPoint
        var canvasAdaptive: Bool
        var boundsSize: CGSize
    }

    struct GridDrawStyle {
        var recedeTowardCenter: CGFloat = 1
        var extraAlpha: Float = 1
        var extraIconScale: CGFloat = 1
        var suppressPerIconMotion: Bool = false
        var hiddenIDs: Set<String> = []
        var hideLabels: Bool = false
        var restCanvas: (metrics: InfiniteCanvasMetrics, scale: CGFloat, pan: CGPoint)?
        var overridePageCapacity: Int? = nil
        var documentHeight: CGFloat? = nil
        var verticalOverscan: CGFloat = 0
        var reusesFolderPresentation: Bool = false
        var omitsBackgroundFolderPlates: Bool = false
        var onlyFolderPlates: Bool = false
    }

    var folderTransition: FolderTransition?
    var lastFolderSource: FolderSourceSnapshot?
    let folderOpenDuration: CFTimeInterval = 0.46
    let folderCloseDuration: CFTimeInterval = 0.38

    struct PendingFolderOpen {
        let folderID: String
        let target: [LaunchpadItem]
        let signature: AppListSignature
        let rootItems: [LaunchpadItem]
        let rootPageOffset: Double
        let canvasScale: CGFloat
        let canvasPan: CGPoint
        let canvasAdaptive: Bool
        let source: (center: CGPoint, size: CGFloat)?
    }
    var pendingFolderOpen: PendingFolderOpen?

    var isPreparingFolderOpen: Bool { pendingFolderOpen != nil }

    var isFolderTransitionActive: Bool { folderTransition != nil }

    private var isAnimationFrameActive: Bool {
        animatingPresentation
            || isInteractivePresentationActive
            || contentTransitionPhase != .idle
            || isFolderTransitionActive
            || isPreparingFolderOpen
            || isAppearanceCrossfadeActive
            || pendingTargetAppearance != nil
            || isPanningPage
            || isReorderAnimationActive
            || dragReleaseAnimation != nil
            || multiReleaseStartedAt != nil
            || dragHoverProgress > 0.001
            || draggedAppID != nil
            || isExternalDockDragActive
            || !iconRevealStartedAt.isEmpty
            || canvasMotionIsActive
            || pendingFolderMotionCompositeEnd
            || abs(store.targetPage - currentPageOffset) >= 0.0008
    }

    var standardPinchCumulativeMagnification: CGFloat = 0
    var standardPinchHandledInGesture = false
    var lastStandardPinchTime: CFTimeInterval = 0

    struct CachedFolderDestinationLayout {
        var boundsSize: CGSize
        var safeInsets: LaunchpadSafeInsets
        var itemCount: Int
        var pageOffset: Double
        var layout: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
    }
    var cachedFolderDestinationLayout: CachedFolderDestinationLayout?

    // MARK: Init

    init(store: AppStore) {
        self.store = store
        self.currentPageOffset = store.pageOffset
        self.frozenPageOffset = store.pageOffset
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            fatalError("Metal is required by QLaunch")
        }
        self.commandQueue = commandQueue
        iconTextures = IconTextureStore(device: device)

        let fallbackDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        fallbackDesc.textureType = .type2DArray
        fallbackDesc.arrayLength = 1
        fallbackDesc.usage = [.shaderRead]
        guard let fallback = device.makeTexture(descriptor: fallbackDesc) else {
            fatalError("Unable to create fallback texture")
        }
        var blank: UInt32 = 0
        fallback.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            slice: 0,
            withBytes: &blank,
            bytesPerRow: 4,
            bytesPerImage: 4
        )
        fallbackTexture = fallback

        textAtlas = TextAtlas(device: device)
        inFlightFrames = (0..<3).map { _ in FrameResources() }

        let librarySource = Self.shaderSource
        guard let library = try? device.makeLibrary(source: librarySource, options: nil),
              let vertex = library.makeFunction(name: "ql_vertex"),
              let iconFrag = library.makeFunction(name: "ql_icon_fragment"),
              let textFrag = library.makeFunction(name: "ql_text_fragment") else {
            fatalError("Unable to compile QLaunch shaders")
        }

        // Quality: linear float16 drawable. Performance / low memory: 8-bit
        // Display P3 (not sRGB). An sRGB drawable encodes premul as sRGB(C*a),
        // but the window server wants sRGB(C)*a — that warp turns AA into jaggies.
        guard
            let pipelines16 = Self.makeSpritePipelines(
                device: device,
                vertex: vertex,
                iconFragment: iconFrag,
                textFragment: textFrag,
                pixelFormat: .rgba16Float
            ),
            let pipelines8 = Self.makeSpritePipelines(
                device: device,
                vertex: vertex,
                iconFragment: iconFrag,
                textFragment: textFrag,
                pixelFormat: .bgra8Unorm
            )
        else {
            fatalError("Unable to create sprite pipelines")
        }
        iconPipelineFloat16 = pipelines16.icon
        textPipelineFloat16 = pipelines16.text
        iconPipelineUnorm8 = pipelines8.icon
        textPipelineUnorm8 = pipelines8.text

        super.init(frame: .zero, device: device)
        delegate = self
        enableSetNeedsDisplay = true
        isPaused = true
        preferredFramesPerSecond = max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)
        framebufferOnly = true
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        wantsLayer = true
        layer?.isOpaque = false
        selectionOverlay.frame = bounds
        selectionOverlay.autoresizingMask = [.width, .height]
        addSubview(selectionOverlay)
        autoResizeDrawable = true
        applyDrawableConfiguration(for: IconRenderQuality.current)

        let iconSamp = MTLSamplerDescriptor()
        iconSamp.minFilter = .linear
        iconSamp.magFilter = .linear
        iconSamp.mipFilter = .notMipmapped
        iconSamp.sAddressMode = .clampToEdge
        iconSamp.tAddressMode = .clampToEdge
        iconSampler = device.makeSamplerState(descriptor: iconSamp)

        let textSamp = MTLSamplerDescriptor()
        textSamp.minFilter = .linear
        textSamp.magFilter = .linear
        textSamp.sAddressMode = .clampToEdge
        textSamp.tAddressMode = .clampToEdge
        textSampler = device.makeSamplerState(descriptor: textSamp)

        NotificationCenter.default.addObserver(
            self, selector: #selector(storeChanged),
            name: .qlaunchpadStoreChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged),
            name: UserDefaults.didChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged),
            name: .qlaunchpadSettingsChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(presentationChanged(_:)),
            name: .qlaunchpadPresentationChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(clearCacheRequested),
            name: .qlaunchpadCacheClearRequested, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(renderQualityChanged),
            name: .qlaunchpadRenderQualityChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(iconTexturesUpdated),
            name: .qlaunchpadIconTexturesUpdated, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(customIconsChanged(_:)),
            name: .qlaunchpadCustomIconsChanged, object: nil
        )
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let spaceKeyMonitor {
            NSEvent.removeMonitor(spaceKeyMonitor)
        }
        resourcePrewarmTask?.cancel()
        textAtlasBuildTask?.cancel()
        displayLink?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    var activeIconPipeline: MTLRenderPipelineState {
        IconRenderQuality.current.usesUnorm8Drawable ? iconPipelineUnorm8 : iconPipelineFloat16
    }

    func handleEffectiveAppearanceChange(_ appearance: NSAppearance) {
        if isFolderTransitionActive {
            pendingAppearanceChange = appearance
            return
        }

        // If window is not presented / hidden, immediately commit without crossfade
        guard store.isPresented, window?.isVisible == true, store.presentationProgress > 0.9 else {
            lastEffectiveAppearanceName = appearance.name
            pendingAppearanceChange = nil
            pendingTargetAppearance = nil
            activeAppearanceCrossfade = nil
            appearanceCrossfadeProgress = 0
            iconTextures.setAppearance(appearance)
            AppIconImageProvider.shared.setAppearance(appearance)
            onAppearanceCrossfadeCompleted?(appearance)
            resourcePrewarmSignature = nil
            return
        }

        if appearance.name == lastEffectiveAppearanceName && activeAppearanceCrossfade == nil && pendingTargetAppearance == nil {
            return
        }

        if activeAppearanceCrossfade?.toAppearance.name == appearance.name {
            return
        }

        if pendingTargetAppearance?.name == appearance.name {
            return
        }

        // Continuous reverse switch check
        if let crossfade = activeAppearanceCrossfade {
            if appearance.name == crossfade.fromAppearance.name {
                let currentP = appearanceCrossfadeProgress
                pendingAppearanceGeneration &+= 1
                activeAppearanceCrossfade = AppearanceCrossfade(
                    fromAppearance: crossfade.toAppearance,
                    toAppearance: crossfade.fromAppearance,
                    startTime: CACurrentMediaTime(),
                    duration: appearanceCrossfadeDuration * Double(max(0.05, currentP)),
                    fromProgress: 1.0 - currentP,
                    generation: pendingAppearanceGeneration
                )
                pendingTargetAppearance = nil
                startDisplayLink()
                return
            }
        }

        // Start preparing target appearance
        pendingAppearanceGeneration &+= 1
        pendingTargetAppearance = appearance
        appearancePrepDeadline = CACurrentMediaTime() + 0.35
        iconTextures.setTargetAppearance(appearance, generation: pendingAppearanceGeneration)
        AppIconImageProvider.shared.setTargetAppearance(appearance, generation: pendingAppearanceGeneration)

        // Prewarm visible batch
        prewarmVisibleBatchForTargetAppearance(appearance, generation: pendingAppearanceGeneration)

        // Check if ready to start crossfade
        checkAndStartAppearanceCrossfadeIfNeeded(now: CACurrentMediaTime())
    }

    func currentVisibleAppInfos() -> (apps: [AppInfo], folderPreviewApps: [AppInfo]) {
        if let openedID = store.openedFolderID, let folder = store.folder(withID: openedID) {
            var visibleApps: [AppInfo] = []
            for appID in folder.appIDs {
                if let app = store.app(withID: appID) {
                    visibleApps.append(app)
                }
            }
            let rootItems = store.displayItems
            let rootOffset = lastFolderSource?.rootPageOffset ?? Double(store.currentPage)
            let rootInfos = visiblePageAppInfos(items: rootItems, pageOffset: rootOffset)
            visibleApps.append(contentsOf: rootInfos.apps)
            return (visibleApps, rootInfos.folderPreviewApps)
        }
        return visiblePageAppInfos()
    }

    func prewarmVisibleBatchForTargetAppearance(_ appearance: NSAppearance, generation: UInt64) {
        let (apps, folderApps) = currentVisibleAppInfos()
        for app in apps {
            iconTextures.prepareAsync(app: app, appearance: appearance, generation: generation)
        }
        AppIconImageProvider.shared.prepare(apps: folderApps, appearance: appearance, generation: generation)
        startDisplayLink()
    }

    func checkAndStartAppearanceCrossfadeIfNeeded(now: CFTimeInterval) {
        guard let target = pendingTargetAppearance else { return }
        let (apps, folderApps) = currentVisibleAppInfos()
        let targetName = target.name.rawValue
        let appsReady = apps.allSatisfy { iconTextures.hasCachedTexture(for: $0, appearanceName: targetName) }
        let foldersReady = folderApps.allSatisfy { AppIconImageProvider.shared.hasCachedCGImage(for: $0, appearanceName: targetName) }
        let timedOut = now >= appearancePrepDeadline

        if (appsReady && foldersReady) || timedOut {
            let fromApp = NSAppearance(named: lastEffectiveAppearanceName ?? .aqua) ?? effectiveAppearance
            activeAppearanceCrossfade = AppearanceCrossfade(
                fromAppearance: fromApp,
                toAppearance: target,
                startTime: now,
                duration: appearanceCrossfadeDuration,
                fromProgress: 0.0,
                generation: pendingAppearanceGeneration
            )
            pendingTargetAppearance = nil
            startDisplayLink()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateSharedRootDocument()
        handleEffectiveAppearanceChange(effectiveAppearance)
    }

    var activeTextPipeline: MTLRenderPipelineState {
        IconRenderQuality.current.usesUnorm8Drawable ? textPipelineUnorm8 : textPipelineFloat16
    }

    static func makeSpritePipelines(
        device: MTLDevice,
        vertex: MTLFunction,
        iconFragment: MTLFunction,
        textFragment: MTLFunction,
        pixelFormat: MTLPixelFormat
    ) -> (icon: MTLRenderPipelineState, text: MTLRenderPipelineState)? {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertex
        desc.fragmentFunction = iconFragment
        desc.colorAttachments[0].pixelFormat = pixelFormat
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let icon = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }
        desc.fragmentFunction = textFragment
        guard let text = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }
        return (icon, text)
    }

    /// Match the layer to the active quality. Performance / low memory: 8-bit
    /// Display P3. Only `colorPixelFormat` is updated live — replacing
    /// `CAMetalLayer` breaks MTKView's drawable until relaunch. Drawable count
    /// is init-only.
    func applyDrawableConfiguration(for quality: IconRenderQuality) {
        let format: MTLPixelFormat = quality.usesUnorm8Drawable ? .bgra8Unorm : .rgba16Float
        colorPixelFormat = format
        guard let metalLayer = layer as? CAMetalLayer else { return }
        metalLayer.pixelFormat = format
        if appliedDrawableCount == nil {
            metalLayer.maximumDrawableCount = quality.maximumDrawableCount
            appliedDrawableCount = quality.maximumDrawableCount
        }
        metalLayer.framebufferOnly = !store.isHalfScreenMode
        metalLayer.isOpaque = false
        // 8-bit: shader emits gamma-premul Display P3 (`sRGB(C)*a`). Quality
        // stays linear float16 for the EDR compositor.
        metalLayer.colorspace = CGColorSpace(
            name: quality.usesUnorm8Drawable
                ? CGColorSpace.displayP3
                : CGColorSpace.extendedLinearDisplayP3
        )
    }

    var appliedDrawableCount: Int?

    var textAtlasOptions: TextAtlas.Options {
        var options: TextAtlas.Options
        switch IconRenderQuality.current {
        case .quality: options = .standard
        case .performance: options = .performance
        case .lowMemory: options = .lowMemory
        }
        let labelSize = AppLabelSize.current
        options.usesBlackText = store.usesBlackText
        options.pointSize = labelSize.pointSize
        options.maxWidthPoints = labelSize.maxWidthPoints
        if store.isHalfScreenMode, bounds.width > 0 {
            let grid = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            let folder = FolderCardMetrics(boundsSize: bounds.size, safeInsets: store.safeInsets, itemCount: 1)
            // The same atlas draws both grids during folder transitions.
            options.fitHalfScreenLabels(columnWidth: min(grid.cellWidth, folder.cellWidth))
        }
        return options
    }

    // MARK: Shader source

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Sprite {
        float4 centerSize; // xy center, zw size (points, top-left y)
        float4 uvRect;     // xy origin, zw size (Metal top-left UV)
        float4 kindAlpha;  // x kind, y alpha, z snap-to-pixel, w rotation
        uint4 textureSlices; // x primary slice, y crossfade target slice
    };
    struct Uniforms {
        float2 viewport;
        float2 drawable;
        // x: 1 = quality (4×4 binomial), 0 = performance (bilinear)
        float2 mode;
    };
    struct VertexOut {
        float4 position [[position]];
        float2 uv;
        float kind;
        float alpha;
        uint slice0 [[flat]];
        uint slice1 [[flat]];
    };

    // Display P3 uses the sRGB OETF. Convert linear premul → gamma premul so
    // a transparent 8-bit layer composites with sRGB(C)*a, not sRGB(C*a).
    float ql_linear_to_srgb(float x) {
        x = saturate(x);
        if (x <= 0.0031308) return x * 12.92;
        return 1.055 * pow(x, 1.0 / 2.4) - 0.055;
    }

    float4 ql_present(float4 c, float encodeGammaPremul) {
        if (encodeGammaPremul < 0.5) return c;
        float a = saturate(c.a);
        if (a <= 1.0e-6) return float4(0.0);
        float3 straight = saturate(c.rgb / a);
        float3 encoded = float3(
            ql_linear_to_srgb(straight.r),
            ql_linear_to_srgb(straight.g),
            ql_linear_to_srgb(straight.b)
        );
        return float4(encoded * a, a);
    }

    vertex VertexOut ql_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        device const Sprite *sprites [[buffer(0)]],
        constant Uniforms &u [[buffer(1)]])
    {
        // Unit quad corners in local space (-0.5…0.5).
        const float2 corners[6] = {
            float2(-0.5, -0.5), float2( 0.5, -0.5), float2(-0.5,  0.5),
            float2(-0.5,  0.5), float2( 0.5, -0.5), float2( 0.5,  0.5)
        };
        Sprite s = sprites[iid];
        float2 local = corners[vid];
        float2 extent = local * s.centerSize.zw;
        float angle = s.kindAlpha.w;
        if (abs(angle) > 0.0001) {
            float sn = sin(angle);
            float cs = cos(angle);
            extent = float2(extent.x * cs - extent.y * sn,
                            extent.x * sn + extent.y * cs);
        }
        float2 pixel = s.centerSize.xy + extent;
        // Resting labels: snap origin and size in framebuffer pixels so a
        // 1:1 atlas quad cannot pick up a half-pixel from Float / NDC.
        if (s.kindAlpha.z > 0.5 && u.drawable.x > 0.5 && u.viewport.x > 0.5) {
            float2 origin = s.centerSize.xy - 0.5 * s.centerSize.zw;
            float2 originPx = origin / u.viewport * u.drawable;
            float2 sizePx = s.centerSize.zw / u.viewport * u.drawable;
            originPx = floor(originPx + 0.5);
            sizePx = floor(sizePx + 0.5);
            float2 fb = originPx + (local + 0.5) * sizePx;
            pixel = fb / u.drawable * u.viewport;
        }
        // Top-left pixel space → NDC (y flips).
        float2 ndc = float2(
            pixel.x / u.viewport.x * 2.0 - 1.0,
            1.0 - pixel.y / u.viewport.y * 2.0
        );
        VertexOut o;
        o.position = float4(ndc, 0.0, 1.0);
        o.uv = s.uvRect.xy + (local + 0.5) * s.uvRect.zw;
        o.kind = s.kindAlpha.x;
        o.alpha = s.kindAlpha.y;
        o.slice0 = s.textureSlices.x;
        o.slice1 = s.textureSlices.y;
        return o;
    }

    float4 ql_sample_icon_texture(
        texture2d_array<float> tex,
        uint slice,
        sampler samp,
        float2 uv,
        float kind,
        float modeQuality
    ) {
        if (kind > 2.5) {
            return tex.sample(samp, uv, slice);
        } else if (modeQuality > 0.5) {
            const float offsets[4] = { -0.75, -0.25, 0.25, 0.75 };
            const float weights[4] = { 1.0, 3.0, 3.0, 1.0 };
            float2 pixelDx = dfdx(uv);
            float2 pixelDy = dfdy(uv);
            float4 c = float4(0.0);
            for (uint y = 0; y < 4; ++y) {
                for (uint x = 0; x < 4; ++x) {
                    float2 sampleUV = uv
                        + pixelDx * offsets[x]
                        + pixelDy * offsets[y];
                    c += tex.sample(samp, sampleUV, slice) * weights[x] * weights[y];
                }
            }
            return c * (1.0 / 64.0);
        } else {
            float2 texSize = float2(tex.get_width(), tex.get_height());
            float2 uvDx = dfdx(uv);
            float2 uvDy = dfdy(uv);
            float footprint = max(length(uvDx * texSize), length(uvDy * texSize));
            if (footprint <= 1.4) {
                return tex.sample(samp, uv, slice);
            } else {
                const float o = 0.3;
                return (
                    tex.sample(samp, uv + uvDx * (-o) + uvDy * (-o), slice)
                  + tex.sample(samp, uv + uvDx * ( o) + uvDy * (-o), slice)
                  + tex.sample(samp, uv + uvDx * (-o) + uvDy * ( o), slice)
                  + tex.sample(samp, uv + uvDx * ( o) + uvDy * ( o), slice)
                ) * 0.25;
            }
        }
    }

    fragment float4 ql_icon_fragment(
        VertexOut in [[stage_in]],
        texture2d_array<float> atlas [[texture(0)]],
        texture2d_array<float> atlasNext [[texture(1)]],
        sampler samp [[sampler(0)]],
        constant Uniforms &u [[buffer(1)]])
    {
        if (in.kind < 0.5) {
            // A fourth-order superellipse closely follows the continuous rounded
            // silhouette used by modern macOS app icons.
            float2 p = abs(in.uv - 0.5) * 2.0;
            float2 p2 = p * p;
            float shape = p2.x * p2.x + p2.y * p2.y;
            float feather = max(fwidth(shape) * 0.75, 0.002);
            float coverage = 1.0 - smoothstep(1.0 - feather, 1.0 + feather, shape);
            float a = coverage * 0.34 * in.alpha;
            return ql_present(float4(0.0, 0.0, 0.0, a), 1.0 - u.mode.x);
        }

        // sample(): quality = rgba16Float linear; performance = rgba8Unorm_srgb
        // (hardware decodes to the same linear light domain).
        // u.mode.y is crossfade progress (0 = 100% atlas, 1 = 100% atlasNext).
        float4 c;
        if (u.mode.y > 0.0001 && u.mode.y < 0.9999) {
            float4 c0 = ql_sample_icon_texture(atlas, in.slice0, samp, in.uv, in.kind, u.mode.x);
            float4 c1 = ql_sample_icon_texture(atlasNext, in.slice1, samp, in.uv, in.kind, u.mode.x);
            c = mix(c0, c1, u.mode.y);
        } else if (u.mode.y >= 0.9999) {
            c = ql_sample_icon_texture(atlasNext, in.slice1, samp, in.uv, in.kind, u.mode.x);
        } else {
            c = ql_sample_icon_texture(atlas, in.slice0, samp, in.uv, in.kind, u.mode.x);
        }

        float pressed = (in.kind > 1.5 && in.kind < 2.5) ? 0.4 : 1.0;
        // Pressed brightness is a real premultiplied opacity, not an RGB-only
        // darkening. Keeping RGB and alpha on the same curve prevents a launched
        // icon from appearing to brighten when its dismissal fade begins.
        return ql_present(c * (in.alpha * pressed), 1.0 - u.mode.x);
    }

    fragment float4 ql_text_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> atlas [[texture(0)]],
        sampler samp [[sampler(0)]],
        constant Uniforms &u [[buffer(1)]])
    {
        // Atlas already matches the drawable (linear float16 or gamma P3).
        // Do not run ql_present: it would decode encoded 8-bit coverage twice.
        return atlas.sample(samp, in.uv) * in.alpha;
    }
    """

    // MARK: Display link

    static func screenDisplayID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    func resolveDisplayScreen(_ explicitScreen: NSScreen? = nil) -> NSScreen? {
        if let explicitScreen {
            return explicitScreen
        }
        if window?.isVisible == true, let windowScreen = window?.screen {
            return windowScreen
        }
        if let preferredDisplayScreen, NSScreen.screens.contains(where: { $0 === preferredDisplayScreen }) {
            return preferredDisplayScreen
        }
        return window?.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    func displayLinkTarget(for screen: NSScreen?) -> DisplayLinkTarget {
        DisplayLinkTarget(
            displayID: Self.screenDisplayID(screen),
            maxFps: max(60, screen?.maximumFramesPerSecond ?? 60)
        )
    }

    func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        activeDisplayLinkTarget = nil
    }

    func updateDisplayScreen(_ screen: NSScreen?) {
        if let screen {
            preferredDisplayScreen = screen
        } else if let windowScreen = window?.screen {
            preferredDisplayScreen = windowScreen
        }
        let targetScreen = resolveDisplayScreen(screen)
        let nextTarget = displayLinkTarget(for: targetScreen)
        if preferredFramesPerSecond != nextTarget.maxFps {
            preferredFramesPerSecond = nextTarget.maxFps
        }
        if displayLink != nil, activeDisplayLinkTarget != nextTarget {
            invalidateDisplayLink()
            startDisplayLink(on: targetScreen)
        }
    }

    func startDisplayLink(on explicitScreen: NSScreen? = nil) {
        let targetScreen = resolveDisplayScreen(explicitScreen)
        let nextTarget = displayLinkTarget(for: targetScreen)
        if preferredFramesPerSecond != nextTarget.maxFps {
            preferredFramesPerSecond = nextTarget.maxFps
        }
        if displayLink != nil {
            if activeDisplayLinkTarget == nextTarget {
                return
            }
            invalidateDisplayLink()
        }
        let link = targetScreen?.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
            ?? displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        let maxFps = Float(nextTarget.maxFps)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: maxFps, preferred: maxFps)
        link.add(to: .main, forMode: .common)
        displayLink = link
        activeDisplayLinkTarget = nextTarget
        lastFrameTime = CACurrentMediaTime()
    }

    @discardableResult
    func stopDisplayLinkIfIdle(allowPendingFolderEnd: Bool = false) -> Bool {
        let pageSettled = abs(store.targetPage - currentPageOffset) < 0.0008
        let dragInteractionActive = didDrag && draggedAppID != nil
        if pageSettled
            && !isPanningPage
            && !animatingPresentation
            && contentTransitionPhase == .idle
            && !isFolderTransitionActive
            && !isPreparingFolderOpen
            && (!pendingFolderTransitionEnd || allowPendingFolderEnd)
            && !isAppearanceCrossfadeActive
            && pendingTargetAppearance == nil
            && !isReorderAnimationActive
            && !dragInteractionActive
            && dragReleaseAnimation == nil
            && dragHoverProgress < 0.001
            && iconRevealStartedAt.isEmpty
            && !canvasMotionIsActive
        {
            invalidateDisplayLink()
            if abs(store.pageOffset - currentPageOffset) > 0.0001 {
                store.pageOffset = currentPageOffset
            }
            if let presentationTimeTrace {
                presentationTimeTrace.recordIdle(
                    at: CACurrentMediaTime(),
                    refresh: presentationTraceRefreshInfo()
                )
            }
            return true
        }
        return false
    }

    private func presentationTraceRefreshInfo() -> MetalPresentationTimeTrace.RefreshInfo {
        let screen = resolveDisplayScreen(nil)
        let displayMaximumFramesPerSecond = activeDisplayLinkTarget?.maxFps
            ?? max(60, screen?.maximumFramesPerSecond ?? 60)
        return MetalPresentationTimeTrace.RefreshInfo(
            requestedFramesPerSecond: preferredFramesPerSecond,
            displayMaximumFramesPerSecond: displayMaximumFramesPerSecond
        )
    }

    @inline(__always)
    private func attachPresentationTimeTrace(to drawable: MTLDrawable) {
        guard let presentationTimeTrace else { return }
        presentationTimeTrace.attach(
            to: drawable,
            refresh: presentationTraceRefreshInfo(),
            presentsWithTransaction: presentsWithTransaction
        )
    }

    func retryUnavailableFrame(waitingForCloseFrame: Bool = false) {
        if waitingForCloseFrame {
            scheduleFolderCloseSettleWatchdog(generation: folderTransitionGeneration)
        }
        let closeRetryScheduled = folderCloseRetry.isScheduled
        guard !firstFrameWaiters.isEmpty || pendingFolderTransitionEnd || closeRetryScheduled else { return }
        if closeRetryScheduled, firstFrameWaiters.isEmpty,
           !store.isPageGestureActive, !isInteractivePresentationActive {
            // Failed frames cannot finish the fade. Poll at display rate while
            // an intermediate appearance can still be drawn.
            let needsIntermediateAppearanceFrame = activeAppearanceCrossfade.map { fade in
                CACurrentMediaTime() < fade.startTime + fade.duration
            } ?? false
            if waitingForCloseFrame, !animatingPresentation, !isPanningPage, !needsIntermediateAppearanceFrame {
                // The closing morph is settled, but its page/canvas state still
                // belongs to the folder. Pause without syncing it to the root.
                invalidateDisplayLink()
                return
            }
            if stopDisplayLinkIfIdle(allowPendingFolderEnd: true) {
                return
            }
        }
        startDisplayLink()
        needsDisplay = true
    }

    @objc func displayLinkFired(_ link: CADisplayLink) {
        submittedMorphThisRefresh = false
        if isPanningPage {
            // Sample the live pointer so coalesced mouse-drag events cannot
            // leave the grid a frame behind the cursor.
            syncPagePanToMouse()
        } else if let point = syncDragPointToMouse() {
            if store.openedFolderID != nil {
                updateFolderDrag(at: point)
            } else {
                updateReorderDestination(at: point)
            }
        }
        tickEdgePageTurn(now: CACurrentMediaTime())
        needsDisplay = true
    }


    @objc func storeChanged() {
        if isDragCancelledByLayout {
            discardCancelledDrag()
        }
        // Page changes and other @Published values can emit several store-change
        // notifications for one input event. Only invalidate a completed plan
        // when data that affects icon resources actually changed.
        if !store.isPageGestureActive {
            let catalogChanged = lastCatalogSignature?.matches(store.apps) != true
            let foldersChanged = lastResourceFolders != store.folders
            if catalogChanged || foldersChanged {
                resourcePrewarmSignature = nil
                cachedResidentTextAtlasItems = nil
                folderAppInfoCache.removeAll()
            }
            let currentNames = Dictionary(
                store.apps.map { ($0.id, $0.name) },
                uniquingKeysWith: { _, latest in latest }
            )
            if lastAppDisplayNames.isEmpty {
                lastAppDisplayNames = currentNames
            } else if currentNames != lastAppDisplayNames {
                lastAppDisplayNames = currentNames
                cancelTextAtlasBuild()
                lastTextSignature = nil
                cachedResidentTextAtlasItems = nil
                folderAppInfoCache.removeAll()
                func updatingAppNames(_ items: [LaunchpadItem]) -> [LaunchpadItem] {
                    items.map { item in
                        guard case .app(let app) = item,
                              let updated = store.app(withID: app.id) else { return item }
                        return .app(updated)
                    }
                }
                displayedItems = updatingAppNames(displayedItems)
                if let pending = pendingDisplayItems {
                    pendingDisplayItems = updatingAppNames(pending)
                }
                if store.openedFolderID != nil,
                   IconRenderQuality.current == .quality,
                   folderTransition == nil,
                   !isAppearanceCrossfadeActive,
                   pendingTargetAppearance == nil,
                   !isHiddenSwapchainReleased {
                    syncFolderDepthBackdropIfNeeded()
                }
            }
            scheduleResourcePrewarmingIfNeeded(prune: true)
        }
        // A catalog update during first-page bake must not present a rest-pose
        // frame. That drawable would flash at full opacity before fly-in.
        guard !isHoldingPresentationPrime else { return }
        guard store.presentation != .hidden || window?.isVisible == true else { return }
        startDisplayLink()
        needsDisplay = true
    }

    @objc func settingsChanged() {
        invalidateSharedRootDocument()
        if IconRenderQuality.current != lastRenderQuality {
            applyRenderQualityChange()
            return
        }
        needsDisplay = true
        if store.presentation != .hidden || window?.isVisible == true {
            startDisplayLink()
        }
    }

    @objc func renderQualityChanged() {
        applyRenderQualityChange()
    }

    @objc func iconTexturesUpdated() {
        invalidateSharedRootDocument()
        guard !isHoldingPresentationPrime, !isHiddenSwapchainReleased else { return }
        if pendingTargetAppearance != nil {
            checkAndStartAppearanceCrossfadeIfNeeded(now: CACurrentMediaTime())
        }
        // Background bakes finished — paint without doing work on this path.
        if store.openedFolderID != nil, IconRenderQuality.current == .quality, folderTransition == nil, !isAppearanceCrossfadeActive, pendingTargetAppearance == nil {
            syncFolderDepthBackdropIfNeeded()
        }
        needsDisplay = true
        startDisplayLink()
    }

    private func visibleCustomIconAppIDs() -> Set<String> {
        var ids = Set<String>()
        let (visibleApps, folderPreviewApps) = currentVisibleAppInfos()
        ids.formUnion(visibleApps.map(\.id))
        ids.formUnion(folderPreviewApps.map(\.id))
        if let openedID = store.openedFolderID, let folder = store.folder(withID: openedID) {
            ids.formUnion(folder.appIDs)
        }
        for item in displayedItems {
            switch item {
            case .app(let app):
                ids.insert(app.id)
            case .folder(let folder):
                ids.formUnion(store.folder(withID: folder.id)?.appIDs ?? folder.appIDs)
            }
        }
        return ids
    }

    @objc func customIconsChanged(_ notification: Notification) {
        verticalGridBatch = nil
        let isGlobalChange = notification.userInfo == nil
        if isGlobalChange {
            iconTextures.clear()
            AppIconImageProvider.shared.clear()
            FolderPreviewCompositeCache.shared.clear()
        } else {
            let bundleID = (notification.userInfo?["bundleIdentifier"] as? String) ?? ""
            let appID = (notification.userInfo?["appID"] as? String) ?? ""
            var matchingApps: [AppInfo] = []
            var seen = Set<String>()
            if !bundleID.isEmpty {
                for app in store.apps where app.bundleIdentifier == bundleID {
                    if seen.insert(app.id).inserted {
                        matchingApps.append(app)
                    }
                }
            }
            if !appID.isEmpty, let app = store.app(withID: appID), seen.insert(app.id).inserted {
                matchingApps.append(app)
            }
            if matchingApps.isEmpty, !appID.isEmpty {
                iconTextures.invalidate(for: appID)
            }
            let visibleIDs = visibleCustomIconAppIDs()
            let usesLazyLoading = IconRenderQuality.current.usesLazyTextureLoading
            for app in matchingApps {
                AppIconImageProvider.shared.invalidate(for: app)
                FolderPreviewCompositeCache.shared.invalidate(for: app.id)
                let forceBake = !usesLazyLoading || visibleIDs.contains(app.id)
                iconTextures.refreshCustomIcon(for: app, forceBake: forceBake)
            }
        }
        resourcePrewarmSignature = nil
        if store.openedFolderID != nil, IconRenderQuality.current == .quality, folderTransition == nil, !isAppearanceCrossfadeActive, pendingTargetAppearance == nil, !isHiddenSwapchainReleased {
            syncFolderDepthBackdropIfNeeded()
        }
        if isGlobalChange, !isHiddenSwapchainReleased, window?.isVisible == true {
            scheduleResourcePrewarmingIfNeeded(prune: IconRenderQuality.current.usesLazyTextureLoading)
        }
        guard !isHiddenSwapchainReleased, window?.isVisible == true else { return }
        needsDisplay = true
        startDisplayLink()
    }

    func clearFolderOverlayState() {
        cancelDeferredFolderPlateUpdates()
        _ = folderCoordinator?.updateFolderPlates([], backdropAlpha: 0)
        folderCoordinator?.updateFolderTitleTransition(nil)
    }

    /// Drop GPU caches and rebuild off the main thread so Settings stays responsive.
    func applyRenderQualityChange() {
        verticalGridBatch = nil
        invalidateSharedRootDocument()
        let quality = IconRenderQuality.current
        if quality == lastRenderQuality, store.isApplyingRenderQuality {
            return
        }
        lastRenderQuality = quality
        store.setApplyingRenderQuality(true)
        suppressLazyIconReveal = true
        applyDrawableConfiguration(for: quality)

        pauseResourcePrewarming()
        iconTextures.resetForRenderQualityChange()
        FolderPreviewCompositeCache.shared.clear()
        cancelTextAtlasBuild()
        textAtlas.clear()
        lastTextSignature = nil
        cachedResidentTextAtlasItems = nil
        folderAppInfoCache.removeAll()
        iconsMissingTexture.removeAll(keepingCapacity: true)
        iconRevealStartedAt.removeAll(keepingCapacity: true)
        lastCatalogSignature = nil
        lastResourceFolders = nil
        resourcePrewarmSignature = nil
        isResourcePrewarmingPaused = false

        if quality == .quality {
            syncFolderDepthBackdropIfNeeded()
        } else {
            folderCoordinator?.dismissFolderDepthBackdrop()
        }

        scheduleResourcePrewarmingIfNeeded(prune: true)
        if resourcePrewarmTask == nil {
            store.setApplyingRenderQuality(false)
            suppressLazyIconReveal = false
        }
        startDisplayLink()
        needsDisplay = true
    }

    @objc func clearCacheRequested() {
        verticalGridBatch = nil
        invalidateSharedRootDocument()
        pauseResourcePrewarming()
        iconTextures.clear()
        FolderPreviewCompositeCache.shared.clear()
        cancelTextAtlasBuild()
        textAtlas.clear()
        lastCatalogSignature = nil
        lastResourceFolders = nil
        lastTextSignature = nil
        cachedResidentTextAtlasItems = nil
        folderAppInfoCache.removeAll()
        clearFolderOverlayState()
        resourcePrewarmSignature = nil
        lastTextureWindowPage = -1
        isResourcePrewarmingPaused = false
        if store.openedFolderID != nil, IconRenderQuality.current == .quality {
            syncFolderDepthBackdropIfNeeded()
        }
        scheduleResourcePrewarmingIfNeeded(prune: true)
        startDisplayLink()
        needsDisplay = true
    }

    @objc func presentationChanged(_ note: Notification) {
        guard let showing = note.userInfo?["showing"] as? Bool else { return }
        let style = (note.userInfo?["animationStyle"] as? String)
            .flatMap(LaunchpadAnimationStyle.init(rawValue:))
            ?? (showing ? LaunchpadAnimationStyle.current : presentationStyle)
        presentationStyle = style
        isShowingPresentation = showing
        isFolderCloseInputLocked = false
        isMouseDownSwallowedDuringLock = false
        isRightMouseDownSwallowedDuringLock = false
        disarmFolderTransitionPresentationGate()
        stationaryDismissedAppID = showing
            ? nil
            : note.userInfo?["openingAppID"] as? String
        presentStartTime = CACurrentMediaTime()
        if showing {
            let activeAppearance = window?.effectiveAppearance ?? effectiveAppearance
            handleEffectiveAppearanceChange(activeAppearance)
            presentFrom = min(1, max(0, store.presentationProgress))
            presentTo = 1
            // Unpause immediately so resident caches can be used / topped up
            // during the open animation (do not wait until animation end).
            isResourcePrewarmingPaused = false
            if !IconRenderQuality.current.usesLazyTextureLoading {
                iconTextures.setAllowedAppIDs(nil)
            }
            scheduleResourcePrewarmingIfNeeded(
                prune: IconRenderQuality.current.usesLazyTextureLoading
            )
        } else {
            if folderTransition != nil {
                finishFolderTransition()
            } else if pendingFolderOpen != nil {
                clearTransientFolderTransitionState(clearLastFolderSource: false)
            }
            isFolderCloseInputLocked = false
            isMouseDownSwallowedDuringLock = false
            isRightMouseDownSwallowedDuringLock = false
            disarmFolderTransitionPresentationGate()
            presentFrom = min(1, max(0, store.presentationProgress))
            presentTo = 0
            pauseResourcePrewarming()
            firstFrameGeneration &+= 1
            firstFrameWaiters.removeAll(keepingCapacity: true)
            isFirstFrameCompletionScheduled = false
            isPrimingPresentationFrame = false
        }
        let fullDuration: CFTimeInterval
        if store.panelMode.isHalfScreen,
           let effectiveDuration = note.userInfo?["effectiveDuration"] as? CFTimeInterval {
            fullDuration = effectiveDuration
        } else {
            fullDuration = showing ? style.duration : style.dismissalDuration
        }
        let distance = abs(presentTo - presentFrom)
        presentDurationActive = distance <= 0.001 ? 0 : max(0.06, fullDuration * CFTimeInterval(distance))
        if presentDurationActive <= 0.0001 {
            animatingPresentation = false
            applyPresentationPhase(presentTo)
            if showing {
                store.markVisible()
                resumeResourcePrewarming()
            } else {
                releaseIconGPUResources()
            }
            needsDisplay = true
            return
        }
        animatingPresentation = true
        startDisplayLink()
        needsDisplay = true
    }

    /// On hide: reclaim memory without making the next open wait for a full re-bake.
    /// - Quality / performance: keep **all** resident icon textures (fluency first).
    /// - Low memory: keep only the **current page**, drop the rest.
    func releaseIconGPUResources() {
        hasDrawnFolderFrame = false
        presentsWithTransaction = false
        folderDrawableProvider.invalidate()
        pauseResourcePrewarming()
        resourcePrewarmTask = nil
        isResourcePrewarmingPaused = true

        let quality = IconRenderQuality.current
        if !quality.usesLazyTextureLoading {
            // Resident modes: leave the GPU cache intact so reopen is instant.
            // Only stop background work while hidden. Clear the prewarm signature
            // so an interrupted full-catalog bake can resume (cache hits are free).
            iconTextures.setAllowedAppIDs(nil)
            resourcePrewarmSignature = nil
            return
        }

        let items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        let page = max(0, Int(currentPageOffset.rounded()))
        let window = iconCacheWindow(around: page, items: items, radius: 0)
        pruneIconTextureCaches(appIDs: window.appIDs, folderIDs: window.folderIDs)
        FolderPreviewCompositeCache.shared.clear()
        lastTextureWindowPage = page

        // Low-memory mode drops labels while hidden; rebuild them off-main on
        // the next presentation.
        cancelTextAtlasBuild()
        textAtlas.clear()
        lastTextSignature = nil
        iconsMissingTexture.removeAll(keepingCapacity: true)
        iconRevealStartedAt.removeAll(keepingCapacity: true)

        // Low-memory: re-plan neighbor prewarm on next show; keep current-page cache.
        resourcePrewarmSignature = nil
        iconTextures.setHiddenForPurgeability(true)
    }

    var isHiddenSwapchainReleased = false

    func releaseHiddenSwapchain() {
        verticalGridBatch = nil
        clearSharedRootDocumentImmediately()
        cancelDeferredFolderPlateUpdates()
        scrollBlurBand = nil
        iconTextures.setHiddenForPurgeability(true)
        guard !isHiddenSwapchainReleased else { return }
        isHiddenSwapchainReleased = true
        autoResizeDrawable = false
        let minimal = CGSize(width: 1, height: 1)
        drawableSize = minimal
        (layer as? CAMetalLayer)?.drawableSize = minimal
        _ = clearDrawableIfAvailable()
    }

    func restoreSwapchainIfNeeded(for screen: NSScreen? = nil) {
        if iconTextures.restoreNonVolatileChunks() {
            resourcePrewarmSignature = nil
        }
        guard isHiddenSwapchainReleased else { return }
        isHiddenSwapchainReleased = false
        autoResizeDrawable = true
        let scale = max(
            1,
            screen?.backingScaleFactor
                ?? window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2.0
        )
        let targetSize = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
        drawableSize = targetSize
        (layer as? CAMetalLayer)?.drawableSize = targetSize
    }

    func applyPresentationPhase(_ phase: CGFloat) {
        let progress = min(1, max(0, phase))
        presentationPhase = progress
        let fastDismissAlpha = pow(progress, 1.3)
        switch presentationStyle {
        case .fly:
            // The per-icon flight currently resolves at internal time 0.87.
            // Stretch that useful range across the full presentation duration so
            // the exact reverse starts moving immediately instead of idling first.
            iconEntranceProgress = progress >= 0.999 ? 1 : progress * 0.87
            contentAlpha = isShowingPresentation ? 1 : fastDismissAlpha
            contentScale = 1
            contentOffsetY = 0
        case .classic:
            iconEntranceProgress = 1
            let eased = 1 - pow(1 - progress, 3)
            contentAlpha = isShowingPresentation ? eased : fastDismissAlpha
            contentScale = ClassicPresentationTransform.scale(
                progress: progress,
                showing: isShowingPresentation
            )
            contentOffsetY = 0
        case .zoom:
            iconEntranceProgress = 1
            contentAlpha = isShowingPresentation ? 1 : fastDismissAlpha
            contentScale = 1
            contentOffsetY = 0
        case .fade:
            let eased = 1 - pow(1 - progress, 3)
            iconEntranceProgress = 1
            // Fade dismissal is applied once to the composited NSPanel so the
            // wallpaper and all content share an identical opacity curve.
            // The half-screen window fades as one unit, including its first grid frame.
            contentAlpha = isShowingPresentation && !store.isHalfScreenMode ? eased : 1
            contentScale = 1
            contentOffsetY = 0
        case .none:
            iconEntranceProgress = 1
            contentAlpha = 1
            contentScale = 1
            contentOffsetY = 0
        }
        store.presentationProgress = progress
    }

    func prepareForInteractivePresentation(style: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current, initialProgress: CGFloat = 0.0) {
        presentationStyle = style
        if store.isHalfScreenMode {
            iconTextures.configure(for: GridLayoutPreset.current)
            resumeResourcePrewarming()
        }
        if displayedItems.isEmpty, !store.activeDisplayItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }
        applyInteractivePresentationProgress(initialProgress)
    }

    func prepareForInteractiveDismiss(style: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current) {
        presentationStyle = style
    }

    func applyInteractivePresentationProgress(_ progress: CGFloat) {
        let p = min(1, max(0, progress))
        isInteractivePresentationActive = true
        if !isInteractiveFinishing {
            animatingPresentation = false
        }
        isPrimingPresentationFrame = false
        isShowingPresentation = true
        presentationPhase = p
        store.presentationProgress = p

        if store.isHalfScreenMode {
            // The panel controls opacity and scale for the entire gesture.
            iconEntranceProgress = 1
            contentAlpha = 1
            contentScale = 1
            contentOffsetY = 0
            needsDisplay = true
            return
        }
        switch presentationStyle {
        case .fly:
            iconEntranceProgress = p >= 0.999 ? 1 : p * 0.87
            contentAlpha = p
            contentScale = 1.0
            contentOffsetY = 0
        case .classic:
            iconEntranceProgress = 1
            contentAlpha = p
            contentScale = ClassicPresentationTransform.scale(
                progress: p,
                showing: true
            )
            contentOffsetY = 0
        case .zoom:
            iconEntranceProgress = 1
            contentAlpha = p
            contentScale = 1.0 + 0.12 * (1.0 - p)
            contentOffsetY = 0
        case .fade:
            iconEntranceProgress = 1
            contentAlpha = p
            contentScale = 1.0
            contentOffsetY = 0
        case .none:
            iconEntranceProgress = 1
            contentAlpha = p >= 0.5 ? 1 : 0
            contentScale = 1.0
            contentOffsetY = 0
        }
        needsDisplay = true
    }

    func resetInteractivePresentationState() {
        animatingPresentation = false
        isInteractiveFinishing = false
        isInteractivePresentationActive = false
        interactivePresentationUpdate = nil
        interactivePresentationCompletion = nil
        isFolderCloseInputLocked = false
        isMouseDownSwallowedDuringLock = false
        isRightMouseDownSwallowedDuringLock = false
        disarmFolderTransitionPresentationGate()
        invalidateDisplayLink()
    }

    func clearTransientFolderTransitionState(clearLastFolderSource: Bool) {
        folderTransition = nil
        pendingFolderOpen = nil
        pendingFolderMotionCompositeEnd = false
        folderCoordinator?.endFolderMotionComposite()
        settlingFolderPreviewSeeds = nil
        folderTransitionGeneration &+= 1
        pendingFolderTransitionEnd = false
        pendingFolderTransitionGeneration = folderTransitionGeneration
        disarmFolderTransitionPresentationGate()
        hasDrawnFolderFrame = false
        presentsWithTransaction = false
        folderDrawableProvider.invalidate()
        isFolderCloseInputLocked = false
        isMouseDownSwallowedDuringLock = false
        isRightMouseDownSwallowedDuringLock = false
        store.setFolderTransitionActive(false)
        if clearLastFolderSource {
            lastFolderSource = nil
        }
        previousSubmittedFrameWasAnimating = false
    }

    func resetForHiddenState() {
        cancelDeferredFolderPlateUpdates()
        if DockDragStateRules.shouldClearExternalStateForHidden(
            isExternalDockDragActive: isExternalDockDragActive
        ) {
            clearExternalDockDragState(notifyDelegate: true)
        }
        resetInteractivePresentationState()
        if GridLayoutPreset.current.isInfiniteCanvas, let snapshot = lastFolderSource {
            let rootItems = store.isSearching ? store.launchpadItems : store.displayItems
            restoreRootCanvas(snapshot, items: rootItems)
        }
        clearTransientFolderTransitionState(clearLastFolderSource: true)
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        pendingDisplayItems = nil
        currentFolderTitleState = nil
        previousSubmittedFrameWasAnimating = false
        if draggedAppID != nil || didDrag || store.isDragSessionActive {
            discardCancelledDrag()
        }
        dragReleaseAnimation = nil
        multiReleaseStartedAt = nil
        isPanningPage = false
        isSpacePanning = false
        isMouseDown = false
    }

    func syncDisplayedStateToStoreImmediately() {
        let open = store.openedFolderID != nil && !store.isSearching
        let targetFolderID = open ? store.openedFolderID : nil
        let rootCanvasSnapshot = !open ? lastFolderSource : nil
        clearTransientFolderTransitionState(clearLastFolderSource: !open)
        let items = store.activeDisplayItems
        displayedItems = items
        displayedFolderID = targetFolderID
        let signature: AppListSignature
        if let existing = lastDisplaySignature, existing.matches(items) {
            signature = existing
        } else {
            signature = AppListSignature(items: items)
            lastDisplaySignature = signature
        }
        pendingDisplayItems = nil
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        currentPageOffset = store.pageOffset
        frozenPageOffset = store.pageOffset
        if isReorderAnimationActive || !visualSlotsMatchCurrentLayout(for: items, displayedFolderID: targetFolderID) {
            resetReorderVisualSlots(to: items, displaySignature: signature)
        }
        if !open {
            currentFolderTitleState = nil
            folderCoordinator?.updateFolderTitleTransition(nil)
            if GridLayoutPreset.current.isInfiniteCanvas, let snapshot = rootCanvasSnapshot {
                restoreRootCanvas(snapshot, items: items)
            }
        }
        if !iconsMissingTexture.isEmpty || !iconRevealStartedAt.isEmpty {
            for item in items {
                iconsMissingTexture.remove(item.id)
                iconRevealStartedAt.removeValue(forKey: item.id)
            }
        }
    }

    func cancelInteractiveFinishing() {
        animatingPresentation = false
        isInteractiveFinishing = false
        interactivePresentationUpdate = nil
        interactivePresentationCompletion = nil
    }

    func animateInteractivePresentation(
        from start: CGFloat,
        to target: CGFloat,
        duration: CFTimeInterval,
        onUpdate: @escaping (CGFloat) -> Void,
        completion: @escaping () -> Void
    ) {
        presentFrom = start
        presentTo = target
        presentStartTime = CACurrentMediaTime()
        presentDurationActive = max(0.08, duration)
        animatingPresentation = true
        isInteractiveFinishing = true
        interactivePresentationUpdate = onUpdate
        interactivePresentationCompletion = completion
        startDisplayLink()
        needsDisplay = true
    }

    /// True while wallpaper is up and Metal must stay hidden until a phase-0
    /// start frame (with first-page textures) has been submitted.
    var isHoldingPresentationPrime: Bool {
        isPrimingPresentationFrame && firstFrameWaiters.isEmpty
    }

    /// Stop background baking and display-link draws so first-page icons are
    /// not painted at rest while the wallpaper is already on screen.
    func beginPresentationHold() {
        pauseResourcePrewarming()
        isResourcePrewarmingPaused = true
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        canvasEdgePanVelocity = .zero
        isSpaceKeyDown = false
        isSpacePanning = false
        isMouseDown = false
        updateSpaceCursor()
        invalidateDisplayLink()
    }

    /// Submit the icon layer's presentation-start frame while the window already
    /// shows its cached wallpaper. Icon timing starts after the first page of
    /// textures is resident and the GPU completes that start frame.
    func submitFirstPresentationFrame(
        style: LaunchpadAnimationStyle,
        completion: @escaping () -> Void
    ) {
        animatingPresentation = false
        isShowingPresentation = true
        firstFrameGeneration &+= 1
        isFirstFrameCompletionScheduled = false
        isPrimingPresentationFrame = true
        presentationStyle = style
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        canvasEdgePanVelocity = .zero
        isSpaceKeyDown = false
        isSpacePanning = false
        isMouseDown = false
        updateSpaceCursor()
        applyPresentationPhase(0)
        beginPresentationHold()

        if store.isHalfScreenMode {
            iconTextures.configure(for: GridLayoutPreset.current)
        }
        if isFirstPageReady() {
            firstFrameWaiters.append(completion)
            beginPrimedPresentationDraw()
            return
        }

        firstPagePrepareTask?.cancel()
        firstPagePrepareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.store.waitUntilLoaded()
            guard !Task.isCancelled, self.isPrimingPresentationFrame else { return }
            if self.store.isHalfScreenMode {
                self.syncDisplayedStateToStoreImmediately()
            }
            await self.prepareFirstPageIcons()
            guard !Task.isCancelled,
                  self.isPrimingPresentationFrame,
                  self.store.presentation == .presenting else { return }
            // Re-assert the transparent start pose. Catalog updates during the
            // wait must not leak a rest-pose frame into the reveal.
            self.applyPresentationPhase(0)
            self.firstFrameWaiters.append(completion)
            self.beginPrimedPresentationDraw()
        }
    }

    func beginPrimedPresentationDraw() {
        applyPresentationPhase(0)
        isResourcePrewarmingPaused = false
        if !IconRenderQuality.current.usesLazyTextureLoading {
            iconTextures.setAllowedAppIDs(nil)
        }
        scheduleResourcePrewarmingIfNeeded(prune: IconRenderQuality.current.usesLazyTextureLoading)
        if store.isHalfScreenMode {
            // Only the encoded grid can release the window fade.
            draw()
        } else {
            clearDrawableIfAvailable()
        }
        startDisplayLink()
        needsDisplay = true
    }

    /// A blocking acquisition keeps the original first-frame, last-frame and
    /// idle behavior. Intermediate animation frames only take a slot they can
    /// acquire immediately so a busy GPU never stalls their display link.
    private func acquireFrameResources(blocking: Bool) -> FrameResources? {
        if blocking {
            let frameSlot = inFlightFrames[nextFrameIndex]
            guard frameSlot.availability.wait(
                timeout: .now() + .milliseconds(150)
            ) == .success else {
                return nil
            }
            nextFrameIndex = (nextFrameIndex + 1) % inFlightFrameCount
            return frameSlot
        }

        for offset in 0..<inFlightFrameCount {
            let index = (nextFrameIndex + offset) % inFlightFrameCount
            let frameSlot = inFlightFrames[index]
            if frameSlot.availability.wait(timeout: .now()) == .success {
                nextFrameIndex = (index + 1) % inFlightFrameCount
                return frameSlot
            }
        }
        return nil
    }

    // MARK: Draw

    func draw(in view: MTKView) {
        autoreleasepool {
            renderFrame(in: view)
        }
    }

    func renderFrame(in view: MTKView) {
        guard !isHiddenSwapchainReleased else { return }
        // Wallpaper is already up. Do not encode a rest-pose grid until the
        // phase-0 start frame is the one first-frame waiters will reveal.
        if isHoldingPresentationPrime {
            if clearDrawableIfAvailable() {
                clearFolderOverlayState()
            }
            return
        }

        // Layout / render-quality changes need a matching raster size. Clears
        // the previous cache when the pixel edge length changes.
        let framePreset = GridLayoutPreset.current
        let quality = IconRenderQuality.current
        iconTextures.configure(for: framePreset)

        // If apps just arrived, populate the grid immediately (no empty first open).
        if displayedItems.isEmpty, !store.activeDisplayItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
            lastTextSignature = nil
        }

        noteDisplayChangeIfNeeded()
        synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)

        if store.openedFolderID != nil, !store.isSearching, folderTransition == nil, pendingFolderOpen == nil, quality == .quality, folderCoordinator?.isDepthBackdropActive != true, folderCoordinator?.isDepthBackdropBaking != true, folderCoordinator?.isDepthBackdropFailed != true {
            syncFolderDepthBackdropIfNeeded()
        }

        if quality.usesLazyTextureLoading {
            if !isFolderTransitionActive && !isPreparingFolderOpen {
                // Low-memory: also react to search/folder list identity, not just page.
                let destPage = max(
                    0,
                    Int((store.isPageGestureActive ? store.pageOffset : store.targetPage).rounded())
                )
                let pageSettled = !store.isPageGestureActive
                    && abs(currentPageOffset - store.targetPage) < 0.02
                let displaySignature = AppListSignature(items: displayedItems)
                let displayChanged = resourcePrewarmSignature?.display != displaySignature
                if lastCatalogSignature?.matches(store.apps) != true || displayChanged {
                    scheduleResourcePrewarmingIfNeeded(around: destPage, prune: true)
                } else if pageSettled {
                    let page = max(0, Int(store.targetPage.rounded()))
                    if page != lastTextureWindowPage
                        || iconTextures.cachedTextureCount > (store.pageCapacity * 3 + 8) {
                        scheduleResourcePrewarmingIfNeeded(around: page, prune: true)
                    }
                } else if !store.isSearching || store.usesVerticalGrid, destPage != resourcePrewarmSignature?.page {
                    scheduleResourcePrewarmingIfNeeded(around: destPage, prune: false)
                }
            }
        } else {
            // Quality / performance: keep full-catalog residency for smooth paging.
            scheduleResourcePrewarmingIfNeeded()
        }

        // Text atlas: resident modes keep labels for the full item list;
        // low-memory bakes the visible page ± 1 (same window as icons).
        let scale = windowScale
        let labelItems: [LaunchpadItem]
        if quality.usesLazyTextureLoading {
            if let transition = folderTransition {
                labelItems = transition.rootItems + transition.folderItems
            } else if store.isSearching && !store.usesVerticalGrid {
                let searchCap = max(store.pageCapacity * 6, 48)
                labelItems = Array(displayedItems.prefix(searchCap))
            } else {
                let labelPage = max(0, Int((store.usesVerticalGrid ? store.pageOffset : currentPageOffset).rounded()))
                labelItems = itemsForPages(around: labelPage, radius: 1, in: displayedItems)
            }
        } else {
            // Keep every app + folder title resident so opening/closing a
            // folder does not rebuild the quality atlas on the fade-in frame.
            labelItems = residentTextAtlasItems()
        }
        let labelApps: [AppInfo]
        if !quality.usesLazyTextureLoading, let resident = cachedResidentLabelApps {
            labelApps = resident
        } else {
            labelApps = textAtlasApps(for: labelItems)
            if !quality.usesLazyTextureLoading { cachedResidentLabelApps = labelApps }
        }
        let options = textAtlasOptions
        if lastTextSignature?.matches(labelApps, scale: scale, options: options) != true {
            scheduleTextAtlasRebuildIfNeeded(
                apps: labelApps,
                scale: scale,
                options: options
            )
        }

        if updateSharedRootDocument() { return }
        if shouldSkipFallbackFrameForPendingSharedRoot() { return }

        // A drawable callback and a store notification can both wake the
        // same display interval. Keep the first successful morph submission.
        if store.isHalfScreenMode, isFolderTransitionActive, hasDrawnFolderFrame,
           submittedMorphThisRefresh, displayLink != nil, firstFrameWaiters.isEmpty { return }

        if isPreparingFolderOpen && firstFrameWaiters.isEmpty {
            startDisplayLink()
            return
        }

        let finishesBeforeDrawing = folderTransition.map {
            $0.hasDrawnSettledFrame && evaluateSettledFolderTransition($0, now: CACurrentMediaTime()).shouldFinish
        } ?? false
        let drawingMorph = isFolderTransitionActive && !finishesBeforeDrawing
        var isSettlingDesktop = (pendingFolderTransitionEnd || finishesBeforeDrawing) && store.openedFolderID == nil
        let finishesMotionComposite = finishesBeforeDrawing
            && folderCoordinator?.hasMotionComposite == true
        var isSynchronized = drawingMorph || isSettlingDesktop || needsSynchronizedRootPresentation
            || pendingFolderMotionCompositeEnd || finishesMotionComposite
        if presentsWithTransaction != isSynchronized {
            presentsWithTransaction = isSynchronized
        }
        // Avoid building frame storage when the layer cannot supply a drawable.
        // Acquire the drawable first so that any WindowServer / swapchain wait
        // occurs before sampling the animation timeline and advancing motion physics.
        guard let target = frameTarget(drawingMorph: drawingMorph),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: target.passDescriptor) else {
            retryUnavailableFrame(
                waitingForCloseFrame: finishesBeforeDrawing
                    && folderTransition?.direction == .closing
                    && store.openedFolderID == nil
            )
            return
        }

        // Advance the transition only when its matching Metal frame can be encoded.
        if finishesBeforeDrawing {
            finishFolderTransition()
            startDisplayLink()
        }
        let drawable = target.drawable
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrameTime, 1.0 / 240.0), 1.0 / 30.0)
        lastFrameTime = now

        if pendingTargetAppearance != nil {
            checkAndStartAppearanceCrossfadeIfNeeded(now: now)
        }
        if let crossfade = activeAppearanceCrossfade {
            guard crossfade.generation == pendingAppearanceGeneration else {
                activeAppearanceCrossfade = nil
                encoder.endEncoding()
                return
            }
            let elapsed = now - crossfade.startTime
            let rawT = min(1.0, max(0.0, elapsed / crossfade.duration))
            appearanceCrossfadeProgress = crossfade.fromProgress + (1.0 - crossfade.fromProgress) * CGFloat(rawT)
            onAppearanceCrossfadeProgress?(appearanceCrossfadeProgress, crossfade.fromAppearance, crossfade.toAppearance)
            if rawT >= 1.0 {
                appearanceCrossfadeProgress = 1.0
                activeAppearanceCrossfade = nil
                lastEffectiveAppearanceName = crossfade.toAppearance.name
                iconTextures.commitAppearanceChange(crossfade.toAppearance)
                AppIconImageProvider.shared.commitAppearanceChange(crossfade.toAppearance)
                onAppearanceCrossfadeCompleted?(crossfade.toAppearance)
                syncFolderDepthBackdropIfNeeded()
                scheduleLazyResourcePrewarming(
                    around: max(0, Int(store.pageOffset.rounded())),
                    prune: true
                )
                appearanceCrossfadeProgress = 0.0
            }
        }

        tickContentTransition(now: now)
        let reachedSettledFolderFrame = tickFolderTransition(now: now)
        isSettlingDesktop = pendingFolderTransitionEnd && (store.openedFolderID == nil)
        isSynchronized = isFolderTransitionActive || isSettlingDesktop || needsSynchronizedRootPresentation
            || pendingFolderMotionCompositeEnd
        if presentsWithTransaction != isSynchronized {
            presentsWithTransaction = isSynchronized
        }
        tickDragVisualAnimations(now: now, dt: dt)
        synchronizeReorderVisualSlots(with: displayedItems)
        tickReorderAnimation(dt: dt)
        tickCanvasMotion(now: now, dt: CGFloat(dt))

        if contentTransitionPhase != .fadingOut,
           !isFolderTransitionActive,
           !isPreparingFolderOpen,
           (displayedFolderID != nil || !GridLayoutPreset.current.isInfiniteCanvas) {
            let pageTarget = store.isPageGestureActive ? store.pageOffset : store.targetPage
            if store.isPageGestureActive || store.usesVerticalGrid {
                // Trackpad/pan must follow 1:1. A spring here lags noisy deltas
                // and the grid looks like it is shaking.
                currentPageOffset = pageTarget
            } else {
                let distance = pageTarget - currentPageOffset
                if abs(distance) > 0.0005 {
                    currentPageOffset += distance * (1.0 - exp(-dt * pageSpringResponse))
                } else {
                    currentPageOffset = pageTarget
                }
            }
        }

        if animatingPresentation {
            let t = min(1, max(0, (now - presentStartTime) / presentDurationActive))
            if isInteractiveFinishing {
                let easedT = CGFloat(1.0 - pow(1.0 - t, 3))
                let phase = presentFrom + (presentTo - presentFrom) * easedT
                applyInteractivePresentationProgress(phase)
                interactivePresentationUpdate?(phase)
            } else {
                let phase = presentFrom + (presentTo - presentFrom) * CGFloat(t)
                applyPresentationPhase(phase)
            }
            if t >= 1 {
                animatingPresentation = false
                let wasInteractive = isInteractiveFinishing
                isInteractiveFinishing = false
                if wasInteractive {
                    applyInteractivePresentationProgress(presentTo)
                    interactivePresentationUpdate?(presentTo)
                    if presentTo >= 0.999 {
                        isInteractivePresentationActive = false
                    }
                } else {
                    applyPresentationPhase(presentTo)
                }
                let comp = interactivePresentationCompletion
                interactivePresentationUpdate = nil
                interactivePresentationCompletion = nil
                if let comp {
                    if presentTo >= 0.999 {
                        resumeResourcePrewarming()
                    } else if presentTo <= 0.001 {
                        releaseIconGPUResources()
                    }
                    DispatchQueue.main.async {
                        comp()
                    }
                } else if isShowingPresentation {
                    store.markVisible()
                    resumeResourcePrewarming()
                } else {
                    // Panel closed — free GPU icon textures so RSS does not stay elevated.
                    releaseIconGPUResources()
                    clearFolderOverlayState()
                    isInteractivePresentationActive = false
                }
            }
        }

        // Never stick at zero alpha while the panel is on-screen.
        // Skip during the transparent prime frame — forcing alpha to 1 here
        // would reveal settled icons and then replay the open animation.
        // Only rescue alpha when the store presentation state is .visible.
        if !isPrimingPresentationFrame,
           !animatingPresentation,
           !isInteractivePresentationActive,
           store.presentation == .visible,
           contentAlpha < 0.01,
           window?.isVisible == true {
            contentAlpha = 1
            contentScale = 1
            contentOffsetY = 0
        }
        let presentAlpha = Float(max(contentAlpha, 0))
        let gridAlpha = presentAlpha * max(contentTransitionAlpha, 0)
        guard gridAlpha > 0.001 else {
            encoder.endEncoding()
            clearFolderOverlayState()
            // A folder/search swap ends fade-out at alpha 0 in the same
            // draw. Clearing here blanks the layer until the next atlas
            // rebuild finishes — quality text bake made that a long hitch.
            if contentTransitionPhase == .idle, !isFolderTransitionActive {
                presentClearFrame(drawable, commandBuffer: commandBuffer)
                if previousSubmittedFrameWasAnimating {
                    previousSubmittedFrameWasAnimating = isAnimationFrameActive
                }
                stopDisplayLinkIfIdle()
            } else {
                startDisplayLink()
                needsDisplay = true
            }
            return
        }

        let requiresAtomicHandoff = needsSynchronizedRootPresentation
            || pendingFolderTransitionEnd
            || pendingFolderMotionCompositeEnd
            || (isFolderTransitionActive && !hasDrawnFolderFrame)
        let canUseNonblockingFrameSlot = isAnimationFrameActive
            && previousSubmittedFrameWasAnimating
            && !requiresAtomicHandoff
        guard let frameSlot = acquireFrameResources(
            blocking: !canUseNonblockingFrameSlot
        ) else {
            encoder.endEncoding()
            startDisplayLink()
            needsDisplay = true
            return
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let midX = bounds.midX
        let midY = bounds.height * 0.5
        let pageOffset = contentTransitionPhase == .fadingOut || isFolderTransitionActive || isPreparingFolderOpen
            ? frozenPageOffset
            : currentPageOffset

        // Reuse CPU scratch capacity and only replace GPU storage when a slot must
        // grow. Typical frames perform no heap or Metal buffer allocation here.
        iconDrawTextures.removeAll(keepingCapacity: true)
        iconDrawNextTextures.removeAll(keepingCapacity: true)
        iconSprites.removeAll(keepingCapacity: true)
        if iconSprites.capacity == 0 {
            let maximumVisibleSprites = framePreset.isInfiniteCanvas
                ? displayedItems.count * 2 + 1
                : metrics.layoutCapacity * 3 + 1
            iconDrawTextures.reserveCapacity(maximumVisibleSprites)
            iconDrawNextTextures.reserveCapacity(maximumVisibleSprites)
            iconSprites.reserveCapacity(maximumVisibleSprites)
            textSprites.reserveCapacity(maximumVisibleSprites)
        }
        while labelsBySheet.count < textAtlas.sheets.count {
            var sheet: [SpriteInstance] = []
            sheet.reserveCapacity(metrics.layoutCapacity * 3)
            labelsBySheet.append(sheet)
        }
        for sheet in labelsBySheet.indices {
            labelsBySheet[sheet].removeAll(keepingCapacity: true)
        }

        var folderPlates: [FolderPlateModel] = []
        if isSynchronized {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
        }
        if pendingFolderMotionCompositeEnd {
            pendingFolderMotionCompositeEnd = false
            folderCoordinator?.endFolderMotionComposite()
        }
        if isFolderTransitionActive {
            cancelDeferredFolderPlateUpdates()
            prepareFolderTransitionBackgroundCompositeIfNeeded(now: now)
            buildFolderTransition(
                alphaScale: gridAlpha,
                now: now,
                metrics: metrics,
                midX: midX,
                midY: midY,
                iconDrawTextures: &iconDrawTextures,
                iconDrawNextTextures: &iconDrawNextTextures,
                iconSprites: &iconSprites,
                labelsBySheet: &labelsBySheet,
                folderPlates: &folderPlates
            )
        } else {
            let backdropAlpha = buildGrid(
                items: displayedItems,
                pageOffset: pageOffset,
                alphaScale: gridAlpha,
                now: now,
                metrics: metrics,
                midX: midX,
                midY: midY,
                iconDrawTextures: &iconDrawTextures,
                iconDrawNextTextures: &iconDrawNextTextures,
                iconSprites: &iconSprites,
                labelsBySheet: &labelsBySheet,
                folderPlates: &folderPlates
            )
            cancelDeferredFolderPlateUpdates()
            _ = folderCoordinator?.updateFolderPlates(folderPlates, backdropAlpha: backdropAlpha)
        }
        folderCoordinator?.updateFolderTitleTransition(currentFolderTitleState)
        refreshSelectionOverlay()
        prepareFrameResources(frameSlot)

        var uniforms = FrameUniforms(
            viewport: SIMD2(Float(bounds.width), Float(bounds.height)),
            drawable: SIMD2(Float(drawableSize.width), Float(drawableSize.height)),
            mode: SIMD2(quality.shaderQualityMode, Float(appearanceCrossfadeProgress))
        )
        bindFrameUniforms(&uniforms, on: encoder)

        let fullScissor = MTLScissorRect(
            x: 0,
            y: 0,
            width: max(1, Int(drawableSize.width)),
            height: max(1, Int(drawableSize.height))
        )
        var cardScissor: MTLScissorRect?
        if store.usesVerticalGrid, !isFolderTransitionActive, displayedFolderID == nil,
           let viewport = metrics.verticalGrid?.scrollViewport {
            let scale = drawableSize.height / max(1, bounds.height)
            let start = max(0, Int(floor(viewport.minY * scale)))
            let end = min(fullScissor.height, Int(ceil(viewport.maxY * scale)))
            if end > start {
                cardScissor = MTLScissorRect(x: 0, y: start, width: fullScissor.width, height: end - start)
            }
        } else if let cardMetrics = activeFolderCardMetricsForScissor {
            let scaleX = drawableSize.width / max(bounds.width, 1)
            let scaleY = drawableSize.height / max(bounds.height, 1)
            let sx = max(0, Int(floor(cardMetrics.cardRect.minX * scaleX)))
            let sy = max(0, Int(floor(cardMetrics.cardRect.minY * scaleY)))
            let sw = max(0, min(Int(drawableSize.width) - sx, Int(ceil(cardMetrics.cardRect.width * scaleX))))
            let sh = max(0, min(Int(drawableSize.height) - sy, Int(ceil(cardMetrics.cardRect.height * scaleY))))
            cardScissor = (sw > 0 && sh > 0) ? MTLScissorRect(x: sx, y: sy, width: sw, height: sh) : nil
        }

        encoder.setRenderPipelineState(activeIconPipeline)
        encoder.setFragmentSamplerState(iconSampler, index: 0)
        if let iconBuffer = frameSlot.iconBuffer, let device {
            let regularCount = cardScissor != nil ? min(clippedFolderIconCount, iconSprites.count) : iconSprites.count
            if let cardScissor, regularCount > 0 {
                encoder.setScissorRect(cardScissor)
            }
            encodeIconRuns(
                in: 0..<regularCount,
                textures: iconDrawTextures,
                nextTextures: iconDrawNextTextures,
                vertexBuffer: iconBuffer,
                on: encoder,
                device: device
            )
            if regularCount < iconSprites.count {
                if cardScissor != nil {
                    encoder.setScissorRect(fullScissor)
                }
                encodeIconRuns(
                    in: regularCount..<iconSprites.count,
                    textures: iconDrawTextures,
                    nextTextures: iconDrawNextTextures,
                    vertexBuffer: iconBuffer,
                    on: encoder,
                    device: device
                )
            }
        }

        if let textBuffer = frameSlot.textBuffer {
            if let cardScissor {
                encoder.setScissorRect(cardScissor)
            }
            encodeTextBatches(
                pipeline: activeTextPipeline,
                textBuffer: textBuffer,
                batches: textBatches,
                on: encoder
            )
            if cardScissor != nil {
                encoder.setScissorRect(fullScissor)
            }
        }

        encoder.endEncoding()
        renderScrollBlur(on: drawable.texture, command: commandBuffer,
                         gridHeight: metrics.verticalGrid?.gridHeight ?? 0)
        let isFirstFolderFrame = isFolderTransitionActive && !hasDrawnFolderFrame
        let halfScreenDepthActive = store.isHalfScreenMode && folderCoordinator?.isDepthBackdropActive == true
        let shouldRevealDepth = isFirstFolderFrame && halfScreenDepthActive
        let shouldSettleDepthAtomically = isSettlingDesktop && halfScreenDepthActive
        let settleGeneration = pendingFolderTransitionGeneration
        if isSettlingDesktop && !shouldSettleDepthAtomically {
            folderCoordinator?.folderTransitionWillSettle(generation: settleGeneration)
        }
        attachFirstFrameCompletion(to: commandBuffer)
        let frameSemaphore = frameSlot.availability
        commandBuffer.addCompletedHandler { _ in
            frameSemaphore.signal()
        }
        let isRootFrame = displayedFolderID == nil && store.openedFolderID == nil
        if folderTransitionPresentationGate.shouldAttachPresentedHandler(
            currentGeneration: folderTransitionGeneration,
            isTransitionActive: isFolderTransitionActive,
            isPreparingFolderOpen: isPreparingFolderOpen,
            isRootFrame: isRootFrame
        ) {
            let gen = folderTransitionGeneration
            let requiresVisibleRoot = isRootFrame && store.isHalfScreenMode
            drawable.addPresentedHandler { [weak self] presented in
                guard LaunchpadMetalView.shouldAcceptFolderPresentation(
                    presentedTime: presented.presentedTime,
                    requiresVisibleRoot: requiresVisibleRoot
                ) else {
                    // The drawable was never presented. Keep the existing
                    // low-frequency close retry alive so a later frame can
                    // deliver the real presentation callback.
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.scheduleFolderCloseSettleWatchdog(generation: gen)
                    }
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.folderTransitionPresentationGate.markPresented(
                        generation: gen,
                        currentGeneration: self.folderTransitionGeneration
                    ) else { return }
                    self.folderCloseRetry.cancel()
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.folderCoordinator?.folderTransitionDidEnd(generation: gen)
                    CATransaction.commit()
                    self.isFolderCloseInputLocked = false
                    self.stopDisplayLinkIfIdle()
                }
            }
        }
        attachPresentationTimeTrace(to: drawable)
        var didPresentSettleFrame = false
        var didPresentFrame = true
        if isSynchronized {
            commandBuffer.commit()
            if shouldRevealDepth || shouldSettleDepthAtomically {
                // The depth surface and the incoming Metal drawable must become
                // visible together. Waiting for GPU completion before changing
                // depth visibility keeps the compositor from showing a blank
                // frame while the new drawable is still in flight.
                commandBuffer.waitUntilCompleted()
                if commandBuffer.status == .completed {
                    if shouldRevealDepth {
                        folderCoordinator?.updateFolderTransitionProgress(folderTransition?.progress ?? 0)
                    }
                    if shouldSettleDepthAtomically {
                        folderCoordinator?.folderTransitionWillSettle(generation: settleGeneration)
                        didPresentSettleFrame = true
                    }
                    finishSharedRootHandoffBeforePresent()
                    drawable.present()
                } else {
                    didPresentFrame = false
                    needsDisplay = true
                    startDisplayLink()
                }
                CATransaction.commit()
            } else {
                commandBuffer.waitUntilScheduled()
                finishSharedRootHandoffBeforePresent()
                drawable.present()
                CATransaction.commit()
            }
        } else {
            finishSharedRootHandoffBeforePresent()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
        if didPresentFrame,
           reachedSettledFolderFrame,
           var transition = folderTransition,
           !transition.hasDrawnSettledFrame {
            transition.hasDrawnSettledFrame = true
            transition.settledWaitStartTime = CACurrentMediaTime()
            folderTransition = transition
        }
        let didPresentSettleFrameForPending = !shouldSettleDepthAtomically || didPresentSettleFrame
        if pendingFolderTransitionEnd && didPresentSettleFrameForPending {
            pendingFolderTransitionEnd = false
            settlingFolderPreviewSeeds = nil
        }
        if didPresentFrame {
            previousSubmittedFrameWasAnimating = isAnimationFrameActive
            if store.isHalfScreenMode {
                lastPresentedFallbackSignature = currentFallbackFrameSignature()
            } else {
                lastPresentedFallbackSignature = nil
            }
        }
        let wasFirstFolderFrame = isFolderTransitionActive && !hasDrawnFolderFrame && didPresentFrame
        hasDrawnFolderFrame = isFolderTransitionActive && didPresentFrame
        submittedMorphThisRefresh = hasDrawnFolderFrame
        // Quality already requests the next drawable in takeOrRequest.
        if wasFirstFolderFrame, !(store.isHalfScreenMode && quality == .quality),
           let surface = layer as? CAMetalLayer {
            folderDrawableProvider.prefetch(from: surface, ready: { [weak self] in
                guard let self,
                      self.store.isPresented,
                      self.window?.isVisible == true,
                      self.isFolderTransitionActive,
                      self.hasDrawnFolderFrame else { return }
                self.needsDisplay = true
                self.startDisplayLink()
            })
        }
        stopDisplayLinkIfIdle()
        if canUseSharedRootDocument,
           HalfScreenRootPresentationPolicy.allowsSharedRootScheduling(
               isResizing: folderCoordinator?.isHalfScreenResizing == true
           ),
           !isSharedRootDocumentActive, !sharedRootHandoffPending,
           sharedRootDocumentPending == nil, resourcePrewarmTask == nil, pendingTextSignature == nil,
           !currentSharedRootDocumentKey.showLabels || lastTextSignature != nil,
           sharedRootDocumentKey == nil, sharedRootDocumentFailed != currentSharedRootDocumentKey {
            // A search/animation can become eligible during this final draw.
            // Recheck once on the next turn even if the display link went idle.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.canUseSharedRootDocument, !self.isSharedRootDocumentActive else { return }
                self.needsDisplay = true
                self.startDisplayLink()
            }
        }
    }

    func frameTarget(drawingMorph: Bool) -> (drawable: CAMetalDrawable, passDescriptor: MTLRenderPassDescriptor)? {
        guard drawingMorph,
              let surface = layer as? CAMetalLayer else {
            if !isPreparingFolderOpen {
                folderDrawableProvider.invalidate()
            }
            guard let drawable = currentDrawable,
                  let passDescriptor = currentRenderPassDescriptor else { return nil }
            return (drawable, passDescriptor)
        }
        // Performance and low-memory keep the existing first-frame handoff.
        if !hasDrawnFolderFrame && IconRenderQuality.current != .quality {
            folderDrawableProvider.prefetch(from: surface, ready: { [weak self] in
                guard let self,
                      self.store.isPresented,
                      self.window?.isVisible == true,
                      self.isFolderTransitionActive,
                      self.hasDrawnFolderFrame else { return }
                self.needsDisplay = true
                self.startDisplayLink()
            })
            guard let drawable = currentDrawable,
                  let passDescriptor = currentRenderPassDescriptor else { return nil }
            return (drawable, passDescriptor)
        }
        guard let drawable = folderDrawableProvider.takeOrRequest(from: surface, ready: { [weak self] in
            guard let self,
                  self.store.isPresented,
                  self.window?.isVisible == true,
                  self.isFolderTransitionActive,
                  (IconRenderQuality.current == .quality || self.hasDrawnFolderFrame) else { return }
            self.needsDisplay = true
            self.startDisplayLink()
        }) else { return nil }
        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = drawable.texture
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].storeAction = .store
        passDescriptor.colorAttachments[0].clearColor = clearColor
        return (drawable, passDescriptor)
    }

    @discardableResult
    func clearDrawableIfAvailable() -> Bool {
        guard let drawable = currentDrawable,
              let passDescriptor = currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return false
        }
        encoder.endEncoding()
        presentClearFrame(drawable, commandBuffer: commandBuffer)
        return true
    }

    func presentClearFrame(_ drawable: CAMetalDrawable, commandBuffer: MTLCommandBuffer) {
        if presentsWithTransaction {
            presentsWithTransaction = false
        }
        attachPresentationTimeTrace(to: drawable)
        commandBuffer.present(drawable)
        // A fade presentation intentionally primes at alpha 0, so its first
        // frame takes this clear-only path. It must still complete the same
        // first-frame handshake as a frame containing sprites; otherwise the
        // panel stays on the wallpaper forever and the fade never starts.
        attachFirstFrameCompletion(to: commandBuffer)
        commandBuffer.commit()
    }

    func prepareFrameResources(_ resources: FrameResources) {
        textSprites.removeAll(keepingCapacity: true)
        textBatches.removeAll(keepingCapacity: true)
        textBatches.reserveCapacity(labelsBySheet.count)
        for (sheet, sprites) in labelsBySheet.enumerated() {
            guard !sprites.isEmpty else { continue }
            let start = textSprites.count
            textSprites.append(contentsOf: sprites)
            textBatches.append(TextBatch(sheet: sheet, range: start..<textSprites.count))
        }
        upload(
            iconSprites,
            to: &resources.iconBuffer,
            capacity: &resources.iconCapacity,
            label: "QLaunch icon instances"
        )
        upload(
            textSprites,
            to: &resources.textBuffer,
            capacity: &resources.textCapacity,
            label: "QLaunch text instances"
        )
    }

    func upload(
        _ instances: [SpriteInstance],
        to buffer: inout MTLBuffer?,
        capacity: inout Int,
        label: String
    ) {
        guard !instances.isEmpty else { return }
        let requiredLength = instances.count * MemoryLayout<SpriteInstance>.stride
        if buffer == nil || capacity < requiredLength {
            var newCapacity = max(capacity, 4_096)
            while newCapacity < requiredLength { newCapacity *= 2 }
            buffer = device?.makeBuffer(length: newCapacity, options: .storageModeShared)
            buffer?.label = label
            capacity = buffer == nil ? 0 : newCapacity
        }
        guard let buffer else { return }
        instances.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { return }
            memcpy(buffer.contents(), source, bytes.count)
        }
    }

    /// iOS-style unlock entrance: a bottom-center wave staggers each icon's
    /// flight, and every icon starts its positional rebound exactly on arrival.
    func iconEntrance(
        localIndex: Int, metrics: GridMetrics
    ) -> (
        opacity: Float,
        scale: CGFloat,
        position: CGFloat,
        horizontalOffset: CGFloat,
        verticalOffset: CGFloat
    ) {
        guard iconEntranceProgress < 0.999 else { return (1, 1, 1, 0, 0) }

        let column = CGFloat(localIndex % metrics.layoutColumns)
        let row = CGFloat(localIndex / metrics.layoutColumns)
        let centerColumn = CGFloat(metrics.layoutColumns - 1) * 0.5
        let rowProgress = row / CGFloat(max(metrics.layoutRows - 1, 1))
        let horizontalDistance = abs(column - centerColumn)
        let horizontalProgress = min(
            1,
            max(0, (horizontalDistance - 0.5) / max(centerColumn - 0.5, 0.001))
        )
        let verticalFromBottom = 1 - rowProgress
        // A weighted diamond wave produces clearly separated phase bands on
        // the 6 x 4 grid. Bottom-center is phase zero; top-outer is phase one.
        let ripplePhase = min(
            1,
            0.58 * verticalFromBottom + 0.42 * horizontalProgress
        )

        // Arrival and rebound share one per-icon clock. Earlier wave phases
        // start flying first, arrive first, and rebound immediately on arrival.
        let flightDelay = 0.32 * ripplePhase
        let flightSpan: CGFloat = 0.35
        let flight = min(
            1,
            max(0, (iconEntranceProgress - flightDelay) / flightSpan)
        )
        let opacityT = min(1, flight / 0.65)
        let opacity = 1 - pow(1 - opacityT, 3)

        // The temporary landing point contracts toward the grid center as well
        // as moving downward. Returning this offset to zero makes the rebound
        // visibly expand from the middle toward both sides.
        let horizontalDirection: CGFloat = column < centerColumn ? 1 : -1
        let landingHorizontalOffset = horizontalDirection * 12 * horizontalProgress
        let landingVerticalOffset = (18 - 13 * rowProgress) * 0.8
        let position: CGFloat
        let scale: CGFloat
        let horizontalOffset: CGFloat
        let verticalOffset: CGFloat
        if flight < 1 {
            position = 1 - pow(1 - flight, 4)
            scale = 0.72 + 0.28 * (1 - pow(1 - flight, 3))
            horizontalOffset = landingHorizontalOffset
            verticalOffset = landingVerticalOffset
        } else {
            position = 1
            let reboundStart = flightDelay + flightSpan
            let reboundSpan: CGFloat = 0.2
            let tail = min(
                1,
                max(0, (iconEntranceProgress - reboundStart) / reboundSpan)
            )
            // Power ease-out keeps the velocity monotonically decreasing for the
            // entire rebound. The 1.3 exponent deliberately preserves visible
            // displacement late in the timeline instead of becoming sub-pixel
            // too early, so the slow tail can actually be perceived.
            let settled = 1 - pow(1 - tail, 1.3)
            let remainingOffset = 1 - settled
            horizontalOffset = landingHorizontalOffset * remainingOffset
            verticalOffset = landingVerticalOffset * remainingOffset
            scale = 1
        }
        return (Float(opacity), scale, position, horizontalOffset, verticalOffset)
    }

    /// Per-icon center expansion for the zoom style. Icons near the grid center
    /// use a stronger ease-out and therefore advance earlier; the curve becomes
    /// progressively slower toward the outer corners.
    func iconZoom(
        localIndex: Int, metrics: GridMetrics
    ) -> (opacity: Float, layoutScale: CGFloat, iconScale: CGFloat) {
        guard presentationStyle == .zoom, presentationPhase < 0.999 else {
            return (1, 1, 1)
        }

        let column = CGFloat(localIndex % metrics.layoutColumns)
        let row = CGFloat(localIndex / metrics.layoutColumns)
        let centerColumn = CGFloat(metrics.layoutColumns - 1) * 0.5
        let centerRow = CGFloat(metrics.layoutRows - 1) * 0.5
        let distance = hypot(column - centerColumn, row - centerRow)
        let minimumDistance = hypot(CGFloat(0.5), CGFloat(0.5))
        let maximumDistance = hypot(centerColumn, centerRow)
        let distanceProgress = min(
            1,
            max(0, (distance - minimumDistance) / max(maximumDistance - minimumDistance, 0.001))
        )

        // Mirror the fly-in mechanism: every icon owns an independent arrival
        // and rebound timeline. Exponential radial distance makes center icons
        // arrive first, while outer icons start later and move for longer.
        let exponentialStrength: CGFloat = 2.4
        let exponentialPhase = (
            exp(exponentialStrength * distanceProgress) - 1
        ) / (exp(exponentialStrength) - 1)
        let totalDuration: CGFloat = 0.62
        let elapsed = presentationPhase * totalDuration
        let expansionDelay = 0.06 * exponentialPhase
        let expansionDuration = 0.26 + 0.08 * exponentialPhase
        let arrivalTime = expansionDelay + expansionDuration
        let reboundDuration = 0.08 + 0.14 * exponentialPhase

        if elapsed < arrivalTime {
            let expansionPhase = min(
                1,
                max(0, (elapsed - expansionDelay) / expansionDuration)
            )
            let positionProgress = 1 - pow(1 - expansionPhase, 4)
            let sizeProgress = 1 - pow(1 - expansionPhase, 3)
            let opacityPhase = min(1, expansionPhase / 0.65)
            let opacity = 1 - pow(1 - opacityPhase, 3)
            return (
                Float(opacity),
                0.72 + 0.32 * positionProgress,
                0.72 + 0.28 * sizeProgress
            )
        }

        let reboundPhase = min(1, (elapsed - arrivalTime) / reboundDuration)
        // Match the fly-in rebound: a visible power ease-out that keeps enough
        // radial displacement late in the timeline for the slowdown to read.
        let settled = 1 - pow(1 - reboundPhase, 1.3)
        return (1, 1.04 - 0.04 * settled, 1)
    }

    /// Extend the center-to-icon ray until the icon is fully beyond the nearest
    /// screen edge, then interpolate back to its final grid center.
    func offscreenStart(
        for finalCenter: CGPoint,
        screenCenter: CGPoint,
        margin: CGFloat
    ) -> CGPoint {
        let dx = finalCenter.x - screenCenter.x
        let dy = finalCenter.y - screenCenter.y
        let length = max(hypot(dx, dy), 0.001)
        let ux = dx / length
        let uy = dy / length

        let xBoundary = ux >= 0 ? bounds.width + margin : -margin
        let yBoundary = uy >= 0 ? bounds.height + margin : -margin
        let tx = abs(ux) > 0.0001 ? (xBoundary - finalCenter.x) / ux : .greatestFiniteMagnitude
        let ty = abs(uy) > 0.0001 ? (yBoundary - finalCenter.y) / uy : .greatestFiniteMagnitude
        let travel = max(0, min(tx, ty))
        return CGPoint(
            x: finalCenter.x + ux * travel,
            y: finalCenter.y + uy * travel
        )
    }

    /// Fade an icon that just arrived from the low-memory async bake. Cached
    /// textures (already present on first draw) stay at full opacity.
    func lazyIconRevealAlpha(
        id: String,
        hasTexture: Bool,
        now: CFTimeInterval
    ) -> Float {
        guard IconRenderQuality.current.usesLazyTextureLoading else { return 1 }
        if isFolderTransitionActive || isAppearanceCrossfadeActive || pendingTargetAppearance != nil {
            return hasTexture ? 1 : 0
        }
        if suppressLazyIconReveal || store.isApplyingRenderQuality {
            iconRevealStartedAt.removeValue(forKey: id)
            return hasTexture ? 1 : 0
        }
        if !hasTexture {
            iconsMissingTexture.insert(id)
            iconRevealStartedAt.removeValue(forKey: id)
            return 0
        }
        if iconsMissingTexture.contains(id) {
            iconsMissingTexture.remove(id)
            iconRevealStartedAt[id] = now
        }
        guard let start = iconRevealStartedAt[id] else { return 1 }
        let t = (now - start) / iconRevealDuration
        if t >= 1 {
            iconRevealStartedAt.removeValue(forKey: id)
            return 1
        }
        let x = min(1, max(0, t))
        return Float(x * x * (3 - 2 * x))
    }

    /// Collapse consecutive icon/focus sprites sharing identical texture pairs
    /// into a single instanced draw call (via vertex buffer or inline sprites).
    func encodeIconRuns(
        in range: Range<Int>,
        textures: [MTLTexture],
        nextTextures: [MTLTexture],
        sprites: [SpriteInstance]? = nil,
        vertexBuffer: MTLBuffer? = nil,
        on encoder: MTLRenderCommandEncoder,
        device: MTLDevice
    ) {
        let stride = MemoryLayout<SpriteInstance>.stride
        var runStart = range.lowerBound
        while runStart < range.upperBound {
            let tex = textures[runStart]
            let nextTex = nextTextures.indices.contains(runStart) ? nextTextures[runStart] : tex
            var runEnd = runStart + 1
            while runEnd < range.upperBound {
                let candTex = textures[runEnd]
                let candNext = nextTextures.indices.contains(runEnd) ? nextTextures[runEnd] : candTex
                guard candTex === tex && candNext === nextTex else { break }
                runEnd += 1
            }
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentTexture(nextTex, index: 1)
            if let vertexBuffer {
                encoder.setVertexBuffer(vertexBuffer, offset: runStart * stride, index: 0)
                encoder.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: 6,
                    instanceCount: runEnd - runStart
                )
            } else if let sprites {
                encodeInstancedSprites(sprites[runStart..<runEnd], on: encoder, device: device)
            }
            runStart = runEnd
        }
    }

    func encodeTextBatches(
        pipeline: MTLRenderPipelineState,
        textBuffer: MTLBuffer,
        batches: [TextBatch],
        on encoder: MTLRenderCommandEncoder
    ) {
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentSamplerState(textSampler, index: 0)
        for batch in batches {
            guard batch.sheet < textAtlas.sheets.count else { continue }
            encoder.setVertexBuffer(
                textBuffer,
                offset: batch.range.lowerBound * MemoryLayout<SpriteInstance>.stride,
                index: 0
            )
            encoder.setFragmentTexture(textAtlas.sheets[batch.sheet], index: 0)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: batch.range.count
            )
        }
    }

    func encodeLabelSheets(
        pipeline: MTLRenderPipelineState,
        labelsBySheet: [[SpriteInstance]],
        on encoder: MTLRenderCommandEncoder,
        device: MTLDevice
    ) {
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentSamplerState(textSampler, index: 0)
        for sheetIndex in labelsBySheet.indices {
            let sheetSprites = labelsBySheet[sheetIndex]
            guard !sheetSprites.isEmpty, sheetIndex < textAtlas.sheets.count else { continue }
            encoder.setFragmentTexture(textAtlas.sheets[sheetIndex], index: 0)
            encodeInstancedSprites(sheetSprites[...], on: encoder, device: device)
        }
    }

    /// - Parameter allowCreate: `false` during interactive frames so paging never
    ///   stalls on CG→Metal uploads (those run on the icon bake queue).
    func iconTexture(
        for item: LaunchpadItem,
        appearanceName: String? = nil,
        allowFallback: Bool = true,
        allowCreate: Bool = false,
        quality: IconRenderQuality? = nil,
        pixelSize: Int? = nil,
        iconRevision: UInt64? = nil
    ) -> IconTextureSlice? {
        switch item {
        case .app(let app):
            return allowCreate
                ? iconTextures.texture(for: app, allowCreate: true)
                : iconTextures.cachedTexture(
                    for: app,
                    appearanceName: appearanceName,
                    allowFallback: allowFallback,
                    quality: quality,
                    pixelSize: pixelSize,
                    iconRevision: iconRevision
                )
        case .folder:
            return nil
        }
    }

    func bindFrameUniforms(_ uniforms: inout FrameUniforms, on encoder: MTLRenderCommandEncoder) {
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
    }

    /// Renders the root grid into an offscreen texture for the depth backdrop blur effect.
    @discardableResult
    func renderBackdropRootGrid(
        to destinationTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        excluding folderID: String,
        items: [LaunchpadItem],
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool,
        documentHeight: CGFloat? = nil,
        verticalOverscan: CGFloat = 0
    ) -> [FolderPlateModel] {
        guard let device else { return [] }
        let preset = GridLayoutPreset.current
        let rootCapacity = preset.columns * preset.exportedRows(itemCount: items.count)
        var rootStyle = GridDrawStyle(
            recedeTowardCenter: 1.0,
            extraAlpha: 1.0,
            extraIconScale: 1.0,
            suppressPerIconMotion: true,
            hiddenIDs: [folderID],
            hideLabels: false,
            overridePageCapacity: rootCapacity,
            documentHeight: documentHeight,
            verticalOverscan: verticalOverscan
        )
        if GridLayoutPreset.current.isInfiniteCanvas {
            rootStyle.restCanvas = (
                InfiniteCanvasMetrics(
                    size: bounds.size,
                    itemCount: items.count,
                    adaptsToItemCount: canvasAdaptive,
                    maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
                    safeInsets: store.safeInsets
                ),
                canvasScale,
                canvasPan
            )
        }

        var iconDrawTextures: [MTLTexture] = []
        var iconDrawNextTextures: [MTLTexture] = []
        var iconSprites: [SpriteInstance] = []
        var labelsBySheet: [[SpriteInstance]] = []
        while labelsBySheet.count < textAtlas.sheets.count {
            labelsBySheet.append([])
        }
        var folderPlates: [FolderPlateModel] = []
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let midX = bounds.midX
        let midY = bounds.height * 0.5

        _ = buildGrid(
            items: items,
            pageOffset: pageOffset,
            alphaScale: 1.0,
            now: CACurrentMediaTime(),
            metrics: metrics,
            midX: midX,
            midY: midY,
            iconDrawTextures: &iconDrawTextures,
            iconDrawNextTextures: &iconDrawNextTextures,
            iconSprites: &iconSprites,
            labelsBySheet: &labelsBySheet,
            folderPlates: &folderPlates,
            style: rootStyle
        )

        let viewportRect = CGRect(x: 0, y: -verticalOverscan, width: bounds.width,
                                  height: (documentHeight ?? bounds.height) + 2 * verticalOverscan)
        var visibleFolderPlates: [FolderPlateModel] = []
        visibleFolderPlates.reserveCapacity(folderPlates.count)
        for plate in folderPlates {
            guard !plate.id.hasPrefix("opened-folder"),
                  !plate.isIsolated,
                  plate.id != folderID,
                  plate.rect.width >= 1,
                  plate.rect.height >= 1,
                  plate.alpha > 0.005,
                  plate.rect.insetBy(dx: -32, dy: -32).intersects(viewportRect) else {
                continue
            }
            visibleFolderPlates.append(plate)
        }
        folderPlates = visibleFolderPlates
        if verticalOverscan > 0 {
            // Sprite geometry is evaluated in logical root coordinates. Only
            // drawing into the padded texture adds the top padding;
            // native folder plates retain their original viewport rectangles.
            for i in iconSprites.indices { iconSprites[i].centerSize.y += Float(verticalOverscan) }
            for sheet in labelsBySheet.indices {
                for i in labelsBySheet[sheet].indices {
                    labelsBySheet[sheet][i].centerSize.y += Float(verticalOverscan)
                }
            }
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = destinationTexture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return folderPlates }
        let qualityMode: Float = destinationTexture.pixelFormat == .rgba16Float ? 1.0 : 0.0
        var uniforms = FrameUniforms(
            viewport: SIMD2(Float(bounds.width), Float((documentHeight ?? bounds.height) + 2 * verticalOverscan)),
            drawable: SIMD2(Float(destinationTexture.width), Float(destinationTexture.height)),
            mode: SIMD2(qualityMode, 0)
        )
        bindFrameUniforms(&uniforms, on: encoder)

        // 1. Draw icons & 9-grid mini-icons (instanced per texture-array chunk)
        let iconPipeline = destinationTexture.pixelFormat == .rgba16Float ? iconPipelineFloat16 : iconPipelineUnorm8
        encoder.setRenderPipelineState(iconPipeline)
        encoder.setFragmentSamplerState(iconSampler, index: 0)
        encodeIconRuns(
            in: 0..<iconSprites.count,
            textures: iconDrawTextures,
            nextTextures: iconDrawNextTextures,
            sprites: iconSprites,
            on: encoder,
            device: device
        )

        // 2. Draw labels (instanced per atlas sheet instead of 1 draw call per label)
        let textPipeline = destinationTexture.pixelFormat == .rgba16Float ? textPipelineFloat16 : textPipelineUnorm8
        encodeLabelSheets(
            pipeline: textPipeline,
            labelsBySheet: labelsBySheet,
            on: encoder,
            device: device
        )

        encoder.endEncoding()
        // The depth backdrop keeps the exact scroll band from the outgoing
        // root. A shared scrolling document applies its own moving mask.
        if documentHeight == nil, verticalOverscan > 0, let grid = metrics.verticalGrid {
            applyScrollEdgeBlur(on: destinationTexture, command: commandBuffer,
                                intensity: ScrollEdgeBlur.intensity(offset: pageOffset, gridHeight: grid.gridHeight),
                                verticalOverscan: verticalOverscan)
        }
        return folderPlates
    }

    // Stable root scrolling has one CA document transform. The actual Metal
    // sprites/labels are rasterized once; native folder glass lives beside them
    // rather than presenting in a separate timing domain.
    private struct SharedRootDocumentKey: Equatable {
        let displayedItems: [LaunchpadItem]
        let apps: [AppInfo]
        let size: CGSize
        let safeInsets: LaunchpadSafeInsets
        let grid: HalfScreenGridConfiguration
        let layoutID: String
        let preset: String
        let quality: String
        let appearance: String
        let scale: CGFloat
        let text: TextAtlasSignature?
        let showLabels: Bool
        let iconRevision: UInt64
        let previewRevision: UInt64
        let revision: UInt64
    }

    private var sharedRootDocumentRevision: UInt64 = 0
    private var sharedRootDocumentGeneration: UInt64 = 0
    private var sharedRootDocumentKey: SharedRootDocumentKey?
    private var sharedRootDocumentPending: SharedRootDocumentKey?
    private var sharedRootDocumentFailed: SharedRootDocumentKey?
    private var sharedRootDocumentReadySince: CFTimeInterval = 0
    private struct FallbackFrameSignature: Equatable {
        let items: [LaunchpadItem]
        let apps: [AppInfo]
        let size: CGSize
        let safeInsets: LaunchpadSafeInsets
        let grid: HalfScreenGridConfiguration
        let layoutID: String
        let preset: String
        let quality: String
        let appearance: String
        let scale: CGFloat
        let text: TextAtlasSignature?
        let showLabels: Bool
        let iconRevision: UInt64
        let previewRevision: UInt64
        let pageOffset: Double
        let targetPage: Double
        let bounds: CGSize
        let contentAlpha: CGFloat
        let contentScale: CGFloat
        let contentOffsetY: CGFloat
        let presentationPhase: CGFloat
        let iconEntranceProgress: CGFloat
        let drawableSize: CGSize
    }
    private var lastPresentedFallbackSignature: FallbackFrameSignature?
    private var sharedRootHandoffPending = false
    private var sharedRootHandoffToken: UInt64 = 0
    private(set) var isSharedRootDocumentActive = false
    var hasPendingSharedRootHandoff: Bool { sharedRootHandoffPending }

    private var canUseSharedRootDocument: Bool {
        canUseRootFolderTransaction
            && folderCoordinator?.isHalfScreenResizing != true
            && IconRenderQuality.current != .lowMemory
            && !GridLayoutPreset.current.isInfiniteCanvas
            && !animatingPresentation && !isAppearanceCrossfadeActive && pendingTargetAppearance == nil
            && iconEntranceProgress >= 0.999 && !isMouseDown && !isPanningPage
            && selectedItemIDs.isEmpty && !store.isKeyboardNavigationActive
            && marqueeStart == nil && iconRevealStartedAt.isEmpty
            && !store.isApplyingRenderQuality
            && !store.activeDisplayItems.isEmpty && store.verticalLimit > 0
            && lastDisplaySignature?.matches(store.activeDisplayItems) == true
    }

    private var currentSharedRootDocumentKey: SharedRootDocumentKey {
        SharedRootDocumentKey(
            displayedItems: store.activeDisplayItems, apps: store.apps, size: bounds.size,
            safeInsets: store.safeInsets, grid: store.halfScreenGridConfiguration,
            layoutID: store.layoutSelectorID, preset: GridLayoutPreset.current.rawValue,
            quality: IconRenderQuality.current.rawValue, appearance: effectiveAppearance.name.rawValue,
            scale: window?.backingScaleFactor ?? windowScale, text: lastTextSignature,
            showLabels: UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true,
            iconRevision: CustomIconStore.shared.globalRevision,
            previewRevision: AppIconImageProvider.shared.cacheVersion, revision: sharedRootDocumentRevision
        )
    }

    func invalidateSharedRootDocument() {
        sharedRootDocumentRevision &+= 1
        sharedRootDocumentGeneration &+= 1
        sharedRootDocumentFailed = nil
        lastPresentedFallbackSignature = nil
        if !isSharedRootDocumentActive && !sharedRootHandoffPending {
            sharedRootDocumentKey = nil
            folderCoordinator?.discardSharedRootDocument()
        }
    }

    private func clearSharedRootDocumentImmediately() {
        sharedRootDocumentGeneration &+= 1
        sharedRootHandoffToken &+= 1
        lastPresentedFallbackSignature = nil
        isSharedRootDocumentActive = false
        sharedRootHandoffPending = false
        sharedRootDocumentKey = nil
        sharedRootDocumentFailed = nil
        folderCoordinator?.setSharedRootDocumentVisible(false)
        folderCoordinator?.discardSharedRootDocument()
    }

    /// Keep the shared canvas visible until a direct fallback drawable is
    /// available, then swap both surfaces inside the same CA transaction.
    private func beginSharedRootHandoff() {
        guard isSharedRootDocumentActive else { return }
        isSharedRootDocumentActive = false
        sharedRootHandoffPending = true
        sharedRootHandoffToken &+= 1
    }

    private func finishSharedRootHandoffBeforePresent() {
        guard sharedRootHandoffPending else { return }
        finishSharedRootHandoff(token: sharedRootHandoffToken)
    }

    private func finishSharedRootHandoff(token: UInt64) {
        guard sharedRootHandoffPending, sharedRootHandoffToken == token else { return }
        sharedRootHandoffPending = false
        folderCoordinator?.setSharedRootDocumentVisible(false)
        if sharedRootDocumentKey != currentSharedRootDocumentKey {
            sharedRootDocumentKey = nil
            folderCoordinator?.discardSharedRootDocument()
        }
    }

    /// Re-open eligibility after a resize gesture ends. Geometry changes
    /// already invalidated any stale document; this just wakes the renderer so
    /// a fresh shared document can be built for the final size.
    func resumeSharedRootDocumentAfterResize() {
        sharedRootDocumentFailed = nil
        guard store.isPresented, window?.isVisible == true else { return }
        needsDisplay = true
        startDisplayLink()
    }

    private func currentFallbackFrameSignature() -> FallbackFrameSignature {
        FallbackFrameSignature(
            items: store.activeDisplayItems,
            apps: store.apps,
            size: bounds.size,
            safeInsets: store.safeInsets,
            grid: store.halfScreenGridConfiguration,
            layoutID: store.layoutSelectorID,
            preset: GridLayoutPreset.current.rawValue,
            quality: IconRenderQuality.current.rawValue,
            appearance: effectiveAppearance.name.rawValue,
            scale: window?.backingScaleFactor ?? windowScale,
            text: lastTextSignature,
            showLabels: UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true,
            iconRevision: CustomIconStore.shared.globalRevision,
            previewRevision: AppIconImageProvider.shared.cacheVersion,
            pageOffset: currentPageOffset,
            targetPage: store.targetPage,
            bounds: bounds.size,
            contentAlpha: contentAlpha,
            contentScale: contentScale,
            contentOffsetY: contentOffsetY,
            presentationPhase: presentationPhase,
            iconEntranceProgress: iconEntranceProgress,
            drawableSize: drawableSize
        )
    }

    /// While an async shared-root document is being built, another draw for the
    /// exact same static fallback state would only burn a drawable/swapchain
    /// slot and delay the main-thread install of the document. Keep the already
    /// presented fallback frame on screen instead.
    private func shouldSkipFallbackFrameForPendingSharedRoot() -> Bool {
        guard sharedRootDocumentPending != nil,
              canUseSharedRootDocument,
              let previous = lastPresentedFallbackSignature else { return false }
        return previous == currentFallbackFrameSignature()
    }

    /// Returns true while the cached document owns the stable root grid.
    private func updateSharedRootDocument() -> Bool {
        guard canUseSharedRootDocument else {
            beginSharedRootHandoff()
            return false
        }
        guard !sharedRootHandoffPending else { return false }
        let key = currentSharedRootDocumentKey
        if isSharedRootDocumentActive {
            guard sharedRootDocumentKey == key else {
                beginSharedRootHandoff()
                return false
            }
            currentPageOffset = store.targetPage
            folderCoordinator?.updateSharedRootDocumentOffset(currentPageOffset)
            currentFolderTitleState = nil
            folderCoordinator?.updateFolderTitleTransition(nil)
            stopDisplayLinkIfIdle()
            return true
        }

        if sharedRootDocumentKey == key {
            if folderCoordinator?.sharedRootDocumentReady() == true {
                cancelDeferredFolderPlateUpdates()
                currentPageOffset = store.targetPage
                folderCoordinator?.updateSharedRootDocumentOffset(currentPageOffset)
                folderCoordinator?.setSharedRootDocumentVisible(true)
                isSharedRootDocumentActive = true
                currentFolderTitleState = nil
                folderCoordinator?.updateFolderTitleTransition(nil)
                stopDisplayLinkIfIdle()
                return true
            }
            // A native preview can need a short asynchronous image load.
            if CACurrentMediaTime() - sharedRootDocumentReadySince < 0.35 {
                startDisplayLink()
                needsDisplay = true
            } else {
                sharedRootDocumentFailed = key
                sharedRootDocumentKey = nil
                folderCoordinator?.discardSharedRootDocument()
            }
            return false
        }
        if sharedRootDocumentKey != nil {
            sharedRootDocumentKey = nil
            folderCoordinator?.discardSharedRootDocument()
        }
        guard HalfScreenRootPresentationPolicy.allowsSharedRootScheduling(
            isResizing: folderCoordinator?.isHalfScreenResizing == true
        ) else { return false }
        guard sharedRootDocumentPending == nil, sharedRootDocumentFailed != key,
              resourcePrewarmTask == nil, pendingTextSignature == nil,
              !key.showLabels || lastTextSignature != nil else { return false }
        scheduleSharedRootDocument(key: key)
        return false
    }

    private func scheduleSharedRootDocument(key: SharedRootDocumentKey) {
        guard HalfScreenRootPresentationPolicy.allowsSharedRootScheduling(
            isResizing: folderCoordinator?.isHalfScreenResizing == true
        ) else { return }
        guard let device, let grid = GridMetrics(size: bounds.size, safeInsets: store.safeInsets).verticalGrid else { return }
        let height = bounds.height + CGFloat(store.verticalLimit) * grid.gridHeight
        let scale = key.scale
        let widthPixels = Int(ceil(bounds.width * scale))
        let heightPixels = Int(ceil(height * scale))
        let quality = IconRenderQuality.current
        let format: MTLPixelFormat = quality.usesUnorm8Drawable ? .bgra8Unorm : .rgba16Float
        let bytesPerPixel = format == .rgba16Float ? 8 : 4
        // Limit this first unified path to a small resident document. Larger
        // documents and low-memory mode keep the existing direct renderer.
        guard SharedRootDocumentBudget.permits(widthPixels: widthPixels, heightPixels: heightPixels,
                                               documentHeight: height, viewportHeight: bounds.height,
                                               bytesPerPixel: bytesPerPixel) else {
            sharedRootDocumentFailed = key
            return
        }
        let pixelSize = Int(grid.configuration.iconPointSize * quality.rasterScale)
        let revisions = CustomIconStore.shared.revisionSnapshot()
        guard displayedItems.allSatisfy({ item in
            guard case .app(let app) = item else { return true }
            return iconTextures.cachedTexture(
                for: app, allowFallback: false, quality: quality, pixelSize: pixelSize,
                iconRevision: revisions.revision(for: app.id, bundleIdentifier: app.bundleIdentifier)
            ) != nil
        }) else { sharedRootDocumentFailed = key; return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
            width: widthPixels, height: heightPixels, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: desc), let command = commandQueue.makeCommandBuffer() else {
            sharedRootDocumentFailed = key
            return
        }
        sharedRootDocumentPending = key
        sharedRootDocumentGeneration &+= 1
        let generation = sharedRootDocumentGeneration
        let plates = renderBackdropRootGrid(to: texture, commandBuffer: command,
            excluding: "", items: displayedItems, pageOffset: 0,
            canvasScale: 1, canvasPan: .zero, canvasAdaptive: false, documentHeight: CGFloat(heightPixels) / scale)
        let space = CGColorSpace(name: format == .rgba16Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3)!
        let context = scrollBlurContext
        let capturedTexture = texture
        command.addCompletedHandler { [weak self] completed in
            let succeeded = completed.status == .completed
            DispatchQueue.global(qos: .userInitiated).async {
                let cg: CGImage? = autoreleasepool {
                    guard succeeded, let image = CIImage(mtlTexture: capturedTexture, options: [.colorSpace: space]) else { return nil }
                    return context.createCGImage(image.oriented(.downMirrored), from: image.extent,
                        format: format == .rgba16Float ? .RGBAh : .RGBA8, colorSpace: space)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.sharedRootDocumentPending = nil
                    self.lastPresentedFallbackSignature = nil
                    guard self.sharedRootDocumentGeneration == generation else {
                        if self.store.isPresented, self.window?.isVisible == true {
                            self.needsDisplay = true
                            self.startDisplayLink()
                        }
                        return
                    }
                    guard self.canUseSharedRootDocument, self.currentSharedRootDocumentKey == key else { return }
                    guard let cg else {
                        self.sharedRootDocumentFailed = key
                        return
                    }
                    self.folderCoordinator?.installSharedRootDocument(cg, plates: plates, height: height)
                    self.sharedRootDocumentKey = key
                    self.sharedRootDocumentReadySince = CACurrentMediaTime()
                    self.needsDisplay = true
                    self.startDisplayLink()
                }
            }
        }
        command.commit()
    }

    private func encodeInstancedSprites(
        _ sprites: ArraySlice<SpriteInstance>,
        on encoder: MTLRenderCommandEncoder,
        device: MTLDevice
    ) {
        let count = sprites.count
        guard count > 0 else { return }
        let byteLength = count * MemoryLayout<SpriteInstance>.stride
        if byteLength <= 4096 {
            sprites.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                encoder.setVertexBytes(base, length: byteLength, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
        } else if let buffer = sprites.withUnsafeBytes({ raw -> MTLBuffer? in
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: byteLength, options: .storageModeShared)
        }) {
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
        }
    }

    struct IconPresentationPose {
        let center: CGPoint
        let finalCenter: CGPoint
        let landingCenter: CGPoint
        let zoom: (opacity: Float, layoutScale: CGFloat, iconScale: CGFloat)
        let entrance: (opacity: Float, scale: CGFloat, position: CGFloat, horizontalOffset: CGFloat, verticalOffset: CGFloat)
    }

    func applyPresentationTransform(
        to restCenter: CGPoint,
        metrics: GridMetrics,
        localIndex: Int,
        midX: CGFloat,
        midY: CGFloat,
        offscreenIconSize: CGFloat,
        applyScaleAndOffset: Bool,
        applyMotion: Bool,
        openingAppOpacity: Float? = nil
    ) -> IconPresentationPose {
        var c = restCenter
        let zoom: (opacity: Float, layoutScale: CGFloat, iconScale: CGFloat) = applyMotion
            ? iconZoom(localIndex: localIndex, metrics: metrics)
            : (1, 1, 1)
        if applyScaleAndOffset, presentationStyle == .zoom, presentationPhase < 0.999 {
            c.x = midX + (c.x - midX) * zoom.layoutScale
            c.y = midY + (c.y - midY) * zoom.layoutScale
        }
        if applyScaleAndOffset, abs(contentScale - 1) > 0.0001 {
            c.x = midX + (c.x - midX) * contentScale
            c.y = midY + (c.y - midY) * contentScale
        }
        if applyScaleAndOffset, contentOffsetY != 0 {
            c.y += contentOffsetY
        }
        let entrance: (opacity: Float, scale: CGFloat, position: CGFloat, horizontalOffset: CGFloat, verticalOffset: CGFloat)
        if let openingAppOpacity {
            entrance = (openingAppOpacity, 1, 1, 0, 0)
        } else if applyMotion {
            entrance = iconEntrance(localIndex: localIndex, metrics: metrics)
        } else {
            entrance = (1, 1, 1, 0, 0)
        }
        let finalCenter = c
        let landingCenter = CGPoint(
            x: finalCenter.x + entrance.horizontalOffset,
            y: finalCenter.y + entrance.verticalOffset
        )
        if abs(entrance.position - 1) > 0.0001 {
            let start = offscreenStart(
                for: finalCenter,
                screenCenter: CGPoint(x: midX, y: midY),
                margin: offscreenIconSize * 0.65
            )
            c.x = start.x + (landingCenter.x - start.x) * entrance.position
            c.y = start.y + (landingCenter.y - start.y) * entrance.position
        } else {
            c = landingCenter
        }
        return IconPresentationPose(
            center: c,
            finalCenter: finalCenter,
            landingCenter: landingCenter,
            zoom: zoom,
            entrance: entrance
        )
    }

    func gridPageItemsSlice(
        from items: [LaunchpadItem],
        page: Int,
        capacity: Int,
        useCustomPaging: Bool
    ) -> ArraySlice<LaunchpadItem> {
        if useCustomPaging {
            return store.rootItems(onPage: page)[...]
        }
        let start = page * capacity
        let end = min(start + capacity, items.count)
        guard start < end else { return [] }
        return items[start..<end]
    }

    struct EvaluatedGridItemPose {
        let restCenter: CGPoint
        let canvasItemScale: CGFloat
        let pose: IconPresentationPose
    }

    func evaluateGridItemPose(
        itemID: String,
        slotIndex: Int,
        localIndex: Int,
        pageOffset: Double,
        now: CFTimeInterval,
        metrics: GridMetrics,
        midX: CGFloat,
        midY: CGFloat,
        activeCardMetrics: FolderCardMetrics? = nil,
        restCanvas: (metrics: InfiniteCanvasMetrics, scale: CGFloat, pan: CGPoint)? = nil,
        canvasMetrics: InfiniteCanvasMetrics? = nil,
        draggedCenterOverride: CGPoint? = nil,
        applyScaleAndOffset: Bool,
        applyMotion: Bool,
        openingAppOpacity: Float? = nil,
        ignoreVisualSlot: Bool = false
    ) -> EvaluatedGridItemPose {
        let visualIndex = ignoreVisualSlot
            ? Double(slotIndex)
            : (reorderVisualSlots[itemID] ?? Double(slotIndex))
        let restCenter: CGPoint
        let canvasItemScale: CGFloat
        if let cardMetrics = activeCardMetrics {
            restCenter = cardMetrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset)
            canvasItemScale = 1
        } else if let rest = restCanvas {
            restCenter = rest.metrics.screenCenter(
                globalIndex: visualIndex,
                scale: rest.scale,
                pan: rest.pan
            )
            canvasItemScale = rest.scale
        } else if let canvasMetrics {
            let canvasTransform = canvasVisualTransform(globalIndex: visualIndex, now: now, metrics: canvasMetrics)
            restCenter = canvasTransform.center
            canvasItemScale = canvasTransform.scale
        } else {
            restCenter = metrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset)
            canvasItemScale = 1
        }
        let pose = applyPresentationTransform(
            to: draggedCenterOverride ?? restCenter,
            metrics: metrics,
            localIndex: localIndex,
            midX: midX,
            midY: midY,
            offscreenIconSize: metrics.iconSize * canvasItemScale,
            applyScaleAndOffset: applyScaleAndOffset,
            applyMotion: applyMotion,
            openingAppOpacity: openingAppOpacity
        )
        return EvaluatedGridItemPose(
            restCenter: restCenter,
            canvasItemScale: canvasItemScale,
            pose: pose
        )
    }

    private func resolvedFolderPlate(
        itemID: String,
        folder: AppFolder,
        center: CGPoint,
        drawnAlpha: Float,
        itemScale: CGFloat,
        baseIconSize: CGFloat,
        viewport: CGRect,
        releaseScale: CGFloat,
        isDragged: Bool,
        dockScale: CGFloat,
        isIsolated: Bool,
        style: GridDrawStyle,
        hoverProgress: CGFloat
    ) -> FolderPlateModel? {
        let isHoverVisualTarget = dragHoverVisualTargetID == itemID
            && draggedAppID != itemID
        let targetScale = isHoverVisualTarget ? 1 + 0.08 * hoverProgress : 1
        let iconSize = baseIconSize * itemScale * targetScale * releaseScale
            * (isDragged ? dockScale : 1)
        let padSize = iconSize * 0.8125
        let padRect = CGRect(
            x: center.x - padSize * 0.5,
            y: center.y - padSize * 0.5,
            width: padSize,
            height: padSize
        )
        guard !style.omitsBackgroundFolderPlates,
              isIsolated || padRect.insetBy(dx: -32, dy: -32).intersects(viewport) else {
            return nil
        }
        let currentFolder = store.folder(withID: folder.id) ?? folder
        let members = currentFolder.appIDs.compactMap { store.app(withID: $0) }
        let isFolderHoverTarget = isHoverVisualTarget
            || itemID == dragHoverTargetID
            || itemID == groupingCandidateID
        return FolderPlateModel(
            id: itemID,
            rect: padRect,
            alpha: drawnAlpha,
            members: members,
            previewVisible: true,
            iconSize: iconSize,
            incomingDropAppID: isFolderHoverTarget ? draggedAppID : nil,
            isIsolated: isIsolated,
            reusesExistingPresentation: style.reusesFolderPresentation && !isIsolated
        )
    }

    func buildGrid(
        items: [LaunchpadItem],
        pageOffset: Double,
        alphaScale: Float,
        now: CFTimeInterval,
        metrics: GridMetrics,
        midX: CGFloat,
        midY: CGFloat,
        iconDrawTextures: inout [MTLTexture],
        iconDrawNextTextures: inout [MTLTexture],
        iconSprites: inout [SpriteInstance],
        labelsBySheet: inout [[SpriteInstance]],
        folderPlates: inout [FolderPlateModel],
        style: GridDrawStyle = GridDrawStyle()
    ) -> Float {
        guard !items.isEmpty, alphaScale > 0.001 else { return 0 }
        let isOpenedFolder = displayedFolderID != nil && store.openedFolderID != nil && pendingFolderOpen == nil && style.hiddenIDs.isEmpty
        let activeCardMetrics: FolderCardMetrics? = if isOpenedFolder {
            FolderCardMetrics(boundsSize: bounds.size, safeInsets: store.safeInsets, itemCount: items.count)
        } else {
            nil
        }
        if let cardMetrics = activeCardMetrics, let folderID = store.openedFolderID {
            folderPlates.append(
                FolderPlateModel(
                    id: "opened-folder-" + folderID,
                    rect: cardMetrics.cardRect,
                    alpha: alphaScale,
                    members: [],
                    previewVisible: false,
                    iconSize: 0,
                    customCornerRadius: cardMetrics.cardCornerRadius
                )
            )
            let folderName = store.folder(withID: folderID)?.name ?? ""
            currentFolderTitleState = FolderTitleTransitionState(
                folderID: folderID,
                folderName: folderName,
                center: CGPoint(x: cardMetrics.titleRect.midX, y: cardMetrics.titleRect.midY),
                scale: 1.0,
                alpha: CGFloat(alphaScale * 0.95),
                targetRect: cardMetrics.titleRect,
                isFullyOpen: true
            )
        } else if folderTransition == nil {
            currentFolderTitleState = nil
        }

        let preset = GridLayoutPreset.current
        let renderQuality = IconRenderQuality.current
        let vertical = preset == .halfScreen && store.isHalfScreenMode ? metrics.verticalGrid : nil
        let iconPixelSize = vertical.map { Int($0.configuration.iconPointSize * renderQuality.rasterScale) }
            ?? preset.iconPixelSize(for: renderQuality)
        let infiniteCanvas = preset.isInfiniteCanvas && activeCardMetrics == nil
        let useCustomPaging = (vertical != nil ? store.layoutMode.isUser : store.isRootCustomPaging)
            && !isOpenedFolder && !infiniteCanvas && !store.isSearching
        let cap = if let cardMetrics = activeCardMetrics {
            cardMetrics.pageCapacity
        } else if infiniteCanvas {
            max(items.count, 1)
        } else if let override = style.overridePageCapacity {
            override
        } else if store.openedFolderID == nil {
            vertical?.pageCapacity ?? store.pageCapacity
        } else {
            preset.columns * preset.exportedRows(itemCount: items.count)
        }
        let pages = if infiniteCanvas {
            1
        } else if useCustomPaging {
            max(1, vertical == nil ? store.rootPageCount : store.activeRootPages.count)
        } else {
            max(1, Int(ceil(Double(items.count) / Double(cap))))
        }
        let canvasMetrics = infiniteCanvas
            ? infiniteCanvasMetrics(itemCount: items.count)
            : nil
        // During a root/folder or search view swap, the only animated property
        // is the shared view opacity. Do not let page-edge fading, icon entrance,
        // zoom, or content scaling modulate individual sprites at the same time.
        let viewTransitionActive = contentTransitionPhase != .idle
            || style.suppressPerIconMotion
        let center = Int(pageOffset.rounded())
        // Avoid lazy-loading adjacent pages while the entrance animation is live.
        // The background prewarmer resumes as soon as presentation completes.
        let entranceActive = iconEntranceProgress < 0.999 && !viewTransitionActive
        var first = infiniteCanvas ? 0 : (entranceActive ? center : max(0, center - 1))
        var last = infiniteCanvas ? 0 : (entranceActive ? center : min(pages - 1, center + 1))
        // Keep the dragged item alive even if the pointer has auto-paged more
        // than one page away from its current catalog slot.
        if let draggedAppID,
           let draggedIndex = items.firstIndex(where: { $0.id == draggedAppID }) {
            let draggedPage = if useCustomPaging {
                store.rootGridPosition(for: draggedAppID)?.page ?? (draggedIndex / cap)
            } else {
                draggedIndex / cap
            }
            first = min(first, draggedPage)
            last = max(last, draggedPage)
        }
        if let returningID = dragReleaseAnimation?.itemID,
           let returningIndex = items.firstIndex(where: { $0.id == returningID }) {
            let returningPage = if useCustomPaging {
                store.rootGridPosition(for: returningID)?.page ?? (returningIndex / cap)
            } else {
                returningIndex / cap
            }
            first = min(first, returningPage)
            last = max(last, returningPage)
        }
        first = max(0, min(first, pages - 1))
        last = max(first, min(pages - 1, last))
        if style.documentHeight != nil { first = 0; last = pages - 1 }
        if style.verticalOverscan > 0, let grid = metrics.verticalGrid {
            // Overscan may expose one more logical page beyond the normal
            // viewport neighbors, especially on small windows.
            let extraPages = Int(ceil(style.verticalOverscan / max(grid.gridHeight, 1)))
            first = max(0, first - extraPages)
            last = min(pages - 1, last + extraPages)
        }
        let showLabels = UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true
        if let vertical, alphaScale == 1, !style.onlyFolderPlates,
           !renderQuality.usesLazyTextureLoading,
           iconDrawTextures.isEmpty, iconDrawNextTextures.isEmpty, iconSprites.isEmpty,
           canBatchVerticalGrid(style: style),
           let batch = verticalBatch(items: items, pages: first...last, capacity: cap,
                                     custom: useCustomPaging, quality: renderQuality, pixelSize: iconPixelSize) {
            iconDrawTextures.append(contentsOf: batch.textures)
            iconDrawNextTextures.append(contentsOf: batch.textures)
            batch.draw(grid: vertical, pageOffset: pageOffset, viewport: CGRect(origin: .zero, size: bounds.size),
                       pixelsPerPoint: pixelsPerPoint, showLabels: showLabels, iconSprites: &iconSprites,
                       labelsBySheet: &labelsBySheet, folderPlates: &folderPlates)
            clippedFolderIconCount = iconSprites.count
            activeFolderCardMetricsForScissor = nil
            return 0
        }
        let customIconRevisions = CustomIconStore.shared.revisionSnapshot()
        // Full-image UV for per-icon textures.
        let fullUV = SIMD4<Float>(0, 0, 1, 1)
        let viewportRect = CGRect(x: 0, y: -style.verticalOverscan, width: bounds.width,
                                  height: (style.documentHeight ?? bounds.height) + 2 * style.verticalOverscan)
        let hoverProgress = smoothstep(dragHoverProgress)
        let collapseProgress: CGFloat = multiDragStartedAt.map {
            smoothstep(min(1, CGFloat((now - $0) / 0.18)))
        } ?? 0
        let expandProgress: CGFloat = multiReleaseStartedAt.map {
            smoothstep(min(1, CGFloat((now - $0) / dragReleaseDuration)))
        } ?? 1
        let dragSourceItemID: String? = dragSource.flatMap {
            displayedItems.indices.contains($0) ? displayedItems[$0].id : nil
        }
        let dockApproach: (progress: CGFloat, scale: CGFloat, labelAlpha: Float) =
            (didDrag && draggedAppID != nil)
                ? dockApproachVisualState(metrics: metrics)
                : (progress: 0, scale: 1, labelAlpha: 1)
        let effectiveDraggedCenter = CGPoint(
            x: dragPoint.x - dragGrabOffset.x * (1 - dockApproach.progress),
            y: dragPoint.y - dragGrabOffset.y * (1 - dockApproach.progress)
        )
        var focusSprites: [SpriteInstance] = []
        var draggedIconDraw: (texture: MTLTexture, nextTexture: MTLTexture, sprite: SpriteInstance)?
        let pileAnchorID = draggedAppID ?? dragReleaseAnimation?.itemID
        var pileLayerIDs: [String] = []
        if !selectedItemIDs.isEmpty {
            pileLayerIDs.reserveCapacity(3)
            for item in items where selectedItemIDs.contains(item.id) && item.id != pileAnchorID {
                pileLayerIDs.append(item.id)
                if pileLayerIDs.count == 3 { break }
            }
        }
        var pileIconDraws: [(layer: Int, texture: MTLTexture, nextTexture: MTLTexture, sprite: SpriteInstance)] = []

        for page in first...last {
            let pageItems = gridPageItemsSlice(
                from: items,
                page: page,
                capacity: cap,
                useCustomPaging: useCustomPaging
            )
            guard !pageItems.isEmpty else { continue }
            for (local, item) in pageItems.enumerated() {
                let slotIndex = page * cap + local
                let itemID = item.id
                if style.hiddenIDs.contains(itemID) { continue }
                let app: AppInfo? = if case .app(let value) = item { value } else { nil }
                let folder: AppFolder? = if case .folder(let value) = item { value } else { nil }
                let isOpeningAppTarget = !isShowingPresentation
                    && stationaryDismissedAppID == app?.id
                let isReturning = dragReleaseAnimation?.itemID == itemID
                let isExpandingSibling = multiReleaseStartedAt != nil
                    && selectedItemIDs.contains(itemID)
                    && dragReleaseAnimation?.itemID != itemID
                let isReturningOrExpanding = isReturning || isExpandingSibling
                let isDragged = didDrag
                    && contentTransitionPhase == .idle
                    && draggedAppID == itemID
                let isCollapsedSibling = didDrag && selectedItemIDs.count > 1
                    && selectedItemIDs.contains(itemID) && draggedAppID != itemID
                // The launched app remains at its exact final position and size.
                // Its extra fifth-power fade combines with the shared cubic fade,
                // producing a fast eighth-power disappearance near the start.
                let evaluated = evaluateGridItemPose(
                    itemID: itemID,
                    slotIndex: slotIndex,
                    localIndex: infiniteCanvas ? local % 16 : local,
                    pageOffset: pageOffset,
                    now: now,
                    metrics: metrics,
                    midX: midX,
                    midY: midY,
                    activeCardMetrics: activeCardMetrics,
                    restCanvas: style.restCanvas,
                    canvasMetrics: canvasMetrics,
                    draggedCenterOverride: isDragged ? effectiveDraggedCenter : nil,
                    applyScaleAndOffset: !viewTransitionActive,
                    applyMotion: !viewTransitionActive && !isOpeningAppTarget,
                    openingAppOpacity: isOpeningAppTarget ? Float(pow(presentationPhase, 5)) : nil,
                    ignoreVisualSlot: isReturningOrExpanding
                )
                let canvasItemScale = evaluated.canvasItemScale
                let pose = evaluated.pose
                let zoom = pose.zoom
                let entrance = pose.entrance
                let finalCenter = pose.finalCenter
                var c = pose.center
                var releaseScale: CGFloat = 1
                var releaseLabelAlpha: Float = 1
                if let release = dragReleaseAnimation, isReturning {
                    let elapsed = CACurrentMediaTime() - release.startTime
                    let raw = CGFloat(elapsed / dragReleaseDuration)
                    let progress = smoothstep(raw)
                    c.x = release.from.x + (finalCenter.x - release.from.x) * progress
                    c.y = release.from.y + (finalCenter.y - release.from.y) * progress
                    releaseScale = release.fromScale + (1 - release.fromScale) * progress
                    if release.fadeLabel {
                        releaseLabelAlpha = Float(progress)
                    }
                }
                if style.recedeTowardCenter < 0.999 {
                    c.x = midX + (c.x - midX) * style.recedeTowardCenter
                    c.y = midY + (c.y - midY) * style.recedeTowardCenter
                }
                if isCollapsedSibling, let started = multiDragStartedAt {
                    let progress = smoothstep(min(1, CGFloat((now - started) / 0.18)))
                    let anchor = draggedItemCenter
                    c.x += (anchor.x - c.x) * progress
                    c.y += (anchor.y - c.y) * progress
                }
                if isExpandingSibling, let started = multiReleaseStartedAt {
                    let remaining = 1 - smoothstep(min(1, CGFloat((now - started) / dragReleaseDuration)))
                    c.x += (multiReleaseCenter.x - c.x) * remaining
                    c.y += (multiReleaseCenter.y - c.y) * remaining
                }
                let pageFade: Float
                if let cardMetrics = activeCardMetrics {
                    if cardMetrics.cardRect.insetBy(dx: -20, dy: -20).contains(finalCenter) {
                        pageFade = 1.0
                    } else {
                        let outsideDist = max(0, max(cardMetrics.cardRect.minX - finalCenter.x, finalCenter.x - cardMetrics.cardRect.maxX))
                        pageFade = Float(max(0, 1.0 - outsideDist / 60.0))
                    }
                } else if metrics.verticalGrid != nil {
                    pageFade = 1
                } else if infiniteCanvas || contentTransitionPhase != .idle {
                    pageFade = 1
                } else {
                    pageFade = Float(max(
                        0,
                        min(1, 1.15 - abs(finalCenter.x - midX) / max(bounds.width, 1))
                    ))
                }
                let alpha = pageFade * alphaScale * entrance.opacity * zoom.opacity
                    * style.extraAlpha

                if style.onlyFolderPlates {
                    guard let folder else { continue }
                    let reveal = renderQuality.usesLazyTextureLoading ? lazyIconRevealAlpha(
                        id: itemID,
                        hasTexture: true,
                        now: now
                    ) : 1
                    var drawnAlpha = alpha * reveal
                        * (isCollapsedSibling ? Float(1 - collapseProgress) : 1)
                        * (isExpandingSibling ? Float(expandProgress) : 1)
                    if isExternalDockDragActive, externalDockDragAppID == itemID {
                        drawnAlpha = 0
                    }
                    guard drawnAlpha > 0.005, !style.omitsBackgroundFolderPlates else { continue }
                    let itemScale = canvasItemScale
                        * (viewTransitionActive ? 1 : contentScale)
                        * entrance.scale * zoom.iconScale
                        * style.extraIconScale
                    if drawnAlpha > 0.005,
                       let plate = resolvedFolderPlate(
                           itemID: itemID,
                           folder: folder,
                           center: c,
                           drawnAlpha: drawnAlpha,
                           itemScale: itemScale,
                           baseIconSize: activeCardMetrics?.iconSize ?? metrics.iconSize,
                           viewport: viewportRect,
                           releaseScale: releaseScale,
                           isDragged: isDragged,
                           dockScale: dockApproach.scale,
                           isIsolated: isDragged || isCollapsedSibling || isReturning || isExpandingSibling,
                           style: style,
                           hoverProgress: hoverProgress
                       ) {
                        folderPlates.append(plate)
                    }
                    continue
                }

                // Resolve the transparent presentation frame too, but never
                // rasterize or upload a cache miss from the draw path. The
                // resident/page-window prewarmer fills the same cache off-main.
                let appRevision = app.map { customIconRevisions.revision(for: $0.id, bundleIdentifier: $0.bundleIdentifier) }
                let texture: IconTextureSlice?
                let nextTexture: IconTextureSlice?
                if let crossfade = activeAppearanceCrossfade {
                    let fromName = crossfade.fromAppearance.name.rawValue
                    let toName = crossfade.toAppearance.name.rawValue
                    let fromTex = iconTexture(for: item, appearanceName: fromName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision)
                        ?? iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision)
                    let toTex = iconTexture(for: item, appearanceName: toName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision)
                        ?? fromTex
                    texture = fromTex
                    nextTexture = toTex
                } else if let targetName = pendingTargetAppearance?.name.rawValue {
                    let baseTex = iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision)
                    texture = baseTex
                    nextTexture = iconTexture(for: item, appearanceName: targetName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision) ?? baseTex
                } else {
                    let baseTex = iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize, iconRevision: appRevision)
                    texture = baseTex
                    nextTexture = baseTex
                }
                guard alpha > 0.002 else { continue }
                // Folder previews are rendered by FolderGlassHostView,
                // so folders always count as ready for lazy reveal.
                let hasTexture = (folder != nil) || (texture != nil)
                let reveal = renderQuality.usesLazyTextureLoading ? lazyIconRevealAlpha(
                    id: itemID,
                    hasTexture: hasTexture,
                    now: now
                ) : 1
                var drawnAlpha = alpha * reveal
                    * (isCollapsedSibling ? Float(1 - collapseProgress) : 1)
                    * (isExpandingSibling ? Float(expandProgress) : 1)
                if isExternalDockDragActive, externalDockDragAppID == itemID {
                    drawnAlpha = 0
                }

                // Preserve the exact 40% pressed opacity while the launched
                // icon fades. Clearing dragSource on mouse-up must not briefly
                // restore full brightness and produce a visible flash.
                let isSourceItem = dragSourceItemID == itemID
                let pressed = !isDragged
                    && contentTransitionPhase == .idle
                    && !style.suppressPerIconMotion
                    && (isSourceItem || isOpeningAppTarget)
                let itemScale = canvasItemScale
                    * (viewTransitionActive ? 1 : contentScale)
                    * entrance.scale * zoom.iconScale
                    * style.extraIconScale
                let isHoverVisualTarget = dragHoverVisualTargetID == itemID
                    && draggedAppID != itemID
                let isFolderDropTarget = isHoverVisualTarget && folder != nil
                let targetScale = isFolderDropTarget ? 1 + 0.08 * hoverProgress : 1
                let baseIconSize = activeCardMetrics?.iconSize ?? metrics.iconSize
                let iconSize = baseIconSize * itemScale * targetScale * releaseScale
                    * (isDragged ? dockApproach.scale : 1)

                if let folder, drawnAlpha > 0.005 {
                    let isIsolated = isDragged || isCollapsedSibling || isReturning || isExpandingSibling
                    if let plate = resolvedFolderPlate(
                        itemID: itemID,
                        folder: folder,
                        center: c,
                        drawnAlpha: drawnAlpha,
                        itemScale: itemScale,
                        baseIconSize: activeCardMetrics?.iconSize ?? metrics.iconSize,
                        viewport: viewportRect,
                        releaseScale: releaseScale,
                        isDragged: isDragged,
                        dockScale: dockApproach.scale,
                        isIsolated: isIsolated,
                        style: style,
                        hoverProgress: hoverProgress
                    ) {
                        folderPlates.append(plate)
                    }
                }

                if isHoverVisualTarget,
                   app != nil,
                   hoverProgress > 0.01,
                   drawnAlpha > 0.005 {
                    let previewScale = 0.82 + 0.26 * hoverProgress
                    let padSize = metrics.iconSize * itemScale * previewScale * 0.8125
                    let padRect = CGRect(
                        x: c.x - padSize * 0.5,
                        y: c.y - padSize * 0.5,
                        width: padSize,
                        height: padSize
                    )
                    folderPlates.append(
                        FolderPlateModel(
                            id: "hover_preview_\(itemID)",
                            rect: padRect,
                            alpha: drawnAlpha * Float(hoverProgress),
                            members: [],
                            previewVisible: false,
                            iconSize: iconSize
                        )
                    )
                }

                let isSelectedAtRest = selectedItemIDs.contains(itemID)
                    && !isDragged && !isCollapsedSibling
                let isKeyboardFocused = store.isKeyboardNavigationActive
                    && store.keyboardFocusID == itemID
                if contentTransitionPhase == .idle,
                   !style.suppressPerIconMotion,
                   !isDragged,
                   (isSelectedAtRest || isKeyboardFocused) {
                    // Collect focus plates separately to avoid per-item O(N) front
                    // inserts; `ql_icon_fragment` draws `kind < 0.5` procedurally so
                    // all focus plates batch into one draw call via `fallbackTexture`.
                    focusSprites.append(
                        .focus(center: c, size: iconSize * 1.06, alpha: drawnAlpha)
                    )
                }

                if folder == nil, let texture {
                    let resolvedNext = nextTexture ?? texture
                    if let layer = pileLayerIDs.firstIndex(of: itemID),
                       isCollapsedSibling || isExpandingSibling {
                        let offsets: [CGPoint] = [
                            CGPoint(x: -13, y: -11),
                            CGPoint(x: 13, y: -9),
                            CGPoint(x: -7, y: 9)
                        ]
                        let rotations: [CGFloat] = [-0.18, 0.15, -0.08]
                        let progress = isCollapsedSibling ? collapseProgress : 1 - expandProgress
                        let stackCenter = CGPoint(
                            x: c.x + offsets[layer].x * itemScale * progress,
                            y: c.y + offsets[layer].y * itemScale * progress
                        )
                        pileIconDraws.append((
                            layer,
                            texture.texture,
                            resolvedNext.texture,
                            .icon(center: stackCenter,
                                  size: iconSize * (1 - 0.045 * CGFloat(layer + 1) * progress),
                                  uv: fullUV,
                                  alpha: alpha * reveal * Float(progress),
                                  pressed: false,
                                  rotation: rotations[layer] * progress,
                                  slice: texture.slice,
                                  nextSlice: resolvedNext.slice)
                        ))
                    }
                    let iconSprite = SpriteInstance.icon(
                        center: c,
                        size: iconSize,
                        uv: fullUV,
                        alpha: drawnAlpha,
                        pressed: pressed,
                        slice: texture.slice,
                        nextSlice: resolvedNext.slice
                    )
                    if isDragged || isReturning {
                        // Draw the dragged item last so it remains visible when
                        // the pointer is over another icon.
                        draggedIconDraw = (texture.texture, resolvedNext.texture, iconSprite)
                    } else {
                        iconDrawTextures.append(texture.texture)
                        iconDrawNextTextures.append(resolvedNext.texture)
                        iconSprites.append(iconSprite)
                    }
                }

                if showLabels,
                   !style.hideLabels,
                   let label = textAtlas.layouts[itemID],
                   labelsBySheet.indices.contains(label.sheet) {
                    // Larger canvas presets only increase icon size. Keep labels
                    // at their normal readable size once the canvas exceeds 100%.
                    let labelScale = infiniteCanvas ? min(itemScale, 1) : itemScale
                    let snapToPixels = abs(labelScale - 1) < 0.001
                    let labelBaseSize = activeCardMetrics?.iconSize ?? metrics.iconSize
                    let lc = CGPoint(
                        x: c.x,
                        y: c.y + labelBaseSize * itemScale * 0.5
                            + 6 + label.heightPoints * 0.5 * labelScale
                    )
                    // Resting: size is an integer framebuffer pixel count so the
                    // vertex shader can snap the origin without stretching UVs.
                    // Animation keeps the point size and skips the snap.
                    let size = snapToPixels
                        ? pixelAlignedLabelSize(label)
                        : CGSize(
                            width: label.widthPoints * labelScale,
                            height: label.heightPoints * labelScale
                        )
                    labelsBySheet[label.sheet].append(
                        .label(
                            center: lc,
                            size: size,
                            uv: label.uv,
                            alpha: drawnAlpha * 0.95 * releaseLabelAlpha
                                * (isDragged ? dockApproach.labelAlpha : 1),
                            snapToPixels: snapToPixels
                        )
                    )
                }
            }
        }
        if !focusSprites.isEmpty {
            let count = focusSprites.count
            iconDrawTextures.insert(contentsOf: repeatElement(fallbackTexture, count: count), at: 0)
            iconDrawNextTextures.insert(contentsOf: repeatElement(fallbackTexture, count: count), at: 0)
            iconSprites.insert(contentsOf: focusSprites, at: 0)
        }
        clippedFolderIconCount = (isOpenedFolder || metrics.verticalGrid != nil) ? iconSprites.count : 0
        activeFolderCardMetricsForScissor = isOpenedFolder ? activeCardMetrics : nil
        for layer in pileIconDraws.sorted(by: { $0.layer > $1.layer }) {
            iconDrawTextures.append(layer.texture)
            iconDrawNextTextures.append(layer.nextTexture)
            iconSprites.append(layer.sprite)
        }
        if let draggedIconDraw {
            iconDrawTextures.append(draggedIconDraw.texture)
            iconDrawNextTextures.append(draggedIconDraw.nextTexture)
            iconSprites.append(draggedIconDraw.sprite)
        }
        return isOpenedFolder ? (0.28 * alphaScale) : 0
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        hasDrawnFolderFrame = false
        folderDrawableProvider.invalidate()
        needsDisplay = true
    }

}
