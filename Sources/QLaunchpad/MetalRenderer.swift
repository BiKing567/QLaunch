import AppKit
import Metal
import MetalKit
import QuartzCore
import QLaunchpadCore
import simd
import UniformTypeIdentifiers

// MARK: - GPU instance layout (four float4/uint4 slots, 64-byte stride)

/// One quad. Keeping every field at 16-byte alignment makes the Swift and Metal
/// layouts identical and also lets individual sprites be addressed safely by a
/// byte offset in a frame-local buffer.
private struct SpriteInstance {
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

private struct FrameUniforms {
    var viewport: SIMD2<Float>
    /// Framebuffer pixels. Text snap uses `drawable / viewport`.
    var drawable: SIMD2<Float>
    /// x: icon filter mode (1 = quality binomial, 0 = performance).
    var mode: SIMD2<Float> = .zero
}

private struct TextBatch {
    let sheet: Int
    let range: Range<Int>
}

private struct AppListSignature: Equatable, Sendable {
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
private struct AppResourceSignature: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let id: String
        let sourcePath: String
    }

    private let entries: [Entry]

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

private struct TextAtlasSignature: Equatable, Sendable {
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
private struct IconPrewarmSignature: Equatable, Sendable {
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
}

/// Reusable GPU storage for one in-flight frame. A slot is not written again
/// until Metal completes the command buffer that references it.
private final class FrameResources {
    let availability = DispatchSemaphore(value: 1)
    var iconBuffer: MTLBuffer?
    var iconCapacity = 0
    var textBuffer: MTLBuffer?
    var textCapacity = 0
}

/// AppKit overlay for selection affordances. It ignores hits so Metal keeps
/// ownership of every mouse gesture.
private final class SelectionOverlayView: NSView {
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
    func updateFolderPlates(_ plates: [FolderPlateModel], backdropAlpha: Float) -> Set<String>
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
    private let folderDrawableProvider = FolderDrawableProvider()
    private var hasDrawnFolderFrame = false
    private let store: AppStore
    let commandQueue: MTLCommandQueue
    private let iconPipelineFloat16: MTLRenderPipelineState
    private let textPipelineFloat16: MTLRenderPipelineState
    private let iconPipelineUnorm8: MTLRenderPipelineState
    private let textPipelineUnorm8: MTLRenderPipelineState
    private let iconTextures: IconTextureStore
    private let fallbackTexture: MTLTexture
    private let textAtlas: TextAtlas

    private var iconSampler: MTLSamplerState!
    private var textSampler: MTLSamplerState!

    private var currentPageOffset = 0.0
    private var lastRenderQuality = IconRenderQuality.current
    private var lastCatalogSignature: AppResourceSignature?
    /// Folder metadata covered by the current resource-prewarm plan. Page-only
    /// changes must not invalidate a full-catalog resident bake.
    private var lastResourceFolders: [AppFolder]?
    private var lastTextSignature: TextAtlasSignature?
    private var pendingTextSignature: TextAtlasSignature?
    private var cachedResidentTextAtlasItems: [LaunchpadItem]?
    private var folderAppInfoCache: [String: (name: String, app: AppInfo)] = [:]
    private var textAtlasBuildTask: Task<Void, Never>?
    private var lastFrameTime = CACurrentMediaTime()
    /// Prewarm only a sliding page window — full-catalog upload was hundreds of MB.
    private var resourcePrewarmSignature: IconPrewarmSignature?
    private var resourcePrewarmTask: Task<Void, Never>?
    private var firstPagePrepareTask: Task<Void, Never>?
    private var isResourcePrewarmingPaused = false
    private var lastTextureWindowPage: Int = -1
    /// Low-memory only: IDs whose texture was missing on a previous drawn frame.
    private var iconsMissingTexture: Set<String> = []
    /// Low-memory only: fade-in start time after an async bake lands.
    private var iconRevealStartedAt: [String: CFTimeInterval] = [:]
    private let iconRevealDuration: CFTimeInterval = 0.2
    /// True while a quality switch is filling caches — skip fade so modes compare cleanly.
    private var suppressLazyIconReveal = false
    private var firstFrameWaiters: [() -> Void] = []
    private var isFirstFrameCompletionScheduled = false
    private var lastEffectiveAppearanceName: NSAppearance.Name?
    private var pendingAppearanceChange: NSAppearance?
    private struct AppearanceCrossfade {
        let fromAppearance: NSAppearance
        let toAppearance: NSAppearance
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let fromProgress: CGFloat
        let generation: UInt64
    }
    private var activeAppearanceCrossfade: AppearanceCrossfade?
    private var pendingTargetAppearance: NSAppearance?
    private var pendingAppearanceGeneration: UInt64 = 0
    private var appearancePrepDeadline: CFTimeInterval = 0
    private(set) var appearanceCrossfadeProgress: CGFloat = 0
    private let appearanceCrossfadeDuration: CFTimeInterval = 0.18

    var isAppearanceCrossfadeActive: Bool {
        activeAppearanceCrossfade != nil
    }

    var onAppearanceCrossfadeProgress: ((CGFloat, NSAppearance, NSAppearance) -> Void)?
    var onAppearanceCrossfadeCompleted: ((NSAppearance) -> Void)?

    private let inFlightFrameCount = 3
    private let inFlightFrames: [FrameResources]
    private var nextFrameIndex = 0
    private var iconDrawTextures: [MTLTexture] = []
    private var iconDrawNextTextures: [MTLTexture] = []
    private var iconSprites: [SpriteInstance] = []
    private var labelsBySheet: [[SpriteInstance]] = []
    private var textSprites: [SpriteInstance] = []
    private var textBatches: [TextBatch] = []
    private var clippedFolderIconCount: Int = 0
    private var activeFolderCardMetricsForScissor: FolderCardMetrics? = nil

    private var dragSource: Int?
    private var draggedAppID: String?
    private var dragGeneration: UInt64 = 0
    private var dragDestination: Int?
    private var dragStart: CGPoint = .zero
    /// Current pointer position in top-left view coordinates.
    private var dragPoint: CGPoint = .zero
    /// Keeps the icon under the same part of the pointer that was clicked.
    private var dragGrabOffset: CGPoint = .zero
    private var edgePageDirection = 0
    private var lastEdgePageTurnTime: CFTimeInterval = 0
    private var hasCreatedTentativePageDuringDrag = false
    private var dragHoverTargetID: String?
    private var dragHoverVisualTargetID: String?
    private var dragHoverProgress: CGFloat = 0
    private var groupingCandidateID: String?
    private var groupingCandidateSince: CFTimeInterval = 0
    private var lastGroupingMotionPoint: CGPoint?
    private var lastGroupingMotionTime: CFTimeInterval = 0
    private var groupingMotionSpeed: CGFloat = 0
    /// Passing over a tile continues to reorder. Holding briefly over its center
    /// region locks grouping, matching the familiar Launchpad gesture.
    private let groupingAcquireRadiusScale: CGFloat = 0.52
    private let groupingReleaseRadiusScale: CGFloat = 0.72
    private let groupingDwellDuration: CFTimeInterval = 0.30
    private let groupingBreakoutSpeedThreshold: CGFloat = 850
    private let groupingSettledSpeedThreshold: CGFloat = 120
    private var pendingReorderDestination: Int?
    private var pendingReorderSince: CFTimeInterval = 0
    private let reorderDwellDuration: CFTimeInterval = 0.12
    private let reorderMaxSpeedThreshold: CGFloat = 420
    private var didDrag = false
    private var isPanningPage = false
    private var canvasScale: CGFloat = 1
    private var canvasPan: CGPoint = .zero
    private var canvasPanStart: CGPoint = .zero
    private var canvasStatePreset: GridLayoutPreset?
    private var canvasStateItemCount = 0
    private var canvasStateSignature: AppListSignature?
    private var canvasStateUsesAdaptiveLayout = false
    private var canvasStateSize: CGSize = .zero
    private var canvasZoomVelocity: CGFloat = 0
    private var canvasPanVelocity: CGPoint = .zero
    private var canvasEdgePanVelocity: CGPoint = .zero
    /// Current pointer position in the canvas' top-left coordinate system.
    private var canvasEdgePointer: CGPoint?
    /// Armed only after the pointer has moved into the safe non-edge zone.
    private var canvasEdgePanArmed = false
    private var canvasEdgeTrackingArea: NSTrackingArea?
    private var spaceKeyMonitor: Any?
    private var isSpaceKeyDown = false
    private var isSpacePanning = false
    private var isMouseDown = false

    private var isTextInputActive: Bool {
        guard let window else { return false }
        return window.firstResponder is NSTextView
    }

    private var isSpacePanActive: Bool {
        GridLayoutPreset.current.isInfiniteCanvas
            && (isSpaceKeyDown || CGEventSource.keyState(.combinedSessionState, key: 49))
            && !isTextInputActive
    }
    private var canvasZoomAnchor: CGPoint = .zero
    private var canvasRippleCenter: CGPoint = .zero
    private var canvasRippleReferenceScale: CGFloat = 1
    private var canvasRippleReferencePan: CGPoint = .zero
    private var canvasRippleActiveUntil: CFTimeInterval = 0
    private var canvasLastZoomInputTime: CFTimeInterval = 0
    private var canvasPinchNeedsRipple = false
    private var canvasPanSampleTime: CFTimeInterval = 0
    private struct CanvasTransformSample {
        let time: CFTimeInterval
        let scale: CGFloat
        let pan: CGPoint
    }
    private var canvasTransformHistory: [CanvasTransformSample] = []
    private let canvasZoomDamping: CGFloat = 5.2
    private let canvasPanDamping: CGFloat = 4.6
    private let canvasEdgePanInset: CGFloat = CanvasEdgePan.defaultEdgeInset
    private let canvasEdgePanMaximumSpeed: CGFloat = 760
    /// 100% is the shared 128pt world grid; larger canvas presets extend its ceiling.
    private var canvasMaximumScale: CGFloat {
        GridLayoutPreset.current.infiniteCanvasMaximumScale
    }
    private let canvasRippleMaximumDelay: CFTimeInterval = 0.42
    private let canvasRippleMaximumStrength: CGFloat = 0.28
    private let canvasRippleBurstGap: CFTimeInterval = 0.28
    private let canvasRippleFadeDuration: CFTimeInterval = 0.24
    private var pageIndicatorClick = false
    /// True when this gesture started on an icon in automatic layout and was
    /// converted to a page pan because reorder is disabled.
    private var pendingAutoLayoutReorderHint = false
    /// View-space origin of the current empty-area page pan (1:1 with the pointer).
    private var panStartPoint: CGPoint = .zero
    private var contextMenuApp: AppInfo?
    private var contextMenuFolder: AppFolder?
    private var contextMenuSelectionIDs: [String] = []
    private var contextMenuSelectionFolderIDs: [String] = []
    private let selectionOverlay = SelectionOverlayView(frame: .zero)
    private var selectedItemIDs: Set<String> = []
    private var marqueeStart: CGPoint?
    private var marqueePoint: CGPoint?
    private var marqueeBaseSelection: Set<String> = []
    private var marqueeClickItemID: String?
    private var isRightMarquee = false
    private var rightMouseStart: CGPoint?
    private var multiDragStartedAt: CFTimeInterval?
    private var multiReleaseStartedAt: CFTimeInterval?
    private var multiReleaseCenter: CGPoint = .zero
    private var multiReorderTargetID: String?
    /// Session-only: first successful icon download after launch shows a hint.
    private static var didShowIconDownloadHint = false

    // Keep visual positions separate from the catalog order so reordering an
    // item does not make the surrounding icons jump to their new cells.
    private var reorderVisualSlots: [String: Double] = [:]
    private var isReorderAnimationActive = false
    private struct VisualSlotsSignature: Equatable {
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
    private var lastVisualSlotsSignature: VisualSlotsSignature?
    private let reorderAnimationRate = 20.0

    private struct DragReleaseAnimation {
        let itemID: String
        let from: CGPoint
        let startTime: CFTimeInterval
    }
    private var dragReleaseAnimation: DragReleaseAnimation?
    private let dragReleaseDuration: CFTimeInterval = 0.24

    private struct DisplayLinkTarget: Equatable {
        let displayID: CGDirectDisplayID?
        let maxFps: Int
    }
    private var displayLink: CADisplayLink?
    private var activeDisplayLinkTarget: DisplayLinkTarget?
    private weak var preferredDisplayScreen: NSScreen?
    private var animatingPresentation = false
    private var contentScale: CGFloat = 1
    private var contentOffsetY: CGFloat = 0
    /// Start visible so a missed present-notification never leaves a blank grid.
    private var contentAlpha: CGFloat = 1
    private var iconEntranceProgress: CGFloat = 1
    private var presentationPhase: CGFloat = 1
    private var isShowingPresentation = false
    private var isPrimingPresentationFrame = false
    private var isInteractivePresentationActive = false
    private var isInteractiveFinishing = false
    private var interactivePresentationUpdate: ((CGFloat) -> Void)?
    private var interactivePresentationCompletion: (() -> Void)?
    var onInteractiveDismissProgress: ((CGFloat) -> Void)?
    var onInteractiveDismissEnd: ((Bool) -> Void)?
    private var currentFolderTitleState: FolderTitleTransitionState?
    weak var folderCoordinator: LaunchpadFolderCoordinating?
    private(set) var settlingFolderPreviewSeeds: (folderID: String, images: [String: CGImage])?
    var isFolderCloseInputLocked = false
    private var isMouseDownSwallowedDuringLock = false
    private var isRightMouseDownSwallowedDuringLock = false
    private(set) var folderTransitionGeneration: UInt64 = 0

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
    private var pendingFolderTransitionGeneration: UInt64 = 0
    private var folderTransitionPresentationGate = FolderTransitionPresentationGate()
    private let folderCloseRetry = FolderClosePresentationRetry()
    private var pendingFolderTransitionEnd = false
    private var standardPinchInteractiveDismissActive = false
    private var presentationStyle: LaunchpadAnimationStyle = LaunchpadAnimationStyle.current
    private var stationaryDismissedAppID: String?

    private let pageSpringResponse: Double = 22
    private let edgePageTurnDelay: CFTimeInterval = 0.45
    private var presentStartTime: CFTimeInterval = 0
    private var presentFrom: CGFloat = 0
    private var presentTo: CGFloat = 1
    private var presentDurationActive: CFTimeInterval = 1.3

    // Content view transition: sequential fade-out → swap → fade-in.
    private var displayedItems: [LaunchpadItem] = []
    /// Folder ID represented by settled `displayedItems`. Nil while the root
    /// grid is showing, including during an opening morph that still draws root.
    private var displayedFolderID: String?
    private var pendingDisplayItems: [LaunchpadItem]?
    private var pendingDisplayFolderID: String?
    private var lastDisplaySignature: AppListSignature?
    private enum ContentTransitionPhase { case idle, fadingOut, fadingIn }
    private var contentTransitionPhase: ContentTransitionPhase = .idle
    private var contentTransitionStart: CFTimeInterval = 0
    private var contentTransitionAlpha: Float = 1
    private var frozenPageOffset: Double = 0
    private let contentTransitionHalfDuration: CFTimeInterval = 0.15

    /// iOS SpringBoard-style folder morph. Progress 0 is the collapsed icon;
    /// 1 is the open grid.
    private struct FolderTransition {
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
    }

    private struct FolderSourceSnapshot {
        var folderID: String
        var center: CGPoint
        var size: CGFloat
        var rootPageOffset: Double
        var canvasScale: CGFloat
        var canvasPan: CGPoint
        var canvasAdaptive: Bool
        var boundsSize: CGSize
    }

    private struct GridDrawStyle {
        var recedeTowardCenter: CGFloat = 1
        var extraAlpha: Float = 1
        var extraIconScale: CGFloat = 1
        var suppressPerIconMotion: Bool = false
        var hiddenIDs: Set<String> = []
        var hideLabels: Bool = false
        var restCanvas: (metrics: InfiniteCanvasMetrics, scale: CGFloat, pan: CGPoint)?
        var overridePageCapacity: Int? = nil
    }

    private var folderTransition: FolderTransition?
    private var lastFolderSource: FolderSourceSnapshot?
    private let folderOpenDuration: CFTimeInterval = 0.46
    private let folderCloseDuration: CFTimeInterval = 0.38

    private struct PendingFolderOpen {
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
    private var pendingFolderOpen: PendingFolderOpen?

    var isPreparingFolderOpen: Bool { pendingFolderOpen != nil }

    var isFolderTransitionActive: Bool { folderTransition != nil }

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
        framebufferOnly = false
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

    private var activeIconPipeline: MTLRenderPipelineState {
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

    private func currentVisibleAppInfos() -> (apps: [AppInfo], folderPreviewApps: [AppInfo]) {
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

    private func prewarmVisibleBatchForTargetAppearance(_ appearance: NSAppearance, generation: UInt64) {
        let (apps, folderApps) = currentVisibleAppInfos()
        for app in apps {
            iconTextures.prepareAsync(app: app, appearance: appearance, generation: generation)
        }
        AppIconImageProvider.shared.prepare(apps: folderApps, appearance: appearance, generation: generation)
        startDisplayLink()
    }

    private func checkAndStartAppearanceCrossfadeIfNeeded(now: CFTimeInterval) {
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
        handleEffectiveAppearanceChange(effectiveAppearance)
    }

    private var activeTextPipeline: MTLRenderPipelineState {
        IconRenderQuality.current.usesUnorm8Drawable ? textPipelineUnorm8 : textPipelineFloat16
    }

    private static func makeSpritePipelines(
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
    private func applyDrawableConfiguration(for quality: IconRenderQuality) {
        let format: MTLPixelFormat = quality.usesUnorm8Drawable ? .bgra8Unorm : .rgba16Float
        colorPixelFormat = format
        guard let metalLayer = layer as? CAMetalLayer else { return }
        metalLayer.pixelFormat = format
        if appliedDrawableCount == nil {
            metalLayer.maximumDrawableCount = quality.maximumDrawableCount
            appliedDrawableCount = quality.maximumDrawableCount
        }
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = false
        // 8-bit: shader emits gamma-premul Display P3 (`sRGB(C)*a`). Quality
        // stays linear float16 for the EDR compositor.
        metalLayer.colorspace = CGColorSpace(
            name: quality.usesUnorm8Drawable
                ? CGColorSpace.displayP3
                : CGColorSpace.extendedLinearDisplayP3
        )
    }

    private var appliedDrawableCount: Int?

    private var textAtlasOptions: TextAtlas.Options {
        switch IconRenderQuality.current {
        case .quality: .standard
        case .performance: .performance
        case .lowMemory: .lowMemory
        }
    }

    // MARK: Shader source

    private static let shaderSource = """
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

    private static func screenDisplayID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func resolveDisplayScreen(_ explicitScreen: NSScreen? = nil) -> NSScreen? {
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

    private func displayLinkTarget(for screen: NSScreen?) -> DisplayLinkTarget {
        DisplayLinkTarget(
            displayID: Self.screenDisplayID(screen),
            maxFps: max(60, screen?.maximumFramesPerSecond ?? 60)
        )
    }

    private func invalidateDisplayLink() {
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

    private func startDisplayLink(on explicitScreen: NSScreen? = nil) {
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
    private func stopDisplayLinkIfIdle(allowPendingFolderEnd: Bool = false) -> Bool {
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
            return true
        }
        return false
    }

    private func retryUnavailableFrame(waitingForCloseFrame: Bool = false) {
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

    @objc private func displayLinkFired(_ link: CADisplayLink) {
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

    private func setDragHoverTarget(_ id: String?) {
        dragHoverTargetID = id
        if let id, dragHoverVisualTargetID != id {
            dragHoverVisualTargetID = id
            dragHoverProgress = 0
        }
        startDisplayLink()
    }

    private func tickDragVisualAnimations(now: CFTimeInterval, dt: CFTimeInterval) {
        let hoverTarget: CGFloat = didDrag && dragHoverTargetID != nil ? 1 : 0
        let hoverStep = CGFloat(1 - exp(-dt * 18))
        dragHoverProgress += (hoverTarget - dragHoverProgress) * hoverStep
        if hoverTarget == 0, dragHoverProgress < 0.001 {
            dragHoverProgress = 0
            dragHoverVisualTargetID = nil
        }

        if let animation = dragReleaseAnimation,
           now - animation.startTime >= dragReleaseDuration {
            dragReleaseAnimation = nil
        }
        if let started = multiReleaseStartedAt, now - started >= dragReleaseDuration {
            multiReleaseStartedAt = nil
        }
    }

    /// Low-pass pointer velocity separates a pass-through reorder gesture from
    /// a deliberate pause over another icon. Sampling on the display link also
    /// lets speed decay naturally after the pointer stops moving.
    private func updateGroupingMotion(at point: CGPoint, now: CFTimeInterval) {
        guard let previousPoint = lastGroupingMotionPoint,
              lastGroupingMotionTime > 0 else {
            lastGroupingMotionPoint = point
            lastGroupingMotionTime = now
            groupingMotionSpeed = 0
            return
        }
        let elapsed = max(now - lastGroupingMotionTime, 1.0 / 240.0)
        let instantaneous = hypot(point.x - previousPoint.x, point.y - previousPoint.y)
            / CGFloat(elapsed)
        let weight = CGFloat(1 - exp(-elapsed * 18))
        groupingMotionSpeed += (instantaneous - groupingMotionSpeed) * weight
        lastGroupingMotionPoint = point
        lastGroupingMotionTime = now
    }

    private func beginDragReleaseAnimation(itemID: String) {
        if let index = displayedItems.firstIndex(where: { $0.id == itemID }) {
            let slot = slotIndex(for: itemID, in: displayedItems, fallbackIndex: index)
            reorderVisualSlots[itemID] = Double(slot)
            lastVisualSlotsSignature = nil
        }
        dragReleaseAnimation = DragReleaseAnimation(
            itemID: itemID,
            from: CGPoint(
                x: dragPoint.x - dragGrabOffset.x,
                y: dragPoint.y - dragGrabOffset.y
            ),
            startTime: CACurrentMediaTime()
        )
        startDisplayLink()
    }

    private func commitDragSession(draggedID: String?) {
        let commitResult = store.endDragSession(committed: true)
        if let commitResult, commitResult.pagesPruned {
            let newMax = max(0, commitResult.newPageCount - 1)
            let adjustedOffset = currentPageOffset + Double(commitResult.activePageIndexDelta)
            currentPageOffset = max(0, min(Double(newMax), adjustedOffset))
            frozenPageOffset = currentPageOffset
            let cap = store.rootPageCapacity
            for page in store.customPages {
                guard let shift = commitResult.pageShiftByPageID[page.id], shift != 0 else { continue }
                for itemID in page.itemIDs {
                    if let slot = reorderVisualSlots[itemID] {
                        reorderVisualSlots[itemID] = slot + Double(shift * cap)
                        lastVisualSlotsSignature = nil
                    }
                }
            }
        }
        let items = store.activeDisplayItems
        displayedItems = items
        lastDisplaySignature = AppListSignature(items: items)
        if let draggedID, let index = items.firstIndex(where: { $0.id == draggedID }) {
            let slot = slotIndex(for: draggedID, in: items, fallbackIndex: index)
            reorderVisualSlots[draggedID] = Double(slot)
            lastVisualSlotsSignature = nil
        }
        for id in selectedItemIDs {
            if let index = items.firstIndex(where: { $0.id == id }) {
                let slot = slotIndex(for: id, in: items, fallbackIndex: index)
                reorderVisualSlots[id] = Double(slot)
                lastVisualSlotsSignature = nil
            }
        }
    }

    private func presentAutoLayoutReorderHintIfNeeded() {
        guard let message = store.noteBlockedAutoLayoutReorder() else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: L10n.tr("common.ok"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func beginEmptyAreaPagePan(from point: CGPoint) {
        isPanningPage = true
        panStartPoint = point
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
            canvasZoomVelocity = 0
            canvasPanVelocity = .zero
            canvasPanStart = canvasPan
            canvasPanSampleTime = CACurrentMediaTime()
            canvasRippleActiveUntil = 0
            canvasTransformHistory = [CanvasTransformSample(
                time: canvasPanSampleTime,
                scale: canvasScale,
                pan: canvasPan
            )]
        } else {
            store.beginPagePan()
        }
        startDisplayLink()
        needsDisplay = true
    }

    /// AppKit can coalesce mouse-drag events. Read the current screen pointer
    /// on every display-link tick so the page never waits for the next
    /// delivered event before moving.
    private func syncPagePanToMouse() {
        guard isPanningPage, let window else { return }
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        applyPagePan(at: convert(windowPoint, from: nil))
    }

    private func applyPagePan(at point: CGPoint) {
        if hypot(point.x - dragStart.x, point.y - dragStart.y) > 6 { didDrag = true }
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
            let proposed = CGPoint(
                x: canvasPanStart.x + point.x - panStartPoint.x,
                y: canvasPanStart.y + panStartPoint.y - point.y
            )
            let oldPan = canvasPan
            let newPan = metrics.clampedPan(proposed, scale: canvasScale)
            let now = CACurrentMediaTime()
            let elapsed = now - canvasPanSampleTime
            canvasPan = newPan
            if elapsed >= 1.0 / 240.0 {
                let inverseElapsed = CGFloat(1 / elapsed)
                let instant = CGPoint(
                    x: (newPan.x - oldPan.x) * inverseElapsed,
                    y: (newPan.y - oldPan.y) * inverseElapsed
                )
                canvasPanVelocity = CGPoint(
                    x: canvasPanVelocity.x * 0.3 + instant.x * 0.7,
                    y: canvasPanVelocity.y * 0.3 + instant.y * 0.7
                )
                let speed = hypot(canvasPanVelocity.x, canvasPanVelocity.y)
                if speed > 4_000 {
                    let scale = 4_000 / speed
                    canvasPanVelocity.x *= scale
                    canvasPanVelocity.y *= scale
                }
                canvasPanSampleTime = now
            }
            startDisplayLink()
            needsDisplay = true
            return
        }
        let translationPages = Double(panStartPoint.x - point.x) / Double(max(bounds.width, 1))
        store.updatePagePan(translationPages: translationPages)
        startDisplayLink()
        needsDisplay = true
    }

    /// AppKit can coalesce mouse-drag events. Read the current screen pointer
    /// on every display-link tick so the dragged sprite never waits for the
    /// next delivered event before moving.
    private func syncDragPointToMouse() -> CGPoint? {
        guard didDrag, draggedAppID != nil, let window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = convert(windowPoint, from: nil)
        dragPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = dragPoint
        canvasEdgePanArmed = true
        updateEdgePageDirection(for: point)
        return point
    }

    private func updateEdgePageDirection(for point: CGPoint) {
        guard !GridLayoutPreset.current.isInfiniteCanvas || store.openedFolderID != nil else {
            edgePageDirection = 0
            return
        }
        guard didDrag, draggedAppID != nil, !isPanningPage else {
            edgePageDirection = 0
            return
        }
        if groupingCandidateID != nil || dragHoverTargetID != nil {
            edgePageDirection = 0
            return
        }

        let safeLeft: CGFloat
        let safeRightThreshold: CGFloat
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            safeLeft = cardMetrics.cardRect.minX + 32
            safeRightThreshold = cardMetrics.cardRect.maxX - 32
        } else {
            let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            safeLeft = max(16, min(metrics.gridLeft - 10, 48))
            let safeRight = max(16, min(bounds.width - (metrics.gridLeft + metrics.gridWidth) - 10, 48))
            safeRightThreshold = bounds.width - safeRight
        }

        let direction: Int
        if point.x <= safeLeft {
            direction = -1
        } else if point.x >= safeRightThreshold {
            direction = 1
        } else {
            direction = 0
        }

        if direction != edgePageDirection {
            edgePageDirection = direction
            lastEdgePageTurnTime = CACurrentMediaTime()
        }
        // Keep the render loop alive for pointer-following even when the
        // pointer is not currently inside an edge paging zone.
        startDisplayLink()
    }

    private func tickEdgePageTurn(now: CFTimeInterval) {
        guard !GridLayoutPreset.current.isInfiniteCanvas || store.openedFolderID != nil,
              edgePageDirection != 0,
              didDrag,
              draggedAppID != nil,
              !isPanningPage,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              now - lastEdgePageTurnTime >= edgePageTurnDelay else {
            return
        }

        var destination = store.currentPage + edgePageDirection
        if destination < 0 || destination >= store.pageCount {
            if store.isCustomPagingActive && edgePageDirection > 0 && destination == store.pageCount {
                if !hasCreatedTentativePageDuringDrag {
                    hasCreatedTentativePageDuringDrag = true
                    store.appendTentativePage()
                    store.goToPage(destination)
                    lastEdgePageTurnTime = now
                    edgePageDirection = 0
                    return
                } else {
                    edgePageDirection = 0
                    return
                }
            } else if store.isCustomPagingActive && edgePageDirection < 0 {
                edgePageDirection = 0
                return
            } else if store.loopPages && store.pageCount > 1 && !store.isCustomPagingActive {
                destination = destination < 0 ? store.pageCount - 1 : 0
                // Prevent runaway continuous looping while the pointer stays at the screen edge.
                edgePageDirection = 0
            } else {
                // Do not repeatedly try to page past the catalog ends while the
                // pointer remains against the edge.
                edgePageDirection = 0
                return
            }
        }

        store.goToPage(destination)
        lastEdgePageTurnTime = now
    }

    private func canGroup(sourceID: String, targetID: String) -> Bool {
        guard sourceID != targetID,
              let source = displayedItems.first(where: { $0.id == sourceID }),
              let target = displayedItems.first(where: { $0.id == targetID }) else {
            return false
        }
        switch (source, target) {
        case (.app, .app), (.app, .folder):
            return true
        default:
            return false
        }
    }

    private func updateReorderDestination(at point: CGPoint) {
        guard let source = dragSource,
              didDrag,
              let draggedAppID,
              store.allowsUserLayoutEditing,
              store.openedFolderID == nil,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive else {
            return
        }

        if selectedItemIDs.count > 1, selectedItemIDs.contains(draggedAppID) {
            if store.isCustomPagingActive {
                let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                let draggedCenter = CGPoint(
                    x: dragPoint.x - dragGrabOffset.x,
                    y: dragPoint.y - dragGrabOffset.y
                )
                guard let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) else { return }
                guard slot.page >= 0 && slot.page < store.pageCount else { return }
                let slotKey = "\(slot.page):\(slot.localIndex)"
                guard slotKey != multiReorderTargetID else { return }
                store.previewMoveItems(Array(selectedItemIDs), toPage: slot.page, targetSlot: slot.localIndex)
                applyAnimatedLayout(store.activeDisplayItems)
                dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
                multiReorderTargetID = slotKey
                startDisplayLink()
                return
            }
            guard let destination = layoutItemIndex(at: point, hitRadiusScale: 1.05),
                  displayedItems.indices.contains(destination),
                  !selectedItemIDs.contains(displayedItems[destination].id) else { return }
            let targetID = displayedItems[destination].id
            guard targetID != multiReorderTargetID else { return }
            let insertion = destination + (destination > source ? 1 : 0)
            store.moveItems(selectedItemIDs, to: insertion, folderID: nil)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            multiReorderTargetID = targetID
            startDisplayLink()
            return
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let draggedCenter = CGPoint(
            x: dragPoint.x - dragGrabOffset.x,
            y: dragPoint.y - dragGrabOffset.y
        )
        let now = CACurrentMediaTime()
        updateGroupingMotion(at: draggedCenter, now: now)

        let iconPointSize = interactionIconPointSize(metrics: metrics)
        let groupingAcquireRadius: CGFloat
        let groupingReleaseRadius: CGFloat
        if GridLayoutPreset.current.isInfiniteCanvas {
            groupingAcquireRadius = iconPointSize * groupingAcquireRadiusScale
            groupingReleaseRadius = iconPointSize * groupingReleaseRadiusScale
        } else {
            let minCellDimension = min(metrics.cellWidth, metrics.cellHeight)
            groupingAcquireRadius = min(iconPointSize * groupingAcquireRadiusScale, minCellDimension * 0.48)
            groupingReleaseRadius = min(iconPointSize * groupingReleaseRadiusScale, minCellDimension * 0.70)
        }

        // 1. Maintain active candidate or confirmed hover target via spatial and velocity hysteresis.
        // As long as the dragged icon stays within the release radius and has not flicked away,
        // lock the candidate firmly and FREEZE reordering so the target icon NEVER dodges away.
        let activeTargetID = dragHoverTargetID ?? groupingCandidateID
        if let activeTargetID,
           canGroup(sourceID: draggedAppID, targetID: activeTargetID),
           let activeIndex = displayedItems.firstIndex(where: { $0.id == activeTargetID }) {
            let activeSlot = slotIndex(for: activeTargetID, in: displayedItems, fallbackIndex: activeIndex)
            let visualIndex = reorderVisualSlots[activeTargetID] ?? Double(activeSlot)
            let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
            let distance = hypot(draggedCenter.x - center.x, draggedCenter.y - center.y)

            if distance <= groupingReleaseRadius && groupingMotionSpeed <= groupingBreakoutSpeedThreshold {
                if groupingMotionSpeed <= groupingSettledSpeedThreshold {
                    if dragHoverTargetID == nil, now - groupingCandidateSince >= groupingDwellDuration {
                        setDragHoverTarget(activeTargetID)
                    }
                } else if dragHoverTargetID == nil {
                    // Moving within the candidate zone: reset dwell timer so continuous
                    // motion never falsely accumulates into a folder merge.
                    groupingCandidateSince = now
                }
                edgePageDirection = 0
                pendingReorderDestination = nil
                startDisplayLink()
                return
            }

            // Dragged away or flicked away with high speed.
            setDragHoverTarget(nil)
            groupingCandidateID = nil
        }

        // 2. Scan for a new grouping candidate in the center grouping zone.
        // When centered over an icon, retain the candidate in place so it stays steady
        // and never swaps slots or dodges away while the user is aiming to group.
        var nearestCandidate: (id: String, distance: CGFloat)?
        for (index, item) in displayedItems.enumerated() where item.id != draggedAppID {
            guard canGroup(sourceID: draggedAppID, targetID: item.id) else { continue }
            let itemSlot = slotIndex(for: item.id, in: displayedItems, fallbackIndex: index)
            let visualIndex = reorderVisualSlots[item.id] ?? Double(itemSlot)
            let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
            let distance = hypot(draggedCenter.x - center.x, draggedCenter.y - center.y)
            guard distance <= groupingAcquireRadius else { continue }
            if nearestCandidate == nil || distance < nearestCandidate!.distance {
                nearestCandidate = (item.id, distance)
            }
        }

        if let nearestCandidate {
            if groupingCandidateID != nearestCandidate.id {
                groupingCandidateID = nearestCandidate.id
                groupingCandidateSince = now
                if dragHoverVisualTargetID != nearestCandidate.id {
                    dragHoverVisualTargetID = nearestCandidate.id
                    dragHoverProgress = 0
                }
            } else if groupingMotionSpeed <= groupingSettledSpeedThreshold {
                if now - groupingCandidateSince >= groupingDwellDuration {
                    setDragHoverTarget(nearestCandidate.id)
                }
            } else if dragHoverTargetID == nil {
                groupingCandidateSince = now
            }
            edgePageDirection = 0
            pendingReorderDestination = nil
            startDisplayLink()
            return
        }

        // 3. Pointer is outside all icon grouping zones (in the gap/margin between slots).
        groupingCandidateID = nil
        setDragHoverTarget(nil)

        guard displayedItems.indices.contains(source) else { return }

        // Determine destination slot in the grid
        let destination: Int?
        if GridLayoutPreset.current.isInfiniteCanvas {
            let draggedCenterAppKit = CGPoint(
                x: draggedCenter.x,
                y: bounds.height - draggedCenter.y
            )
            destination = layoutItemIndex(at: draggedCenterAppKit, hitRadiusScale: 0.85)
        } else if store.isCustomPagingActive {
            if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset),
               slot.page >= 0 && slot.page < store.pageCount {
                destination = slot.page * store.pageCapacity + slot.localIndex
            } else {
                destination = nil
            }
        } else if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) {
            let slotIndex = slot.page * store.pageCapacity + slot.localIndex
            destination = min(displayedItems.count - 1, max(0, slotIndex))
        } else {
            destination = nil
        }

        if store.isCustomPagingActive {
            guard let destination else {
                pendingReorderDestination = nil
                return
            }
            let currentSlotIndex = store.rootGridSlotIndex(for: draggedAppID)
            if currentSlotIndex == destination {
                pendingReorderDestination = nil
                return
            }
            if groupingMotionSpeed > reorderMaxSpeedThreshold {
                pendingReorderDestination = nil
                return
            }
            if pendingReorderDestination != destination {
                pendingReorderDestination = destination
                pendingReorderSince = now
                startDisplayLink()
                return
            }
            if now - pendingReorderSince < reorderDwellDuration {
                startDisplayLink()
                return
            }
            pendingReorderDestination = nil
            if reorderVisualSlots.isEmpty {
                resetReorderVisualSlots(to: displayedItems)
            }
            let cap = store.pageCapacity
            let targetPage = destination / cap
            let targetSlot = destination % cap
            store.previewMoveItem(id: draggedAppID, toPage: targetPage, targetSlot: targetSlot)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            dragDestination = dragSource
            startDisplayLink()
            return
        }

        guard let destination, displayedItems.indices.contains(destination) else {
            pendingReorderDestination = nil
            return
        }
        if destination == source {
            pendingReorderDestination = nil
            return
        }

        // Debounce live reorder during continuous motion so intermediate icons
        // do not jitter as the cursor sweeps across columns.
        if groupingMotionSpeed > reorderMaxSpeedThreshold {
            pendingReorderDestination = nil
            return
        }

        if pendingReorderDestination != destination {
            pendingReorderDestination = destination
            pendingReorderSince = now
            startDisplayLink()
            return
        }

        if now - pendingReorderSince < reorderDwellDuration {
            startDisplayLink()
            return
        }

        pendingReorderDestination = nil
        if reorderVisualSlots.isEmpty {
            resetReorderVisualSlots(to: displayedItems)
        }
        store.moveItem(from: source, to: destination)
        applyAnimatedLayout(store.displayItems)
        dragSource = destination
        dragDestination = destination
        startDisplayLink()
    }

    private var folderRemovalDropRect: CGRect {
        let usableWidth = max(bounds.width - store.safeInsets.left - store.safeInsets.right, 1)
        let centerX = store.safeInsets.left + usableWidth * 0.5
        return CGRect(
            x: centerX - 140,
            y: max(0, bounds.height - 145 - store.safeInsets.bottom),
            width: 280,
            height: 85
        )
    }

    private func updateFolderDrag(at point: CGPoint) {
        guard didDrag, store.openedFolderID != nil else { return }
        let cardMetrics = FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        )
        let isRemovalTargeted = folderRemovalDropRect.contains(dragPoint) || !cardMetrics.isPointInsideCard(dragPoint)
        store.setFolderDragState(isDragging: true, removalTargeted: isRemovalTargeted)
        if !isRemovalTargeted {
            updateFolderReorderDestination(at: point)
        }
    }

    private func updateFolderReorderDestination(at point: CGPoint) {
        guard let folderID = store.openedFolderID,
              let source = dragSource,
              didDrag,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive else { return }

        guard let destination = layoutItemIndex(at: point, hitRadiusScale: 0.85) else { return }
        guard displayedItems.indices.contains(destination), destination != source else { return }

        if selectedItemIDs.count > 1, selectedItemIDs.contains(draggedAppID ?? "") {
            guard !selectedItemIDs.contains(displayedItems[destination].id) else { return }
            let targetID = displayedItems[destination].id
            guard targetID != multiReorderTargetID else { return }
            let insertion = destination + (destination > source ? 1 : 0)
            store.moveItems(selectedItemIDs, to: insertion, folderID: folderID)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            multiReorderTargetID = targetID
            startDisplayLink()
            return
        }

        if reorderVisualSlots.isEmpty {
            resetReorderVisualSlots(to: displayedItems)
        }
        store.moveAppInsideFolder(folderID: folderID, from: source, to: destination)
        applyAnimatedLayout(store.activeDisplayItems)
        dragSource = destination
        dragDestination = destination
        startDisplayLink()
    }

    @objc private func storeChanged() {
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
            scheduleResourcePrewarmingIfNeeded(prune: true)
        }
        // A catalog update during first-page bake must not present a rest-pose
        // frame. That drawable would flash at full opacity before fly-in.
        guard !isHoldingPresentationPrime else { return }
        guard store.presentation != .hidden || window?.isVisible == true else { return }
        startDisplayLink()
        needsDisplay = true
    }

    @objc private func settingsChanged() {
        if IconRenderQuality.current != lastRenderQuality {
            applyRenderQualityChange()
            return
        }
        needsDisplay = true
    }

    @objc private func renderQualityChanged() {
        applyRenderQualityChange()
    }

    @objc private func iconTexturesUpdated() {
        guard !isHoldingPresentationPrime else { return }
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

    @objc private func customIconsChanged(_ notification: Notification) {
        if let bundleID = notification.userInfo?["bundleIdentifier"] as? String {
            let matchingApps = store.apps.filter { $0.bundleIdentifier == bundleID }
            for app in matchingApps {
                iconTextures.refreshCustomIcon(for: app)
            }
        } else if let appID = notification.userInfo?["appID"] as? String {
            if let app = store.app(withID: appID) {
                iconTextures.refreshCustomIcon(for: app)
            } else {
                iconTextures.invalidate(for: appID)
            }
        } else {
            iconTextures.clear()
        }
        if store.openedFolderID != nil, IconRenderQuality.current == .quality, folderTransition == nil, !isAppearanceCrossfadeActive, pendingTargetAppearance == nil {
            syncFolderDepthBackdropIfNeeded()
        }
        needsDisplay = true
        startDisplayLink()
    }

    private func clearFolderOverlayState() {
        _ = folderCoordinator?.updateFolderPlates([], backdropAlpha: 0)
        folderCoordinator?.updateFolderTitleTransition(nil)
    }

    /// Drop GPU caches and rebuild off the main thread so Settings stays responsive.
    private func applyRenderQualityChange() {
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

    @objc private func clearCacheRequested() {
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

    @objc private func presentationChanged(_ note: Notification) {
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
            firstFrameWaiters.removeAll(keepingCapacity: true)
            isFirstFrameCompletionScheduled = false
            isPrimingPresentationFrame = false
        }
        let fullDuration = showing ? style.duration : style.dismissalDuration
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
    private func releaseIconGPUResources() {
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
    }

    private func applyPresentationPhase(_ phase: CGFloat) {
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
            contentAlpha = isShowingPresentation ? eased : 1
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

    private func clearTransientFolderTransitionState(clearLastFolderSource: Bool) {
        folderTransition = nil
        pendingFolderOpen = nil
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
    }

    func resetForHiddenState() {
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
    private var isHoldingPresentationPrime: Bool {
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

    private func beginPrimedPresentationDraw() {
        applyPresentationPhase(0)
        isResourcePrewarmingPaused = false
        if !IconRenderQuality.current.usesLazyTextureLoading {
            iconTextures.setAllowedAppIDs(nil)
        }
        scheduleResourcePrewarmingIfNeeded(prune: IconRenderQuality.current.usesLazyTextureLoading)
        clearDrawableIfAvailable()
        startDisplayLink()
        needsDisplay = true
    }

    private func visiblePageAppInfos(
        items explicitItems: [LaunchpadItem]? = nil,
        pageOffset explicitPageOffset: Double? = nil
    ) -> (apps: [AppInfo], folderPreviewApps: [AppInfo]) {
        let items = explicitItems ?? (displayedItems.isEmpty ? store.activeDisplayItems : displayedItems)
        let capacity = max(store.pageCapacity, 1)
        let offset = explicitPageOffset ?? (displayedItems.isEmpty ? store.pageOffset : currentPageOffset)
        let page = max(0, Int(offset.rounded()))
        let pageItems: [LaunchpadItem]
        if store.isCustomPagingActive && store.openedFolderID == nil {
            pageItems = store.items(onPage: page)
        } else {
            let start = min(items.count, page * capacity)
            let end = min(items.count, start + capacity)
            guard start < end else {
                return ([], [])
            }
            pageItems = Array(items[start..<end])
        }
        guard !pageItems.isEmpty else {
            return ([], [])
        }

        var apps: [AppInfo] = []
        var folderApps: [AppInfo] = []
        for item in pageItems {
            switch item {
            case .app(let app):
                apps.append(app)
            case .folder(let folder):
                let members = folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { store.app(withID: $0) }
                folderApps.append(contentsOf: members)
            }
        }
        return (apps, folderApps)
    }

    /// Apps on the page that will actually appear first.
    private func firstPageApps() -> [AppInfo] {
        visiblePageAppInfos().apps
    }

    /// Member apps for folder mini previews on the visible first page.
    private func firstPageFolderPreviewApps() -> [AppInfo] {
        visiblePageAppInfos().folderPreviewApps
    }

    private func isFirstPageReady() -> Bool {
        if store.apps.isEmpty && store.isLoading {
            return false
        }
        let items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        if items.isEmpty {
            return !store.isLoading
        }
        let apps = firstPageApps()
        if !apps.allSatisfy({ iconTextures.cachedTexture(for: $0) != nil }) {
            return false
        }
        let folderApps = firstPageFolderPreviewApps()
        if !folderApps.allSatisfy({ AppIconImageProvider.shared.hasCachedCGImage(for: $0) }) {
            return false
        }
        return true
    }

    /// Bake the visible first page icons and folder previews at user-initiated
    /// priority so presentation never starts with missing homepage visuals.
    func prepareFirstPageIcons() async {
        if displayedItems.isEmpty, !store.activeDisplayItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let apps = firstPageApps()
        let folderApps = firstPageFolderPreviewApps()
        guard !apps.isEmpty || !folderApps.isEmpty else { return }

        let appsReady = apps.allSatisfy { iconTextures.cachedTexture(for: $0) != nil }
        let foldersReady = folderApps.allSatisfy { AppIconImageProvider.shared.hasCachedCGImage(for: $0) }
        if appsReady && foldersReady { return }

        if IconRenderQuality.current.usesLazyTextureLoading {
            iconTextures.expandAllowedAppIDs(Set(apps.map(\.id)))
        } else {
            iconTextures.setAllowedAppIDs(nil)
        }

        let textureStore = iconTextures
        await Task.detached(priority: .userInitiated) {
            for app in apps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.ensureTexture(for: app) }
            }
            for folderApp in folderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }
        }.value
    }

    /// Prewarm icon GPU resources according to the active render-quality profile.
    /// - Quality / performance: full-catalog resident (smooth paging).
    /// - Low memory: page-window lazy load + prune.
    private func scheduleResourcePrewarmingIfNeeded(
        around page: Int? = nil,
        prune: Bool = true
    ) {
        guard !isResourcePrewarmingPaused else { return }
        let quality = IconRenderQuality.current
        if quality.usesLazyTextureLoading {
            scheduleLazyResourcePrewarming(around: page, prune: prune)
        } else {
            scheduleResidentResourcePrewarming()
        }
    }

    /// Original-style full-catalog upload for quality & performance modes.
    private func scheduleResidentResourcePrewarming() {
        let catalog = store.apps
        guard !catalog.isEmpty else { return }
        let quality = IconRenderQuality.current
        let preset = GridLayoutPreset.current

        let signature = IconPrewarmSignature(
            catalog: AppResourceSignature(apps: catalog),
            folders: store.folders,
            display: AppListSignature(apps: catalog),
            page: -1,
            quality: quality.rawValue,
            layout: preset.rawValue,
            pixelSize: preset.iconPixelSize(for: quality)
        )
        // Unrestricted baking — always clear the allow-list first so a previous
        // low-memory session cannot block resident uploads.
        iconTextures.setAllowedAppIDs(nil)

        // Skip only while the same full-catalog job is already running or done.
        if signature == resourcePrewarmSignature {
            return
        }

        resourcePrewarmSignature = signature
        resourcePrewarmTask?.cancel()
        lastCatalogSignature = signature.catalog
        lastResourceFolders = store.folders
        lastTextureWindowPage = -1

        if displayedItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let firstPageApps = self.firstPageApps()
        let firstPageFolderApps = self.firstPageFolderPreviewApps()
        let firstPageAppIDs = Set(firstPageApps.map(\.id))
        let remainingApps = catalog.filter { !firstPageAppIDs.contains($0.id) }
        let allFolderApps = store.folders.flatMap { folder in
            folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { store.app(withID: $0) }
        }

        let textureStore = iconTextures

        resourcePrewarmTask = Task.detached(priority: .utility) { [weak self] in
            for app in firstPageApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.ensureTexture(for: app) }
            }
            for folderApp in firstPageFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }

            // Reveal the visible batch once. Remaining off-page resident bakes
            // must not wake the main thread once per completed texture.
            guard !Task.isCancelled, let self else { return }
            await self.refreshAfterPriorityPrewarming(expectedSignature: signature)

            for app in remainingApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.texture(for: app, allowCreate: true) }
                await Task.yield()
            }

            for folderApp in allFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
                await Task.yield()
            }

            guard !Task.isCancelled else { return }
            await self.finishResourcePrewarming(expectedSignature: signature)
        }
    }

    /// Page-window lazy load used only by「低内存占用」.
    /// Search uses the active result list (not the root page window), otherwise
    /// result icons stay blank because they were never allowed into the cache.
    private func scheduleLazyResourcePrewarming(around page: Int?, prune: Bool) {
        let catalog = store.apps
        let quality = IconRenderQuality.current
        // Prefer the list about to appear during a content transition.
        let items: [LaunchpadItem]
        if let transition = folderTransition {
            items = transition.direction == .opening
                ? transition.folderItems
                : transition.rootItems
        } else if contentTransitionPhase == .fadingOut, let pending = pendingDisplayItems {
            items = pending
        } else {
            items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        }
        guard !catalog.isEmpty else { return }
        // Empty search results still need a signature update so allow-lists reset.
        let targetPage = max(0, page ?? Int(currentPageOffset.rounded()))
        let displaySignature = AppListSignature(items: items)
        let preset = GridLayoutPreset.current
        let signature = IconPrewarmSignature(
            catalog: AppResourceSignature(apps: catalog),
            folders: store.folders,
            display: displaySignature,
            page: store.isSearching ? -2 : targetPage,
            quality: quality.rawValue,
            layout: preset.rawValue,
            pixelSize: preset.iconPixelSize(for: quality)
        )

        // Search: keep the whole result set (capped). Root/folder: page ± 1.
        let searchCap = max(store.pageCapacity * 6, 48)
        let window: IconCacheWindow
        if store.isSearching {
            window = iconCacheWindow(covering: items, maxCount: searchCap)
        } else {
            window = iconCacheWindow(around: targetPage, items: items, radius: 1)
        }

        if prune, folderTransition == nil {
            pruneIconTextureCaches(appIDs: window.appIDs, folderIDs: window.folderIDs)
            lastTextureWindowPage = targetPage
        } else {
            iconTextures.expandAllowedAppIDs(window.appIDs)
        }

        if signature == resourcePrewarmSignature, resourcePrewarmTask != nil {
            return
        }
        if signature == resourcePrewarmSignature, !prune {
            return
        }

        resourcePrewarmSignature = signature
        resourcePrewarmTask?.cancel()
        lastCatalogSignature = signature.catalog
        lastResourceFolders = store.folders

        if displayedItems.isEmpty {
            displayedItems = store.displayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let capacity = max(store.pageCapacity, 1)
        let pageStart = min(items.count, targetPage * capacity)
        let pageEnd = min(items.count, pageStart + capacity)
        let pageItems: [LaunchpadItem]
        if store.isSearching {
            // Prioritize the first screen of search hits, then the rest of the cap.
            pageItems = Array(items.prefix(capacity))
        } else {
            pageItems = pageStart < pageEnd ? Array(items[pageStart..<pageEnd]) : []
        }
        var pageAppIDs = Set<String>()
        for item in pageItems {
            if case .app(let app) = item { pageAppIDs.insert(app.id) }
        }
        let priorityApps =
            window.apps.filter { pageAppIDs.contains($0.id) }
            + window.apps.filter { !pageAppIDs.contains($0.id) }
        let windowFolderApps = window.folders.flatMap { pair in
            pair.folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { id in
                pair.members.first(where: { $0.id == id }) ?? store.app(withID: id)
            }
        }
        let textureStore = iconTextures

        resourcePrewarmTask = Task.detached(priority: .utility) { [weak self] in
            for app in priorityApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.texture(for: app, allowCreate: true) }
            }
            for folderApp in windowFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }

            guard !Task.isCancelled, let self else { return }
            await self.finishResourcePrewarming(expectedSignature: signature)
        }
    }

    private struct IconCacheWindow {
        var apps: [AppInfo]
        var appIDs: Set<String>
        var folders: [(folder: AppFolder, members: [AppInfo])]
        var folderIDs: Set<String>
    }

    private func itemsForPages(
        around page: Int,
        radius: Int,
        in items: [LaunchpadItem]
    ) -> [LaunchpadItem] {
        if store.isCustomPagingActive && store.openedFolderID == nil {
            let startPage = max(0, page - radius)
            let endPage = min(store.pageCount - 1, page + radius)
            guard startPage <= endPage else { return [] }
            var result: [LaunchpadItem] = []
            for p in startPage...endPage {
                result.append(contentsOf: store.items(onPage: p))
            }
            return result
        }
        let capacity = max(store.pageCapacity, 1)
        let startPage = max(0, page - radius)
        let endPage = page + radius
        let start = min(items.count, startPage * capacity)
        let end = min(items.count, (endPage + 1) * capacity)
        guard start < end else { return [] }
        return Array(items[start..<end])
    }

    /// Apps/folders on `[page-radius ... page+radius]` (clamped).
    private func iconCacheWindow(
        around page: Int,
        items: [LaunchpadItem],
        radius: Int = 1
    ) -> IconCacheWindow {
        if store.isCustomPagingActive && store.openedFolderID == nil {
            let covering = itemsForPages(around: page, radius: radius, in: items)
            return iconCacheWindow(covering: covering, maxCount: covering.count)
        }
        let capacity = max(store.pageCapacity, 1)
        let startPage = max(0, page - radius)
        let endPage = page + radius
        let start = min(items.count, startPage * capacity)
        let end = min(items.count, (endPage + 1) * capacity)
        guard start < end else {
            return IconCacheWindow(apps: [], appIDs: [], folders: [], folderIDs: [])
        }
        return iconCacheWindow(covering: Array(items[start..<end]), maxCount: end - start)
    }

    /// Flatten an arbitrary item list into a bake/retain window (search results).
    private func iconCacheWindow(
        covering items: [LaunchpadItem],
        maxCount: Int
    ) -> IconCacheWindow {
        var apps: [AppInfo] = []
        var appIDs = Set<String>()
        var folders: [(AppFolder, [AppInfo])] = []
        var folderIDs = Set<String>()
        var seenApps = Set<String>()
        var counted = 0

        for item in items {
            guard counted < maxCount else { break }
            switch item {
            case .app(let app):
                if seenApps.insert(app.id).inserted {
                    apps.append(app)
                    appIDs.insert(app.id)
                    counted += 1
                }
            case .folder(let folder):
                let current = store.folder(withID: folder.id) ?? folder
                if folderIDs.insert(current.id).inserted {
                    let members = current.appIDs.compactMap { store.app(withID: $0) }
                    folders.append((current, members))
                    counted += 1
                }
            }
        }
        return IconCacheWindow(
            apps: apps,
            appIDs: appIDs,
            folders: folders,
            folderIDs: folderIDs
        )
    }

    private func pruneIconTextureCaches(appIDs: Set<String>, folderIDs: Set<String>) {
        iconTextures.retainOnly(appIDs: appIDs)
    }

    private func scheduleTextAtlasRebuildIfNeeded(
        apps: [AppInfo],
        scale: CGFloat,
        options: TextAtlas.Options
    ) {
        guard !apps.isEmpty else { return }
        let signature = TextAtlasSignature(apps: apps, scale: scale, options: options)
        guard lastTextSignature != signature, pendingTextSignature != signature else { return }

        textAtlasBuildTask?.cancel()
        pendingTextSignature = signature
        let source = textAtlas
        textAtlasBuildTask = Task.detached(priority: .utility) { [weak self] in
            let replacement = source.rebuilt(with: apps, scale: scale, options: options)
            guard !Task.isCancelled else { return }
            await self?.installTextAtlas(replacement, signature: signature)
        }
    }

    private func installTextAtlas(_ replacement: TextAtlas, signature: TextAtlasSignature) {
        guard pendingTextSignature == signature else { return }
        textAtlas.replaceContents(with: replacement)
        lastTextSignature = signature
        pendingTextSignature = nil
        textAtlasBuildTask = nil
        store.setApplyingRenderQuality(false)
        suppressLazyIconReveal = false
        startDisplayLink()
        needsDisplay = true
    }

    private func cancelTextAtlasBuild() {
        textAtlasBuildTask?.cancel()
        textAtlasBuildTask = nil
        pendingTextSignature = nil
    }

    private func finishResourcePrewarming(expectedSignature: IconPrewarmSignature) {
        guard !isResourcePrewarmingPaused,
              resourcePrewarmSignature == expectedSignature else { return }
        resourcePrewarmTask = nil
        store.setApplyingRenderQuality(false)
        suppressLazyIconReveal = false
        startDisplayLink()
        needsDisplay = true
    }

    private func refreshAfterPriorityPrewarming(expectedSignature: IconPrewarmSignature) {
        guard !isResourcePrewarmingPaused,
              resourcePrewarmSignature == expectedSignature else { return }
        startDisplayLink()
        needsDisplay = true
    }

    private func pauseResourcePrewarming() {
        isResourcePrewarmingPaused = true
        // A matching signature is only reusable after a plan completed. If its
        // task is still present, cancellation leaves work unfinished and the
        // next resume must create a replacement task.
        if resourcePrewarmTask != nil {
            resourcePrewarmSignature = nil
        }
        resourcePrewarmTask?.cancel()
        resourcePrewarmTask = nil
        firstPagePrepareTask?.cancel()
        firstPagePrepareTask = nil
    }

    private func resumeResourcePrewarming() {
        isResourcePrewarmingPaused = false
        resourcePrewarmSignature = nil
        scheduleResourcePrewarmingIfNeeded(prune: true)
    }

    private func signalFirstFrameRenderedIfNeeded() {
        guard !firstFrameWaiters.isEmpty else { return }
        let waiters = firstFrameWaiters
        firstFrameWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0() }
    }

    private func attachFirstFrameCompletion(to commandBuffer: MTLCommandBuffer) {
        guard !firstFrameWaiters.isEmpty, !isFirstFrameCompletionScheduled else { return }
        isFirstFrameCompletionScheduled = true
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let succeeded = buffer.status == .completed
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFirstFrameCompletionScheduled = false
                if succeeded {
                    self.isPrimingPresentationFrame = false
                    self.signalFirstFrameRenderedIfNeeded()
                } else {
                    // Keep the panel transparent and retry instead of starting
                    // presentation with a missing drawable.
                    self.startDisplayLink()
                    self.needsDisplay = true
                }
            }
        }
    }

    // MARK: Search transition

    /// Root tiles, every app (including folder members), and folder titles.
    /// Resident quality / performance keep this set so view swaps do not
    /// rebuild the atlas on the first fade-in frame.
    private func residentTextAtlasItems() -> [LaunchpadItem] {
        if let cached = cachedResidentTextAtlasItems {
            return cached
        }
        var items: [LaunchpadItem] = []
        var seen = Set<String>()
        func append(_ item: LaunchpadItem) {
            guard seen.insert(item.id).inserted else { return }
            items.append(item)
        }
        for item in store.launchpadItems {
            append(item)
        }
        for app in store.apps {
            append(.app(app))
        }
        cachedResidentTextAtlasItems = items
        return items
    }

    private func textAtlasApps(for items: [LaunchpadItem]) -> [AppInfo] {
        var result: [AppInfo] = []
        var seen = Set<String>()
        func append(_ app: AppInfo) {
            guard seen.insert(app.id).inserted else { return }
            result.append(app)
        }

        for item in items {
            switch item {
            case .app(let app):
                append(app)
            case .folder(let folder):
                if let cached = folderAppInfoCache[folder.id], cached.name == folder.name {
                    append(cached.app)
                } else {
                    let memberURL = folder.appIDs.lazy.compactMap { self.store.app(withID: $0)?.url }.first
                        ?? URL(fileURLWithPath: "/Applications")
                    let fakeApp = AppInfo(
                        id: folder.id,
                        name: folder.name,
                        url: memberURL,
                        bundleIdentifier: folder.id,
                        pinyin: .empty
                    )
                    folderAppInfoCache[folder.id] = (folder.name, fakeApp)
                    append(fakeApp)
                }
            }
        }
        return result
    }

    private func smoothstep(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    private func isRootDisplayCollection(_ items: [LaunchpadItem]) -> Bool {
        if store.isSearching { return false }
        if displayedFolderID != nil { return false }
        return true
    }

    private func slotIndex(for itemID: String, in items: [LaunchpadItem], fallbackIndex: Int) -> Int {
        if isRootDisplayCollection(items) {
            return store.rootGridSlotIndex(for: itemID) ?? fallbackIndex
        }
        return store.gridSlotIndex(for: itemID) ?? fallbackIndex
    }

    private func currentVisualSlotsMetadata(
        for targetFolderID: String?
    ) -> (isSearching: Bool, isInfiniteCanvas: Bool, isRootCustomPaging: Bool, rootPageCapacity: Int, customPages: [LaunchpadCustomPage]) {
        let isSearching = store.isSearching
        let isInfiniteCanvas = GridLayoutPreset.current.isInfiniteCanvas
        let isRootCustomPaging = !isSearching
            && targetFolderID == nil
            && !isInfiniteCanvas
            && store.isRootCustomPaging
        return (
            isSearching: isSearching,
            isInfiniteCanvas: isInfiniteCanvas,
            isRootCustomPaging: isRootCustomPaging,
            rootPageCapacity: isRootCustomPaging ? store.rootPageCapacity : 0,
            customPages: isRootCustomPaging ? store.customPages : []
        )
    }

    private func makeVisualSlotsSignature(
        displaySignature: AppListSignature,
        displayedFolderID targetFolderID: String?
    ) -> VisualSlotsSignature {
        let meta = currentVisualSlotsMetadata(for: targetFolderID)
        return VisualSlotsSignature(
            displaySignature: displaySignature,
            displayedFolderID: targetFolderID,
            isSearching: meta.isSearching,
            isInfiniteCanvas: meta.isInfiniteCanvas,
            isRootCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    private func visualSlotsMatchCurrentLayout(
        for items: [LaunchpadItem],
        displayedFolderID targetFolderID: String?
    ) -> Bool {
        guard let lastVisualSlotsSignature,
              reorderVisualSlots.count == items.count else { return false }
        let meta = currentVisualSlotsMetadata(for: targetFolderID)
        return lastVisualSlotsSignature.matches(
            items: items,
            displayedFolderID: targetFolderID,
            isSearching: meta.isSearching,
            isInfiniteCanvas: meta.isInfiniteCanvas,
            isRootCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    private func buildVisualSlotMap(for items: [LaunchpadItem]) -> [String: Double] {
        let meta = currentVisualSlotsMetadata(for: displayedFolderID)
        return LaunchpadVisualSlotMap.build(
            itemIDs: items.map(\.id),
            useCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    private func resetReorderVisualSlots(
        to items: [LaunchpadItem],
        displaySignature: AppListSignature? = nil
    ) {
        reorderVisualSlots = buildVisualSlotMap(for: items)
        isReorderAnimationActive = false
        lastVisualSlotsSignature = makeVisualSlotsSignature(
            displaySignature: displaySignature ?? AppListSignature(items: items),
            displayedFolderID: displayedFolderID
        )
    }

    private func synchronizeReorderVisualSlots(
        with items: [LaunchpadItem],
        precomputedTargetSlots: [String: Double]? = nil
    ) {
        if reorderVisualSlots.count == items.count,
           items.allSatisfy({ reorderVisualSlots[$0.id] != nil }) {
            return
        }
        lastVisualSlotsSignature = nil
        let targetSlots = precomputedTargetSlots ?? buildVisualSlotMap(for: items)
        let ids = Set(items.map(\.id))
        reorderVisualSlots = reorderVisualSlots.filter { ids.contains($0.key) }
        for (index, item) in items.enumerated() where reorderVisualSlots[item.id] == nil {
            reorderVisualSlots[item.id] = targetSlots[item.id] ?? Double(index)
        }
    }

    /// Replace the visible collection without discarding the current visual
    /// slots. Surviving icons then glide from their old cells to their new
    /// indices instead of snapping after folder membership changes.
    private func applyAnimatedLayout(
        _ items: [LaunchpadItem],
        emergingItemIDs: Set<String> = [],
        emergingFrom originSlot: Double? = nil
    ) {
        displayedItems = items
        let signature = AppListSignature(items: items)
        lastDisplaySignature = signature
        lastVisualSlotsSignature = nil
        let targetSlots = buildVisualSlotMap(for: items)
        if let originSlot {
            for id in emergingItemIDs where targetSlots[id] != nil {
                reorderVisualSlots[id] = originSlot
            }
        }
        synchronizeReorderVisualSlots(with: items, precomputedTargetSlots: targetSlots)
        isReorderAnimationActive = items.enumerated().contains { index, item in
            let slot = targetSlots[item.id] ?? Double(index)
            return abs((reorderVisualSlots[item.id] ?? slot) - slot) >= 0.001
        }
        if !isReorderAnimationActive {
            lastVisualSlotsSignature = makeVisualSlotsSignature(
                displaySignature: signature,
                displayedFolderID: displayedFolderID
            )
        } else {
            startDisplayLink()
        }
        needsDisplay = true
    }

    private func tickReorderAnimation(dt: CFTimeInterval) {
        guard !reorderVisualSlots.isEmpty else {
            isReorderAnimationActive = false
            return
        }
        if !isReorderAnimationActive,
           visualSlotsMatchCurrentLayout(for: displayedItems, displayedFolderID: displayedFolderID) {
            return
        }

        let targetSlots = buildVisualSlotMap(for: displayedItems)
        let step = 1 - exp(-dt * reorderAnimationRate)
        var active = false
        for (index, item) in displayedItems.enumerated() {
            let target = targetSlots[item.id] ?? Double(index)
            let current = reorderVisualSlots[item.id] ?? target
            let distance = target - current
            if abs(distance) < 0.001 {
                reorderVisualSlots[item.id] = target
            } else {
                reorderVisualSlots[item.id] = current + distance * step
                active = true
            }
        }
        isReorderAnimationActive = active
        if !active {
            lastVisualSlotsSignature = makeVisualSlotsSignature(
                displaySignature: lastDisplaySignature ?? AppListSignature(items: displayedItems),
                displayedFolderID: displayedFolderID
            )
        } else {
            lastVisualSlotsSignature = nil
        }
    }

    private func noteDisplayChangeIfNeeded() {
        let target = store.activeDisplayItems
        let targetFolderID = store.isSearching ? nil : store.openedFolderID
        let requestedFolderID: String?
        if let transition = folderTransition {
            requestedFolderID = transition.direction == .opening ? transition.folderID : nil
        } else if let pending = pendingFolderOpen {
            requestedFolderID = pending.folderID
        } else if pendingDisplayItems != nil {
            requestedFolderID = pendingDisplayFolderID
        } else {
            requestedFolderID = displayedFolderID
        }
        guard requestedFolderID != targetFolderID
                || lastDisplaySignature?.matches(target) != true else { return }
        let signature = AppListSignature(items: target)
        lastDisplaySignature = signature

        if displayedItems.isEmpty {
            displayedItems = target
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            pendingDisplayItems = nil
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
            return
        }

        if tryBeginFolderTransition(to: target, signature: signature) {
            return
        }
        if folderTransition != nil {
            finishFolderTransition()
            if lastDisplaySignature?.matches(target) == true {
                return
            }
        }
        if displayedFolderID == targetFolderID, signature.matches(displayedItems) {
            pendingDisplayItems = nil
            return
        }

        // An automatic-sort change on the infinite canvas contains the same
        // icons in a different order. Reuse their existing textures and move
        // their visual slots directly. Running this through the generic
        // fade/prewarm/prune transition delayed the reorder and could reveal
        // transient blank icons in lazy-texture mode.
        if GridLayoutPreset.current.isInfiniteCanvas,
           contentTransitionPhase == .idle,
           displayedFolderID == targetFolderID,
           displayedItems.count == target.count,
           Set(displayedItems.map(\.id)) == Set(target.map(\.id)) {
            if reorderVisualSlots.isEmpty {
                resetReorderVisualSlots(to: displayedItems)
            }
            pendingDisplayItems = nil
            applyAnimatedLayout(target)
            return
        }

        pendingDisplayItems = target
        pendingDisplayFolderID = targetFolderID
        switch contentTransitionPhase {
        case .idle:
            frozenPageOffset = currentPageOffset
            contentTransitionPhase = .fadingOut
            contentTransitionStart = CACurrentMediaTime()
            contentTransitionAlpha = 1
            startDisplayLink()
        case .fadingOut:
            break
        case .fadingIn:
            frozenPageOffset = currentPageOffset
            let already = 1 - CGFloat(contentTransitionAlpha)
            contentTransitionPhase = .fadingOut
            contentTransitionStart = CACurrentMediaTime()
                - contentTransitionHalfDuration * already
            startDisplayLink()
        }
        // Kick low-memory baking for the incoming list (search/folder) during fade-out
        // so icons are ready when the new grid fades in.
        if IconRenderQuality.current.usesLazyTextureLoading {
            resourcePrewarmSignature = nil
            lastTextureWindowPage = -1
            isResourcePrewarmingPaused = false
            scheduleLazyResourcePrewarming(
                around: max(0, Int(store.pageOffset.rounded())),
                prune: false
            )
        }
    }

    private func tickContentTransition(now: CFTimeInterval) {
        guard contentTransitionPhase != .idle else { return }
        let t = CGFloat((now - contentTransitionStart) / contentTransitionHalfDuration)
        switch contentTransitionPhase {
        case .idle:
            break
        case .fadingOut:
            contentTransitionAlpha = Float(1 - smoothstep(t))
            if t >= 1 {
                let wasDisplayingFolder = displayedFolderID != nil
                displayedItems = pendingDisplayItems ?? store.activeDisplayItems
                displayedFolderID = store.isSearching ? nil : store.openedFolderID
                if wasDisplayingFolder && store.openedFolderID == nil {
                    if GridLayoutPreset.current.isInfiniteCanvas, let snapshot = lastFolderSource {
                        let rootItems = store.isSearching ? store.launchpadItems : displayedItems
                        restoreRootCanvas(snapshot, items: rootItems)
                    }
                    lastFolderSource = nil
                }
                resetReorderVisualSlots(to: displayedItems)
                pendingDisplayItems = nil
                currentPageOffset = store.pageOffset
                frozenPageOffset = store.pageOffset
                contentTransitionPhase = .fadingIn
                contentTransitionStart = now
                contentTransitionAlpha = 0
                // Search / folder swaps change the visible app set. Refresh the
                // low-memory texture window immediately or results stay blank.
                if IconRenderQuality.current.usesLazyTextureLoading {
                    resourcePrewarmSignature = nil
                    lastTextureWindowPage = -1
                    isResourcePrewarmingPaused = false
                    scheduleLazyResourcePrewarming(
                        around: max(0, Int(store.pageOffset.rounded())),
                        prune: true
                    )
                }
            }
        case .fadingIn:
            contentTransitionAlpha = Float(smoothstep(t))
            if t >= 1 {
                contentTransitionAlpha = 1
                contentTransitionPhase = .idle
                if displayedFolderID != (store.isSearching ? nil : store.openedFolderID)
                    || lastDisplaySignature?.matches(displayedItems) != true {
                    lastDisplaySignature = nil
                    noteDisplayChangeIfNeeded()
                }
            }
        }
    }

    // MARK: Folder open / close morph

    /// Intercept a root ↔ folder swap and play the iOS-style expand instead of
    /// the generic fade. Search and reduced-motion still use the fade.
    private func tryBeginFolderTransition(
        to target: [LaunchpadItem],
        signature: AppListSignature
    ) -> Bool {
        guard store.isPresented,
              store.layoutMode.isUser,
              !store.isSearching,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return false
        }

        let nextFolderID = store.openedFolderID

        // 1. If an active transition is already in progress, handle interruption/reversal:
        if var active = folderTransition {
            if nextFolderID == nil {
                // Requested to close folder while transition is running
                if active.direction == .closing {
                    return true
                }
                reverseFolderTransition(&active, to: .closing)
                active.rootItems = target
                folderTransition = active
                startDisplayLink()
                needsDisplay = true
                lastDisplaySignature = signature
                return true
            } else if nextFolderID == active.folderID {
                // Requested to reopen the same folder while transition is running
                if active.direction == .opening {
                    return true
                }
                reverseFolderTransition(&active, to: .opening)
                folderTransition = active
                startDisplayLink()
                needsDisplay = true
                lastDisplaySignature = signature
                return true
            } else {
                // Switching to a different folder: finish current transition cleanly first
                finishFolderTransition()
            }
        }

        if let pending = pendingFolderOpen {
            if nextFolderID == nil {
                pendingFolderOpen = nil
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
                lastFolderSource = nil
                folderDrawableProvider.invalidate()
                folderCoordinator?.dismissFolderDepthBackdrop()
                lastDisplaySignature = signature
                return true
            } else if nextFolderID == pending.folderID {
                if signature != pending.signature {
                    pendingFolderOpen = PendingFolderOpen(
                        folderID: pending.folderID,
                        target: target,
                        signature: signature,
                        rootItems: pending.rootItems,
                        rootPageOffset: pending.rootPageOffset,
                        canvasScale: pending.canvasScale,
                        canvasPan: pending.canvasPan,
                        canvasAdaptive: pending.canvasAdaptive,
                        source: pending.source
                    )
                }
                return true
            } else {
                pendingFolderOpen = nil
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
            }
        }

        if nextFolderID == displayedFolderID {
            return false
        }

        if let nextFolderID, displayedFolderID == nil {
            if IconRenderQuality.current == .quality,
               folderCoordinator?.isDepthBackdropActive != true,
               folderCoordinator?.isDepthBackdropFailed != true {
                prepareAndBakeFolderBackdrop(folderID: nextFolderID, target: target, signature: signature)
                lastDisplaySignature = signature
                return true
            }
            if beginFolderOpenTransition(folderID: nextFolderID, target: target) {
                lastDisplaySignature = signature
                return true
            }
            return false
        }

        if nextFolderID == nil, let previous = displayedFolderID {
            if beginFolderCloseTransition(folderID: previous, target: target) {
                lastDisplaySignature = signature
                return true
            }
        }
        return false
    }

    private func prepareAndBakeFolderBackdrop(
        folderID: String,
        target: [LaunchpadItem],
        signature: AppListSignature
    ) {
        let rootItems = displayedItems
        let rootPageOffset = currentPageOffset
        let rootCanvasScale = canvasScale
        let rootCanvasPan = canvasPan
        let rootCanvasAdaptive = canvasStateUsesAdaptiveLayout
        let source = folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            useVisualSlots: true
        )
        frozenPageOffset = rootPageOffset
        if let source {
            lastFolderSource = FolderSourceSnapshot(
                folderID: folderID,
                center: source.center,
                size: source.size,
                rootPageOffset: rootPageOffset,
                canvasScale: rootCanvasScale,
                canvasPan: rootCanvasPan,
                canvasAdaptive: rootCanvasAdaptive,
                boundsSize: bounds.size
            )
        }
        pendingFolderOpen = PendingFolderOpen(
            folderID: folderID,
            target: target,
            signature: signature,
            rootItems: rootItems,
            rootPageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            source: source
        )
        prepareFolderTransitionResources(folderID: folderID, folderItems: target, prewarmItems: target)
        if let surface = layer as? CAMetalLayer {
            folderDrawableProvider.prefetch(from: surface)
        }
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        folderCoordinator?.bakeFolderTransitionBackdrop(
            folderID: folderID,
            generation: folderTransitionGeneration,
            rootItems: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive
        )
        startDisplayLink()
    }

    func handleBackdropReady(isReady: Bool) {
        if let pending = pendingFolderOpen {
            pendingFolderOpen = nil
            if store.openedFolderID == pending.folderID {
                if !beginFolderOpenTransition(
                    folderID: pending.folderID,
                    target: pending.target,
                    pendingSnapshot: pending
                ) {
                    finishFolderTransition()
                }
            } else {
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
                if store.openedFolderID == nil {
                    lastFolderSource = nil
                }
            }
        }
        startDisplayLink()
        needsDisplay = true
    }

    @discardableResult
    private func beginFolderOpenTransition(
        folderID: String,
        target: [LaunchpadItem],
        pendingSnapshot: PendingFolderOpen? = nil
    ) -> Bool {
        if var active = folderTransition, active.folderID == folderID {
            reverseFolderTransition(&active, to: .opening)
            folderTransition = active
            startDisplayLink()
            needsDisplay = true
            return true
        }

        let rootItems = pendingSnapshot?.rootItems ?? displayedItems
        let rootPageOffset = pendingSnapshot?.rootPageOffset ?? currentPageOffset
        let rootCanvasScale = pendingSnapshot?.canvasScale ?? canvasScale
        let rootCanvasPan = pendingSnapshot?.canvasPan ?? canvasPan
        let rootCanvasAdaptive = pendingSnapshot?.canvasAdaptive ?? canvasStateUsesAdaptiveLayout
        let source = pendingSnapshot?.source ?? folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            useVisualSlots: true
        )
        guard let source else { return false }

        lastFolderSource = FolderSourceSnapshot(
            folderID: folderID,
            center: source.center,
            size: source.size,
            rootPageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            boundsSize: bounds.size
        )
        frozenPageOffset = rootPageOffset
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        pendingDisplayItems = nil
        hasDrawnFolderFrame = false
        isFolderCloseInputLocked = false
        isMouseDownSwallowedDuringLock = false
        isRightMouseDownSwallowedDuringLock = false
        settlingFolderPreviewSeeds = nil
        folderTransition = FolderTransition(
            direction: .opening,
            folderID: folderID,
            sourceCenter: source.center,
            sourceSize: source.size,
            rootItems: rootItems,
            folderItems: target,
            rootPageOffset: rootPageOffset,
            folderPageOffset: 0,
            rootCanvasScale: rootCanvasScale,
            rootCanvasPan: rootCanvasPan,
            rootCanvasAdaptive: rootCanvasAdaptive,
            startTime: 0,
            duration: folderOpenDuration,
            startProgress: 0,
            targetProgress: 1,
            progress: 0
        )
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        prepareFolderTransitionResources(folderID: folderID, folderItems: target, prewarmItems: target)
        store.setFolderTransitionActive(true)
        if IconRenderQuality.current == .quality,
           folderCoordinator?.isDepthBackdropActive != true,
           folderCoordinator?.isDepthBackdropBaking != true {
            folderCoordinator?.bakeFolderTransitionBackdrop(
                folderID: folderID,
                generation: folderTransitionGeneration,
                rootItems: rootItems,
                pageOffset: rootPageOffset,
                canvasScale: rootCanvasScale,
                canvasPan: rootCanvasPan,
                canvasAdaptive: rootCanvasAdaptive
            )
        }
        startDisplayLink()
        needsDisplay = true
        return true
    }

    @discardableResult
    private func beginFolderCloseTransition(
        folderID: String,
        target: [LaunchpadItem]
    ) -> Bool {
        if var active = folderTransition, active.folderID == folderID {
            reverseFolderTransition(&active, to: .closing)
            active.rootItems = target
            folderTransition = active
            startDisplayLink()
            needsDisplay = true
            return true
        }

        let source = resolvedFolderSource(folderID: folderID, rootItems: target)
        guard let source else { return false }

        frozenPageOffset = currentPageOffset
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        pendingDisplayItems = nil
        hasDrawnFolderFrame = false
        isFolderCloseInputLocked = true
        settlingFolderPreviewSeeds = nil
        folderTransition = FolderTransition(
            direction: .closing,
            folderID: folderID,
            sourceCenter: source.center,
            sourceSize: source.size,
            rootItems: target,
            folderItems: displayedItems,
            rootPageOffset: source.pageOffset,
            folderPageOffset: store.lastClosedFolderPageOffset ?? currentPageOffset,
            rootCanvasScale: source.canvasScale,
            rootCanvasPan: source.canvasPan,
            rootCanvasAdaptive: source.canvasAdaptive,
            startTime: 0,
            duration: folderCloseDuration,
            startProgress: 1,
            targetProgress: 0,
            progress: 1
        )
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        prepareFolderTransitionResources(folderID: folderID, folderItems: displayedItems, prewarmItems: target)
        store.setFolderTransitionActive(true)
        startDisplayLink()
        needsDisplay = true
        return true
    }

    private func reverseFolderTransition(
        _ transition: inout FolderTransition,
        to direction: FolderTransition.Direction
    ) {
        guard transition.direction != direction else { return }
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        transition.direction = direction
        if direction == .closing {
            isFolderCloseInputLocked = true
        } else {
            isFolderCloseInputLocked = false
            isMouseDownSwallowedDuringLock = false
            isRightMouseDownSwallowedDuringLock = false
        }
        let now = CACurrentMediaTime()
        let currentP = transition.progress
        transition.startProgress = currentP
        transition.targetProgress = direction == .opening ? 1 : 0

        let totalDistance = abs(transition.targetProgress - transition.startProgress)
        let baseDuration = direction == .opening ? folderOpenDuration : folderCloseDuration
        transition.duration = max(0.12, baseDuration * Double(totalDistance))
        transition.startTime = now
        transition.hasDrawnSettledFrame = false
        transition.settledWaitStartTime = nil
    }

    private func appInfo(forID id: String) -> AppInfo? {
        store.app(withID: id) ?? iconTextures.app(forID: id)
    }

    private func prepareFolderTransitionResources(
        folderID: String,
        folderItems: [LaunchpadItem],
        prewarmItems: [LaunchpadItem]
    ) {
        var previewApps: [AppInfo] = []
        for item in folderItems.prefix(FolderPreviewLayout.capacity) {
            if case .app(let app) = item {
                previewApps.append(app)
            }
        }
        let appName = effectiveAppearance.name.rawValue
        let nativePreviewMap = folderCoordinator?.lookupFolderPreviewImages(for: folderID)
        var retainedImages: [CGImage] = []
        var retainedMap: [String: CGImage] = [:]
        for app in previewApps {
            if let img = nativePreviewMap?[app.id]
                ?? AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: appName, allowFallback: true) {
                retainedImages.append(img)
                retainedMap[app.id] = img
            } else {
                AppIconImageProvider.shared.prepare(app: app)
                if let img = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: appName, allowFallback: true) {
                    retainedImages.append(img)
                    retainedMap[app.id] = img
                }
            }
        }
        if var transition = folderTransition {
            transition.retainedPreviewImages = retainedImages
            transition.retainedPreviewImagesByAppID = retainedMap
            folderTransition = transition
        }

        guard IconRenderQuality.current.usesLazyTextureLoading else { return }
        resourcePrewarmSignature = nil
        lastTextureWindowPage = -1
        isResourcePrewarmingPaused = false
        let appIDs = Set(prewarmItems.compactMap { item -> String? in
            if case .app(let app) = item { return app.id }
            return nil
        })
        iconTextures.expandAllowedAppIDs(appIDs)
        scheduleLazyResourcePrewarming(
            around: max(0, Int(store.pageOffset.rounded())),
            prune: false
        )
    }

    private func tickFolderTransition(now: CFTimeInterval) {
        guard var transition = folderTransition else { return }

        if transition.startTime <= 0 {
            transition.startTime = now
        }
        let elapsed = max(0, now - transition.startTime)
        let raw = CGFloat(elapsed / max(transition.duration, 0.001))
        let clamped = min(max(raw, 0), 1)
        let eased = folderOpenEase(clamped)
        transition.progress = transition.startProgress + (transition.targetProgress - transition.startProgress) * eased

        if IconRenderQuality.current == .quality {
            folderCoordinator?.updateFolderTransitionProgress(transition.progress)
        }
        if raw >= 1 {
            transition.progress = transition.targetProgress
            // Draw one settled morph frame that matches the destination grid,
            // then swap on the next tick. Switching on this frame made icons
            // flash as they jumped from the interpolator onto buildGrid.
            if transition.hasDrawnSettledFrame {
                if transition.settledWaitStartTime == nil {
                    transition.settledWaitStartTime = now
                }
                if evaluateSettledFolderTransition(transition, now: now).shouldFinish {
                    finishFolderTransition()
                    return
                }
            } else {
                transition.hasDrawnSettledFrame = true
                transition.settledWaitStartTime = now
            }
        }
        folderTransition = transition
        startDisplayLink()
    }

    private func evaluateSettledFolderTransition(
        _ transition: FolderTransition,
        now: CFTimeInterval
    ) -> FolderTransitionSettleOutcome {
        guard transition.hasDrawnSettledFrame else {
            return .waitForSettledFrame
        }
        let previewsReady: Bool
        if transition.direction == .closing {
            previewsReady = folderCoordinator?.areClosingFolderPreviewsReady(for: transition.folderID) ?? true
        } else {
            previewsReady = true
        }
        let waited = transition.settledWaitStartTime.map { max(0, now - $0) } ?? 0
        return FolderTransitionSettlePolicy.evaluate(
            direction: transition.direction,
            hasDrawnSettledFrame: transition.hasDrawnSettledFrame,
            previewsReady: previewsReady,
            waitedDuration: waited
        )
    }

    private func finishFolderTransition() {
        let open = store.openedFolderID != nil && !store.isSearching
        if !open, let transition = folderTransition, transition.direction == .closing {
            var seeds = transition.retainedPreviewImagesByAppID
            if let foregroundSeeds = folderCoordinator?.lookupForegroundFolderPreviewImages(for: transition.folderID) {
                seeds.merge(foregroundSeeds) { current, _ in current }
            }
            settlingFolderPreviewSeeds = seeds.isEmpty ? nil : (folderID: transition.folderID, images: seeds)
        } else {
            settlingFolderPreviewSeeds = nil
        }
        let items = store.activeDisplayItems
        displayedItems = items
        displayedFolderID = open ? store.openedFolderID : nil
        lastDisplaySignature = AppListSignature(items: items)
        resetReorderVisualSlots(to: items)
        currentPageOffset = store.pageOffset
        frozenPageOffset = store.pageOffset
        if GridLayoutPreset.current.isInfiniteCanvas {
            if open {
                applyFolderOpenCanvas(itemCount: items.count)
            } else if let snapshot = lastFolderSource {
                restoreRootCanvas(snapshot)
            }
        }
        if !open {
            lastFolderSource = nil
        }
        folderTransition = nil
        pendingFolderOpen = nil
        store.setFolderTransitionActive(false)
        pendingFolderTransitionEnd = true
        pendingFolderTransitionGeneration = folderTransitionGeneration
        folderTransitionPresentationGate.arm(
            generation: folderTransitionGeneration,
            requiresRootFrame: !open
        )
        if !open {
            isFolderCloseInputLocked = true
            scheduleFolderCloseSettleWatchdog(generation: folderTransitionGeneration)
        } else {
            isFolderCloseInputLocked = false
            isMouseDownSwallowedDuringLock = false
            isRightMouseDownSwallowedDuringLock = false
        }
        // Morph drawing does not record lazy-reveal misses. Drop any that
        // arrived mid-flight so the settled grid does not fade the same icons
        // in again and flash after they reach full size.
        for item in items {
            iconsMissingTexture.remove(item.id)
            iconRevealStartedAt.removeValue(forKey: item.id)
        }
        if lastDisplaySignature?.matches(store.activeDisplayItems) != true {
            lastDisplaySignature = nil
            noteDisplayChangeIfNeeded()
        }
        if let pending = pendingAppearanceChange {
            pendingAppearanceChange = nil
            handleEffectiveAppearanceChange(pending)
        }
    }

    private func disarmFolderTransitionPresentationGate() {
        folderTransitionPresentationGate.disarm()
        folderCloseRetry.cancel()
    }

    private func scheduleFolderCloseSettleWatchdog(generation: UInt64) {
        folderCloseRetry.startIfNeeded(while: { [weak self] in
            guard let self else { return false }
            return self.folderTransitionPresentationGate.shouldContinuePresentationRetry(
                expectedGeneration: generation,
                currentGeneration: self.folderTransitionGeneration,
                hasPendingTransitionEnd: self.pendingFolderTransitionEnd,
                isInputLocked: self.isFolderCloseInputLocked,
                isWindowPresented: self.store.isPresented,
                isWindowVisible: self.window?.isVisible == true
            )
        }, redraw: { [weak self] in
            self?.needsDisplay = true
        })
    }

    func syncFolderDepthBackdropIfNeeded() {
        guard store.isPresented,
              IconRenderQuality.current == .quality,
              let folderID = store.openedFolderID,
              !store.isSearching,
              folderTransition == nil,
              pendingFolderOpen == nil,
              folderCoordinator?.isDepthBackdropBaking != true,
              folderCoordinator?.isDepthBackdropFailed != true else {
            return
        }
        let rootItems = store.displayItems
        let rootPageOffset = lastFolderSource?.rootPageOffset ?? Double(store.currentPage)
        let scale = lastFolderSource?.canvasScale ?? canvasScale
        let pan = lastFolderSource?.canvasPan ?? canvasPan
        let adaptive = lastFolderSource?.canvasAdaptive ?? canvasStateUsesAdaptiveLayout

        folderCoordinator?.bakeFolderTransitionBackdrop(
            folderID: folderID,
            generation: folderTransitionGeneration,
            rootItems: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: scale,
            canvasPan: pan,
            canvasAdaptive: adaptive
        )
        folderCoordinator?.updateFolderTransitionProgress(1.0)
        needsDisplay = true
        startDisplayLink()
    }

    private func applyFolderOpenCanvas(itemCount: Int) {
        let metrics = InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: true,
            maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
            safeInsets: store.safeInsets
        )
        let scale = max(metrics.fittedScale, 0.12)
        canvasScale = scale
        canvasPan = .zero
        resetCanvasMotion()
        canvasStatePreset = GridLayoutPreset.current
        canvasStateItemCount = itemCount
        canvasStateSignature = AppListSignature(items: displayedItems)
        canvasStateUsesAdaptiveLayout = true
        canvasStateSize = bounds.size
        canvasZoomAnchor = metrics.viewportCenter
        canvasRippleCenter = metrics.viewportCenter
        canvasRippleReferenceScale = scale
        canvasRippleReferencePan = .zero
        store.setInfiniteCanvasNavigationColumns(metrics.columnCount)
    }

    private func restoreRootCanvas(
        _ snapshot: FolderSourceSnapshot,
        items: [LaunchpadItem]? = nil
    ) {
        let resolvedItems = items ?? displayedItems
        canvasScale = snapshot.canvasScale
        canvasPan = snapshot.canvasPan
        resetCanvasMotion()
        canvasStatePreset = GridLayoutPreset.current
        canvasStateItemCount = resolvedItems.count
        canvasStateSignature = AppListSignature(items: resolvedItems)
        canvasStateUsesAdaptiveLayout = snapshot.canvasAdaptive
        canvasStateSize = bounds.size
        store.setInfiniteCanvasNavigationColumns(
            infiniteCanvasMetrics(itemCount: resolvedItems.count).columnCount
        )
    }

    private func folderOpenEase(_ t: CGFloat) -> CGFloat {
        let x = min(max(t, 0), 1)
        let inv = 1 - x
        return 1 - inv * inv * inv
    }

    private func folderMix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private func folderMix(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: folderMix(a.x, b.x, t), y: folderMix(a.y, b.y, t))
    }

    private func folderMix(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(
            x: folderMix(a.origin.x, b.origin.x, t),
            y: folderMix(a.origin.y, b.origin.y, t),
            width: folderMix(a.width, b.width, t),
            height: folderMix(a.height, b.height, t)
        )
    }

    private func folderIconPresentation(
        folderID: String,
        items: [LaunchpadItem],
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool,
        useVisualSlots: Bool
    ) -> (center: CGPoint, size: CGFloat)? {
        guard let index = items.firstIndex(where: { $0.id == folderID }) else {
            return nil
        }
        let slotIndex = store.rootGridSlotIndex(for: folderID) ?? index
        let visualIndex = useVisualSlots
            ? (reorderVisualSlots[folderID] ?? Double(slotIndex))
            : Double(slotIndex)
        if GridLayoutPreset.current.isInfiniteCanvas {
            let metrics = InfiniteCanvasMetrics(
                size: bounds.size,
                itemCount: items.count,
                adaptsToItemCount: canvasAdaptive,
                maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
                safeInsets: store.safeInsets
            )
            let center = metrics.screenCenter(
                globalIndex: visualIndex,
                scale: canvasScale,
                pan: canvasPan
            )
            return (center, 128 * canvasScale)
        }
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        return (
            metrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset),
            metrics.iconSize
        )
    }

    private func resolvedFolderSource(
        folderID: String,
        rootItems: [LaunchpadItem]
    ) -> (
        center: CGPoint,
        size: CGFloat,
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool
    )? {
        let snapshot = lastFolderSource
        let pageOffset = snapshot?.folderID == folderID
            ? snapshot!.rootPageOffset
            : store.pageOffset
        let canvasScale = snapshot?.folderID == folderID
            ? snapshot!.canvasScale
            : self.canvasScale
        let canvasPan = snapshot?.folderID == folderID
            ? snapshot!.canvasPan
            : self.canvasPan
        let canvasAdaptive = snapshot?.folderID == folderID
            ? snapshot!.canvasAdaptive
            : false
        if let live = folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: pageOffset,
            canvasScale: canvasScale,
            canvasPan: canvasPan,
            canvasAdaptive: canvasAdaptive,
            useVisualSlots: false
        ) {
            return (
                live.center,
                live.size,
                pageOffset,
                canvasScale,
                canvasPan,
                canvasAdaptive
            )
        }
        guard let snapshot, snapshot.folderID == folderID else { return nil }
        let sx = bounds.width / max(snapshot.boundsSize.width, 1)
        let sy = bounds.height / max(snapshot.boundsSize.height, 1)
        return (
            CGPoint(x: snapshot.center.x * sx, y: snapshot.center.y * sy),
            snapshot.size * min(sx, sy),
            snapshot.rootPageOffset,
            snapshot.canvasScale,
            snapshot.canvasPan,
            snapshot.canvasAdaptive
        )
    }

    private struct CachedFolderDestinationLayout {
        var boundsSize: CGSize
        var safeInsets: LaunchpadSafeInsets
        var itemCount: Int
        var pageOffset: Double
        var layout: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
    }
    private var cachedFolderDestinationLayout: CachedFolderDestinationLayout?

    private func folderOpenDestinationLayout(
        itemCount: Int,
        pageOffset: Double = 0
    ) -> (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics) {
        if let cached = cachedFolderDestinationLayout,
           cached.boundsSize == bounds.size,
           cached.safeInsets == store.safeInsets,
           cached.itemCount == itemCount,
           cached.pageOffset == pageOffset {
            return cached.layout
        }
        let cardMetrics = FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: itemCount
        )
        let centers = (0..<itemCount).map {
            cardMetrics.iconCenter(globalIndex: Double($0), pageOffset: pageOffset)
        }
        let layout = (centers, cardMetrics.iconSize, cardMetrics)
        cachedFolderDestinationLayout = CachedFolderDestinationLayout(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: itemCount,
            pageOffset: pageOffset,
            layout: layout
        )
        return layout
    }

    private func buildFolderTransition(
        alphaScale: Float,
        now: CFTimeInterval,
        metrics: GridMetrics,
        midX: CGFloat,
        midY: CGFloat,
        iconDrawTextures: inout [MTLTexture],
        iconDrawNextTextures: inout [MTLTexture],
        iconSprites: inout [SpriteInstance],
        labelsBySheet: inout [[SpriteInstance]],
        folderPlates: inout [FolderPlateModel]
    ) {
        clippedFolderIconCount = 0
        activeFolderCardMetricsForScissor = nil
        guard let transition = folderTransition else { return }
        let local = min(max(transition.progress, 0), 1)
        let hasBackdrop = (IconRenderQuality.current == .quality) && (folderCoordinator?.isDepthBackdropActive ?? false)
        if !hasBackdrop {
            let recede = 1 - 0.09 * local
            // Drop the root grid quickly so it does not sit under the flying icons.
            let rootAlpha = Float(max(0, 1 - local / 0.22))
            let preset = GridLayoutPreset.current
            let rootCapacity = preset.columns * preset.exportedRows(itemCount: transition.rootItems.count)
            var rootStyle = GridDrawStyle(
                recedeTowardCenter: recede,
                extraAlpha: rootAlpha,
                extraIconScale: 1 - 0.05 * local,
                suppressPerIconMotion: true,
                hiddenIDs: [transition.folderID],
                hideLabels: false,
                overridePageCapacity: rootCapacity
            )
            if GridLayoutPreset.current.isInfiniteCanvas {
                rootStyle.restCanvas = (
                    InfiniteCanvasMetrics(
                        size: bounds.size,
                        itemCount: transition.rootItems.count,
                        adaptsToItemCount: transition.rootCanvasAdaptive,
                        maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
                        safeInsets: store.safeInsets
                    ),
                    transition.rootCanvasScale,
                    transition.rootCanvasPan
                )
            }
            _ = buildGrid(
                items: transition.rootItems,
                pageOffset: transition.rootPageOffset,
                alphaScale: alphaScale,
                now: now,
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
        }

        let destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
        if let cached = transition.destinationLayout {
            destination = cached
        } else {
            let layout = folderOpenDestinationLayout(
                itemCount: transition.folderItems.count,
                pageOffset: transition.folderPageOffset
            )
            folderTransition?.destinationLayout = layout
            destination = layout
        }
        let cardMetrics = destination.cardMetrics
        let padSize = transition.sourceSize * 0.8125
        let sourcePadRect = CGRect(
            x: transition.sourceCenter.x - padSize * 0.5,
            y: transition.sourceCenter.y - padSize * 0.5,
            width: padSize,
            height: padSize
        )
        let sourceCornerRadius = padSize * 0.225
        let targetPadRect = cardMetrics.cardRect
        let targetCornerRadius = cardMetrics.cardCornerRadius

        let currentCardRect = folderMix(sourcePadRect, targetPadRect, local)
        let currentCornerRadius = folderMix(sourceCornerRadius, targetCornerRadius, local)

        let sourcePageFade: Float
        if GridLayoutPreset.current.isInfiniteCanvas {
            sourcePageFade = 1.0
        } else {
            sourcePageFade = Float(max(
                0,
                min(1, 1.15 - abs(transition.sourceCenter.x - midX) / max(bounds.width, 1))
            ))
        }
        let currentFolderFade = Float(1.0 - local) * sourcePageFade + Float(local) * 1.0

        let isAtSourceRest = (local < 0.001)
        let previewMembers = transition.folderItems.prefix(FolderPreviewLayout.capacity).compactMap { item -> AppInfo? in
            if case .app(let app) = item { return app }
            return nil
        }
        folderPlates.append(
            FolderPlateModel(
                id: "opened-folder-" + transition.folderID,
                rect: currentCardRect,
                alpha: alphaScale * currentFolderFade,
                members: previewMembers,
                previewVisible: isAtSourceRest,
                iconSize: 0,
                customCornerRadius: currentCornerRadius
            )
        )

        // Resolve the foreground preview owner from the plate update for this frame.
        let backdropAlpha = Float(local) * 0.28 * alphaScale
        let foregroundOwnedPreviewIDs = folderCoordinator?.updateFolderPlates(folderPlates, backdropAlpha: backdropAlpha) ?? []

        let showLabels = UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true
        let itemScale = transition.sourceSize / max(metrics.iconSize, 1)
        let startScale = GridLayoutPreset.current.isInfiniteCanvas
            ? min(itemScale, 1)
            : itemScale
        let targetScale: CGFloat = 1.57
        let currentScale = folderMix(startScale, targetScale, local)
        let formalTitleScale = currentScale / targetScale

        let targetTitleCenter = CGPoint(
            x: cardMetrics.titleRect.midX,
            y: cardMetrics.titleRect.midY
        )

        // Mid-flight title crossfade window: 40% ~ 60%
        let crossfadeT: CGFloat
        if local <= 0.40 {
            crossfadeT = 0
        } else if local >= 0.60 {
            crossfadeT = 1
        } else {
            crossfadeT = (local - 0.40) / 0.20
        }

        let baseTitleAlpha: Float = (showLabels
            ? alphaScale * 0.95
            : alphaScale * Float(local) * 0.95) * currentFolderFade

        let titleCenterX = transition.sourceCenter.x
        let labelHeight = textAtlas.layouts[transition.folderID].map {
            labelsBySheet.indices.contains($0.sheet) ? $0.heightPoints * 0.5 * startScale : 11 * startScale
        } ?? (11 * startScale)
        let sourceLabelCenter = CGPoint(
            x: titleCenterX,
            y: transition.sourceCenter.y + transition.sourceSize * 0.5 + 6 + labelHeight
        )
        let currentCenter = folderMix(sourceLabelCenter, targetTitleCenter, local)

        if let label = textAtlas.layouts[transition.folderID],
           labelsBySheet.indices.contains(label.sheet) {
            let snapToPixels = local == 0 && abs(currentScale - 1) < 0.001
            let size = snapToPixels
                ? pixelAlignedLabelSize(label)
                : CGSize(
                    width: label.widthPoints * currentScale,
                    height: label.heightPoints * currentScale
                )

            let textureTitleAlpha = baseTitleAlpha * Float(1.0 - crossfadeT)
            if textureTitleAlpha > 0.01 {
                labelsBySheet[label.sheet].append(
                    .label(
                        center: currentCenter,
                        size: size,
                        uv: label.uv,
                        alpha: textureTitleAlpha,
                        snapToPixels: snapToPixels
                    )
                )
            }
        }

        let formalTitleAlpha = baseTitleAlpha * Float(crossfadeT)
        let folderName = store.folder(withID: transition.folderID)?.name ?? ""
        currentFolderTitleState = FolderTitleTransitionState(
            folderID: transition.folderID,
            folderName: folderName,
            center: currentCenter,
            scale: formalTitleScale,
            alpha: CGFloat(formalTitleAlpha),
            targetRect: cardMetrics.titleRect,
            isFullyOpen: false
        )

        let fullUV = SIMD4<Float>(0, 0, 1, 1)
        let miniSize = FolderPreviewLayout.miniSize(in: transition.sourceSize)

        func previewGeometry(index: Int) -> (center: CGPoint, size: CGFloat) {
            let rawCenter = FolderPreviewLayout.miniCenter(
                index: index,
                folderCenter: transition.sourceCenter,
                folderSize: transition.sourceSize,
                yIncreasesDown: true
            )
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let originX = ((rawCenter.x - miniSize * 0.5) * scale).rounded() / scale
            let originY = ((rawCenter.y - miniSize * 0.5) * scale).rounded() / scale
            let snappedSize = (miniSize * scale).rounded() / scale
            return (CGPoint(x: originX + snappedSize * 0.5, y: originY + snappedSize * 0.5), snappedSize)
        }

        let activePage = max(0, Int(round(transition.folderPageOffset)))
        let pageCapacity = cardMetrics.pageCapacity
        let pageStartIndex = activePage * pageCapacity
        let pageEndIndex = min(transition.folderItems.count, pageStartIndex + pageCapacity)

        if pageStartIndex < pageEndIndex {
            for index in pageStartIndex..<pageEndIndex {
                let item = transition.folderItems[index]
                guard case .app(let app) = item else { continue }
                let isPreviewIcon = (activePage == 0 && index < FolderPreviewLayout.capacity)

                if isPreviewIcon && foregroundOwnedPreviewIDs.contains(app.id) {
                    // The foreground plate owns this preview slot for the current frame.
                    continue
                }

                // Tail-end culling: non-preview icons fade out quickly when collapsing
                // and should not draw once clustered near the collapsed center.
                guard let pose = folderTransitionItemPose(
                    index: index,
                    local: local,
                    transition: transition,
                    destination: destination,
                    activePage: activePage,
                    miniSize: miniSize,
                    midX: midX,
                    midY: midY,
                    snapScale: windowScale
                ) else {
                    continue
                }
                let iconAlpha: CGFloat = isPreviewIcon
                    ? 1.0
                    : min(1.0, (local - 0.20) / 0.80)
                let center = pose.center
                let size = pose.size
                let iconSlice = iconTextures.cachedTexture(for: app)
                let iconAlphaScale: Float = isPreviewIcon ? currentFolderFade : 1.0
                let drawnAlpha = alphaScale * Float(iconAlpha) * iconAlphaScale
                if let iconSlice, drawnAlpha > 0.01 {
                    iconDrawTextures.append(iconSlice.texture)
                    iconDrawNextTextures.append(iconSlice.texture)
                    let iconKind: Float = (isPreviewIcon && local < 0.35) ? 3 : 1
                    let snapToPixels = isPreviewIcon && local < 0.1
                    iconSprites.append(
                        SpriteInstance(
                            centerSize: SIMD4(Float(center.x), Float(center.y), Float(size), Float(size)),
                            uvRect: fullUV,
                            kindAlpha: SIMD4(iconKind, drawnAlpha, snapToPixels ? 1 : 0, 0),
                            textureSlices: SIMD4(iconSlice.slice, iconSlice.slice, 0, 0)
                        )
                    )
                }
                let labelFade = max(0, min(1, (local - 0.55) / 0.45))
                if showLabels,
                   labelFade > 0.02,
                   let label = textAtlas.layouts[app.id],
                   labelsBySheet.indices.contains(label.sheet) {
                    let lc = CGPoint(
                        x: center.x,
                        y: center.y + size * 0.5 + 6 + label.heightPoints * 0.5
                    )
                    labelsBySheet[label.sheet].append(
                        .label(
                            center: lc,
                            size: CGSize(
                                width: label.widthPoints,
                                height: label.heightPoints
                            ),
                            uv: label.uv,
                            alpha: drawnAlpha * Float(labelFade) * 0.95,
                            snapToPixels: false
                        )
                    )
                }
            }
        }

        let previewCount = min(FolderPreviewLayout.capacity, transition.folderItems.count)
        let firstSupplementalPreview = activePage == 0 ? min(pageEndIndex, previewCount) : 0
        if firstSupplementalPreview < previewCount {
            let previewProgress = Float(max(0, min(1, (0.5 - local) / 0.5)))
            if previewProgress > 0.005 {
                for index in firstSupplementalPreview..<previewCount {
                    let item = transition.folderItems[index]
                    guard case .app(let app) = item else { continue }
                    guard !foregroundOwnedPreviewIDs.contains(app.id) else { continue }
                    let geometry = previewGeometry(index: index)
                    let drawnAlpha = alphaScale * previewProgress * currentFolderFade
                    if let iconSlice = iconTextures.cachedTexture(for: app), drawnAlpha > 0.002 {
                        iconDrawTextures.append(iconSlice.texture)
                        iconDrawNextTextures.append(iconSlice.texture)
                        iconSprites.append(
                            SpriteInstance(
                                centerSize: SIMD4(Float(geometry.center.x), Float(geometry.center.y), Float(geometry.size), Float(geometry.size)),
                                uvRect: fullUV,
                                kindAlpha: SIMD4(local < 0.35 ? 3 : 1, drawnAlpha, local < 0.1 ? 1 : 0, 0),
                                textureSlices: SIMD4(iconSlice.slice, iconSlice.slice, 0, 0)
                            )
                        )
                    }
                }
            }
        }
    }

    // MARK: Draw

    func draw(in view: MTKView) {
        autoreleasepool {
            renderFrame(in: view)
        }
    }

    private func renderFrame(in view: MTKView) {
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
                } else if !store.isSearching, destPage != resourcePrewarmSignature?.page {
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
            } else if store.isSearching {
                let searchCap = max(store.pageCapacity * 6, 48)
                labelItems = Array(displayedItems.prefix(searchCap))
            } else {
                let labelPage = max(0, Int(currentPageOffset.rounded()))
                labelItems = itemsForPages(around: labelPage, radius: 1, in: displayedItems)
            }
        } else {
            // Keep every app + folder title resident so opening/closing a
            // folder does not rebuild the quality atlas on the fade-in frame.
            labelItems = residentTextAtlasItems()
        }
        let labelApps = textAtlasApps(for: labelItems)
        if lastTextSignature?.matches(labelApps, scale: scale, options: textAtlasOptions) != true {
            scheduleTextAtlasRebuildIfNeeded(
                apps: labelApps,
                scale: scale,
                options: textAtlasOptions
            )
        }

        if isPreparingFolderOpen && firstFrameWaiters.isEmpty {
            startDisplayLink()
            return
        }

        let finishesBeforeDrawing = folderTransition.map {
            $0.hasDrawnSettledFrame && evaluateSettledFolderTransition($0, now: CACurrentMediaTime()).shouldFinish
        } ?? false
        let drawingMorph = isFolderTransitionActive && !finishesBeforeDrawing
        var isSettlingDesktop = (pendingFolderTransitionEnd || finishesBeforeDrawing) && store.openedFolderID == nil
        var isSynchronized = drawingMorph || isSettlingDesktop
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
        tickFolderTransition(now: now)
        isSettlingDesktop = pendingFolderTransitionEnd && (store.openedFolderID == nil)
        isSynchronized = isFolderTransitionActive || isSettlingDesktop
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
            if store.isPageGestureActive {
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
                stopDisplayLinkIfIdle()
            } else {
                startDisplayLink()
                needsDisplay = true
            }
            return
        }

        let frameSlot = inFlightFrames[nextFrameIndex]
        // Never overwrite this slot while its previous command buffer is using it.
        // Guard against indefinite main-thread stalls if the GPU becomes unresponsive.
        if frameSlot.availability.wait(timeout: .now() + .milliseconds(150)) == .timedOut {
            encoder.endEncoding()
            startDisplayLink()
            needsDisplay = true
            return
        }
        nextFrameIndex = (nextFrameIndex + 1) % inFlightFrameCount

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
                : GridMetrics.pageCapacity * 3 + 1
            iconDrawTextures.reserveCapacity(maximumVisibleSprites)
            iconDrawNextTextures.reserveCapacity(maximumVisibleSprites)
            iconSprites.reserveCapacity(maximumVisibleSprites)
            textSprites.reserveCapacity(maximumVisibleSprites)
        }
        while labelsBySheet.count < textAtlas.sheets.count {
            var sheet: [SpriteInstance] = []
            sheet.reserveCapacity(GridMetrics.pageCapacity * 3)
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
        if isFolderTransitionActive {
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
        if let cardMetrics = activeFolderCardMetricsForScissor {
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
        if let iconBuffer = frameSlot.iconBuffer {
            let regularCount = cardScissor != nil ? min(clippedFolderIconCount, iconSprites.count) : iconSprites.count
            if let cardScissor, regularCount > 0 {
                encoder.setScissorRect(cardScissor)
            }
            encodeBatchedIcons(in: 0..<regularCount, buffer: iconBuffer, encoder: encoder)
            if regularCount < iconSprites.count {
                if cardScissor != nil {
                    encoder.setScissorRect(fullScissor)
                }
                encodeBatchedIcons(in: regularCount..<iconSprites.count, buffer: iconBuffer, encoder: encoder)
            }
        }

        if let textBuffer = frameSlot.textBuffer {
            if let cardScissor {
                encoder.setScissorRect(cardScissor)
            }
            encoder.setRenderPipelineState(activeTextPipeline)
            encoder.setFragmentSamplerState(textSampler, index: 0)
            for batch in textBatches {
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
            if cardScissor != nil {
                encoder.setScissorRect(fullScissor)
            }
        }

        encoder.endEncoding()
        if isSettlingDesktop {
            folderCoordinator?.folderTransitionWillSettle(generation: pendingFolderTransitionGeneration)
        }
        attachFirstFrameCompletion(to: commandBuffer)
        let frameSemaphore = frameSlot.availability
        commandBuffer.addCompletedHandler { _ in
            frameSemaphore.signal()
        }
        if pendingFolderTransitionEnd {
            pendingFolderTransitionEnd = false
            settlingFolderPreviewSeeds = nil
        }
        let isRootFrame = displayedFolderID == nil && store.openedFolderID == nil
        if folderTransitionPresentationGate.shouldAttachPresentedHandler(
            currentGeneration: folderTransitionGeneration,
            isTransitionActive: isFolderTransitionActive,
            isPreparingFolderOpen: isPreparingFolderOpen,
            isRootFrame: isRootFrame
        ) {
            let gen = folderTransitionGeneration
            drawable.addPresentedHandler { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.folderTransitionPresentationGate.markPresented(
                        generation: gen,
                        currentGeneration: self.folderTransitionGeneration
                    ) else { return }
                    self.folderCloseRetry.cancel()
                    self.folderCoordinator?.folderTransitionDidEnd(generation: gen)
                    self.isFolderCloseInputLocked = false
                    self.stopDisplayLinkIfIdle()
                }
            }
        }
        if isSynchronized {
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
            CATransaction.commit()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
        let wasFirstFolderFrame = isFolderTransitionActive && !hasDrawnFolderFrame
        hasDrawnFolderFrame = isFolderTransitionActive
        if wasFirstFolderFrame, let surface = layer as? CAMetalLayer {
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
    }

    private func frameTarget(drawingMorph: Bool) -> (drawable: CAMetalDrawable, passDescriptor: MTLRenderPassDescriptor)? {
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

    private func presentClearFrame(_ drawable: CAMetalDrawable, commandBuffer: MTLCommandBuffer) {
        if presentsWithTransaction {
            presentsWithTransaction = false
        }
        commandBuffer.present(drawable)
        // A fade presentation intentionally primes at alpha 0, so its first
        // frame takes this clear-only path. It must still complete the same
        // first-frame handshake as a frame containing sprites; otherwise the
        // panel stays on the wallpaper forever and the fade never starts.
        attachFirstFrameCompletion(to: commandBuffer)
        commandBuffer.commit()
    }

    private func prepareFrameResources(_ resources: FrameResources) {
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

    private func upload(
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
    private func iconEntrance(
        localIndex: Int
    ) -> (
        opacity: Float,
        scale: CGFloat,
        position: CGFloat,
        horizontalOffset: CGFloat,
        verticalOffset: CGFloat
    ) {
        guard iconEntranceProgress < 0.999 else { return (1, 1, 1, 0, 0) }

        let column = CGFloat(localIndex % GridMetrics.columns)
        let row = CGFloat(localIndex / GridMetrics.columns)
        let centerColumn = CGFloat(GridMetrics.columns - 1) * 0.5
        let rowProgress = row / CGFloat(max(GridMetrics.rows - 1, 1))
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
    private func iconZoom(
        localIndex: Int
    ) -> (opacity: Float, layoutScale: CGFloat, iconScale: CGFloat) {
        guard presentationStyle == .zoom, presentationPhase < 0.999 else {
            return (1, 1, 1)
        }

        let column = CGFloat(localIndex % GridMetrics.columns)
        let row = CGFloat(localIndex / GridMetrics.columns)
        let centerColumn = CGFloat(GridMetrics.columns - 1) * 0.5
        let centerRow = CGFloat(GridMetrics.rows - 1) * 0.5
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
    private func offscreenStart(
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
    private func lazyIconRevealAlpha(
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
    /// into a single instanced draw call.
    private func encodeBatchedIcons(
        in range: Range<Int>,
        buffer: MTLBuffer,
        encoder: MTLRenderCommandEncoder
    ) {
        let stride = MemoryLayout<SpriteInstance>.stride
        var runStart = range.lowerBound
        while runStart < range.upperBound {
            let tex = iconDrawTextures[runStart]
            let nextTex = iconDrawNextTextures.indices.contains(runStart) ? iconDrawNextTextures[runStart] : tex
            var runEnd = runStart + 1
            while runEnd < range.upperBound {
                let candTex = iconDrawTextures[runEnd]
                let candNext = iconDrawNextTextures.indices.contains(runEnd) ? iconDrawNextTextures[runEnd] : candTex
                guard candTex === tex && candNext === nextTex else { break }
                runEnd += 1
            }
            encoder.setVertexBuffer(buffer, offset: runStart * stride, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentTexture(nextTex, index: 1)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: runEnd - runStart
            )
            runStart = runEnd
        }
    }

    /// - Parameter allowCreate: `false` during interactive frames so paging never
    ///   stalls on CG→Metal uploads (those run on the icon bake queue).
    private func iconTexture(
        for item: LaunchpadItem,
        appearanceName: String? = nil,
        allowFallback: Bool = true,
        allowCreate: Bool = false,
        quality: IconRenderQuality? = nil,
        pixelSize: Int? = nil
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
                    pixelSize: pixelSize
                )
        case .folder:
            return nil
        }
    }

    private func bindFrameUniforms(_ uniforms: inout FrameUniforms, on encoder: MTLRenderCommandEncoder) {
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
        canvasAdaptive: Bool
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
            overridePageCapacity: rootCapacity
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

        let viewportRect = CGRect(origin: .zero, size: bounds.size)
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

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = destinationTexture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return folderPlates }
        let qualityMode: Float = destinationTexture.pixelFormat == .rgba16Float ? 1.0 : 0.0
        var uniforms = FrameUniforms(
            viewport: SIMD2(Float(bounds.width), Float(bounds.height)),
            drawable: SIMD2(Float(destinationTexture.width), Float(destinationTexture.height)),
            mode: SIMD2(qualityMode, 0)
        )
        bindFrameUniforms(&uniforms, on: encoder)

        // 1. Draw icons & 9-grid mini-icons (instanced per texture-array chunk)
        let iconPipeline = destinationTexture.pixelFormat == .rgba16Float ? iconPipelineFloat16 : iconPipelineUnorm8
        encoder.setRenderPipelineState(iconPipeline)
        encoder.setFragmentSamplerState(iconSampler, index: 0)
        var runStart = 0
        while runStart < iconSprites.count {
            let tex = iconDrawTextures[runStart]
            let nextTex = iconDrawNextTextures.indices.contains(runStart) ? iconDrawNextTextures[runStart] : tex
            var runEnd = runStart + 1
            while runEnd < iconSprites.count {
                let candTex = iconDrawTextures[runEnd]
                let candNext = iconDrawNextTextures.indices.contains(runEnd) ? iconDrawNextTextures[runEnd] : candTex
                guard candTex === tex && candNext === nextTex else { break }
                runEnd += 1
            }
            let count = runEnd - runStart
            let byteLength = count * MemoryLayout<SpriteInstance>.stride
            let runSprites = iconSprites[runStart..<runEnd]
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentTexture(nextTex, index: 1)
            if byteLength <= 4096 {
                runSprites.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteLength, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
                }
            } else if let buffer = runSprites.withUnsafeBytes({ raw -> MTLBuffer? in
                guard let base = raw.baseAddress else { return nil }
                return device.makeBuffer(bytes: base, length: byteLength, options: .storageModeShared)
            }) {
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
            runStart = runEnd
        }

        // 2. Draw labels (instanced per atlas sheet instead of 1 draw call per label)
        let textPipeline = destinationTexture.pixelFormat == .rgba16Float ? textPipelineFloat16 : textPipelineUnorm8
        encoder.setRenderPipelineState(textPipeline)
        encoder.setFragmentSamplerState(textSampler, index: 0)
        for sheetIndex in labelsBySheet.indices {
            let sheetSprites = labelsBySheet[sheetIndex]
            guard !sheetSprites.isEmpty, sheetIndex < textAtlas.sheets.count else { continue }
            encoder.setFragmentTexture(textAtlas.sheets[sheetIndex], index: 0)
            let byteLength = sheetSprites.count * MemoryLayout<SpriteInstance>.stride
            if byteLength <= 4096 {
                sheetSprites.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteLength, index: 0)
                    encoder.drawPrimitives(
                        type: .triangle,
                        vertexStart: 0,
                        vertexCount: 6,
                        instanceCount: sheetSprites.count
                    )
                }
            } else if let buffer = sheetSprites.withUnsafeBytes({ raw -> MTLBuffer? in
                guard let base = raw.baseAddress else { return nil }
                return device.makeBuffer(bytes: base, length: byteLength, options: .storageModeShared)
            }) {
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: 6,
                    instanceCount: sheetSprites.count
                )
            }
        }

        encoder.endEncoding()
        return folderPlates
    }

    private func buildGrid(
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
        let iconPixelSize = preset.iconPixelSize(for: renderQuality)
        let infiniteCanvas = preset.isInfiniteCanvas && activeCardMetrics == nil
        let useCustomPaging = store.isRootCustomPaging && !isOpenedFolder && !infiniteCanvas && !store.isSearching
        let cap = if let cardMetrics = activeCardMetrics {
            cardMetrics.pageCapacity
        } else if infiniteCanvas {
            max(items.count, 1)
        } else if let override = style.overridePageCapacity {
            override
        } else if store.openedFolderID == nil {
            store.pageCapacity
        } else {
            preset.columns * preset.exportedRows(itemCount: items.count)
        }
        let pages = if infiniteCanvas {
            1
        } else if useCustomPaging {
            max(1, store.rootPageCount)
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
        let showLabels = UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true
        // Full-image UV for per-icon textures.
        let fullUV = SIMD4<Float>(0, 0, 1, 1)
        let viewportRect = CGRect(origin: .zero, size: bounds.size)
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
            let pageItems: ArraySlice<LaunchpadItem>
            if useCustomPaging {
                pageItems = store.rootItems(onPage: page)[...]
            } else {
                let start = page * cap
                let end = min(start + cap, items.count)
                if start >= end { continue }
                pageItems = items[start..<end]
            }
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
                let visualIndex = isReturningOrExpanding
                    ? Double(slotIndex)
                    : (reorderVisualSlots[itemID] ?? Double(slotIndex))
                let canvasItemScale: CGFloat
                var c: CGPoint
                if let cardMetrics = activeCardMetrics {
                    c = cardMetrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset)
                    canvasItemScale = 1
                } else if let rest = style.restCanvas {
                    c = rest.metrics.screenCenter(
                        globalIndex: visualIndex,
                        scale: rest.scale,
                        pan: rest.pan
                    )
                    canvasItemScale = rest.scale
                } else {
                    let canvasTransform = canvasMetrics.map {
                        canvasVisualTransform(globalIndex: visualIndex, now: now, metrics: $0)
                    }
                    c = canvasTransform?.center
                        ?? metrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset)
                    canvasItemScale = canvasTransform?.scale ?? 1
                }
                if didDrag,
                   contentTransitionPhase == .idle,
                   draggedAppID == itemID {
                    // The dragged icon follows the pointer directly. The other
                    // icons still use their animated visual slots below.
                    c = CGPoint(
                        x: dragPoint.x - dragGrabOffset.x,
                        y: dragPoint.y - dragGrabOffset.y
                    )
                }
                let isDragged = didDrag
                    && contentTransitionPhase == .idle
                    && draggedAppID == itemID
                let isCollapsedSibling = didDrag && selectedItemIDs.count > 1
                    && selectedItemIDs.contains(itemID) && draggedAppID != itemID
                let zoom = isOpeningAppTarget
                    ? (
                        opacity: Float(1),
                        layoutScale: CGFloat(1),
                        iconScale: CGFloat(1)
                    )
                    : (viewTransitionActive
                        ? (
                            opacity: Float(1),
                            layoutScale: CGFloat(1),
                            iconScale: CGFloat(1)
                        )
                        : iconZoom(localIndex: infiniteCanvas ? local % 16 : local))
                if !viewTransitionActive,
                   presentationStyle == .zoom,
                   presentationPhase < 0.999 {
                    c.x = midX + (c.x - midX) * zoom.layoutScale
                    c.y = midY + (c.y - midY) * zoom.layoutScale
                }
                if !viewTransitionActive, abs(contentScale - 1) > 0.0001 {
                    c.x = midX + (c.x - midX) * contentScale
                    c.y = midY + (c.y - midY) * contentScale
                }
                if !viewTransitionActive, contentOffsetY != 0 {
                    c.y += contentOffsetY
                }
                // The launched app remains at its exact final position and size.
                // Its extra fifth-power fade combines with the shared cubic fade,
                // producing a fast eighth-power disappearance near the start.
                let openingAppOpacity = Float(pow(presentationPhase, 5))
                let entrance = isOpeningAppTarget
                    ? (
                        opacity: openingAppOpacity,
                        scale: CGFloat(1),
                        position: CGFloat(1),
                        horizontalOffset: CGFloat(0),
                        verticalOffset: CGFloat(0)
                    )
                    : (viewTransitionActive
                        ? (
                            opacity: Float(1),
                            scale: CGFloat(1),
                            position: CGFloat(1),
                            horizontalOffset: CGFloat(0),
                            verticalOffset: CGFloat(0)
                        )
                        : iconEntrance(localIndex: infiniteCanvas ? local % 16 : local))
                let finalCenter = c
                let landingCenter = CGPoint(
                    x: finalCenter.x + entrance.horizontalOffset,
                    y: finalCenter.y + entrance.verticalOffset
                )
                if abs(entrance.position - 1) > 0.0001 {
                    let start = offscreenStart(
                        for: finalCenter,
                        screenCenter: CGPoint(x: midX, y: midY),
                        margin: metrics.iconSize * canvasItemScale * 0.65
                    )
                    c.x = start.x + (landingCenter.x - start.x) * entrance.position
                    c.y = start.y + (landingCenter.y - start.y) * entrance.position
                } else {
                    c = landingCenter
                }
                if let release = dragReleaseAnimation, isReturning {
                    let elapsed = CACurrentMediaTime() - release.startTime
                    let raw = CGFloat(elapsed / dragReleaseDuration)
                    let progress = smoothstep(raw)
                    c.x = release.from.x + (finalCenter.x - release.from.x) * progress
                    c.y = release.from.y + (finalCenter.y - release.from.y) * progress
                }
                if style.recedeTowardCenter < 0.999 {
                    c.x = midX + (c.x - midX) * style.recedeTowardCenter
                    c.y = midY + (c.y - midY) * style.recedeTowardCenter
                }
                if isCollapsedSibling, let started = multiDragStartedAt {
                    let progress = smoothstep(min(1, CGFloat((now - started) / 0.18)))
                    let anchor = CGPoint(x: dragPoint.x - dragGrabOffset.x,
                                         y: dragPoint.y - dragGrabOffset.y)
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

                // Resolve the transparent presentation frame too, but never
                // rasterize or upload a cache miss from the draw path. The
                // resident/page-window prewarmer fills the same cache off-main.
                let texture: IconTextureSlice?
                let nextTexture: IconTextureSlice?
                if let crossfade = activeAppearanceCrossfade {
                    let fromName = crossfade.fromAppearance.name.rawValue
                    let toName = crossfade.toAppearance.name.rawValue
                    let fromTex = iconTexture(for: item, appearanceName: fromName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize)
                        ?? iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize)
                    let toTex = iconTexture(for: item, appearanceName: toName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize)
                        ?? fromTex
                    texture = fromTex
                    nextTexture = toTex
                } else if let targetName = pendingTargetAppearance?.name.rawValue {
                    let baseTex = iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize)
                    texture = baseTex
                    nextTexture = iconTexture(for: item, appearanceName: targetName, allowFallback: false, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize) ?? baseTex
                } else {
                    let baseTex = iconTexture(for: item, allowFallback: true, allowCreate: false, quality: renderQuality, pixelSize: iconPixelSize)
                    texture = baseTex
                    nextTexture = baseTex
                }
                guard alpha > 0.002 else { continue }
                // Folder previews are rendered by FolderGlassHostView,
                // so folders always count as ready for lazy reveal.
                let hasTexture = (folder != nil) || (texture != nil)
                let reveal = lazyIconRevealAlpha(
                    id: itemID,
                    hasTexture: hasTexture,
                    now: now
                )
                let drawnAlpha = alpha * reveal
                    * (isCollapsedSibling ? Float(1 - collapseProgress) : 1)
                    * (isExpandingSibling ? Float(expandProgress) : 1)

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
                let iconSize = baseIconSize * itemScale * targetScale

                if let folder, drawnAlpha > 0.005 {
                    let padSize = iconSize * 0.8125
                    let padRect = CGRect(
                        x: c.x - padSize * 0.5,
                        y: c.y - padSize * 0.5,
                        width: padSize,
                        height: padSize
                    )
                    let isIsolated = isDragged || isCollapsedSibling || isReturning || isExpandingSibling
                    if isIsolated || padRect.insetBy(dx: -32, dy: -32).intersects(viewportRect) {
                        let currentFolder = store.folder(withID: folder.id) ?? folder
                        let members = currentFolder.appIDs.compactMap { store.app(withID: $0) }
                        let isFolderHoverTarget = isHoverVisualTarget || itemID == dragHoverTargetID || itemID == groupingCandidateID
                        let incomingAppID = isFolderHoverTarget ? draggedAppID : nil
                        folderPlates.append(
                            FolderPlateModel(
                                id: itemID,
                                rect: padRect,
                                alpha: drawnAlpha,
                                members: members,
                                previewVisible: true,
                                iconSize: iconSize,
                                incomingDropAppID: incomingAppID,
                                isIsolated: isIsolated
                            )
                        )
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
                            alpha: drawnAlpha * 0.95,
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
        clippedFolderIconCount = isOpenedFolder ? iconSprites.count : 0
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

    private func infiniteCanvasMetrics(itemCount: Int) -> InfiniteCanvasMetrics {
        InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: canvasStateUsesAdaptiveLayout,
            maximumScale: canvasMaximumScale,
            safeInsets: store.safeInsets
        )
    }

    private func synchronizeCanvasStateIfNeeded(itemCount: Int) {
        let preset = GridLayoutPreset.current
        guard preset.isInfiniteCanvas else {
            if canvasStatePreset?.isInfiniteCanvas == true {
                currentPageOffset = store.pageOffset
                frozenPageOffset = store.pageOffset
            }
            canvasStatePreset = preset
            canvasStateItemCount = 0
            canvasStateSignature = nil
            canvasStateUsesAdaptiveLayout = false
            canvasStateSize = .zero
            store.setInfiniteCanvasNavigationColumns(InfiniteCanvasMetrics.columns)
            resetCanvasMotion()
            return
        }
        // Freeze the outgoing geometry while it fades away. Incoming search
        // results and folder contents adopt their fitted layout on fade-in.
        // Folder morph also keeps the outgoing canvas until it completes.
        let usesAdaptiveLayout: Bool
        if let transition = folderTransition {
            usesAdaptiveLayout = transition.direction == .closing
                ? true
                : transition.rootCanvasAdaptive
        } else if contentTransitionPhase == .fadingOut {
            usesAdaptiveLayout = canvasStateUsesAdaptiveLayout
        } else {
            usesAdaptiveLayout = store.isSearching || store.openedFolderID != nil
        }
        let signature = AppListSignature(items: displayedItems)
        let presetChanged = canvasStatePreset != preset
        let adaptiveChanged = canvasStateUsesAdaptiveLayout != usesAdaptiveLayout
        let itemCountChanged = canvasStateItemCount != itemCount
        let searchContentsChanged = store.isSearching && canvasStateSignature != signature
        let sizeChanged = !canvasStateSizeMatchesView
        guard presetChanged
                || adaptiveChanged
                || itemCountChanged
                || searchContentsChanged
                || sizeChanged else { return }
        let metrics = InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: usesAdaptiveLayout,
            maximumScale: preset.infiniteCanvasMaximumScale,
            safeInsets: store.safeInsets
        )
        store.setInfiniteCanvasNavigationColumns(metrics.columnCount)
        // Reorder, grouping, and drawable-size callbacks must keep the user's
        // zoom. Only a layout mode change (preset / search / folder) re-fits.
        let shouldResetCamera = presetChanged
            || adaptiveChanged
            || canvasStateSize.width < 1
            || canvasStateSize.height < 1
            || bounds.size.width < 1
            || bounds.size.height < 1
        if shouldResetCamera {
            let initialScale = usesAdaptiveLayout
                ? metrics.fittedScale
                : metrics.viewportFillingScale
            canvasScale = max(initialScale, 0.12)
            canvasPan = .zero
            canvasPanStart = .zero
            resetCanvasMotion()
            canvasZoomAnchor = metrics.viewportCenter
            canvasRippleCenter = metrics.viewportCenter
            canvasRippleReferenceScale = canvasScale
            canvasRippleReferencePan = canvasPan
            canvasTransformHistory = [CanvasTransformSample(
                time: CACurrentMediaTime(),
                scale: canvasScale,
                pan: canvasPan
            )]
            currentPageOffset = 0
            frozenPageOffset = 0
        } else {
            let oldMetrics = InfiniteCanvasMetrics(
                size: canvasStateSize,
                itemCount: canvasStateItemCount,
                adaptsToItemCount: canvasStateUsesAdaptiveLayout,
                maximumScale: canvasStatePreset?.infiniteCanvasMaximumScale
                    ?? preset.infiniteCanvasMaximumScale,
                safeInsets: store.safeInsets
            )
            let preserved = metrics.cameraPreservingGridPoint(
                from: oldMetrics,
                scale: canvasScale,
                pan: canvasPan,
                minimumScale: max(metrics.fittedScale, 0.12),
                maximumScale: canvasMaximumScale
            )
            canvasScale = preserved.scale
            canvasPan = preserved.pan
            canvasPanStart = canvasPan
        }
        canvasStatePreset = preset
        canvasStateItemCount = itemCount
        canvasStateSignature = signature
        canvasStateUsesAdaptiveLayout = usesAdaptiveLayout
        canvasStateSize = bounds.size
    }

    private var canvasStateSizeMatchesView: Bool {
        abs(canvasStateSize.width - bounds.size.width) < 0.5
            && abs(canvasStateSize.height - bounds.size.height) < 0.5
    }

    private func canvasVisualTransform(
        globalIndex: Double,
        now: CFTimeInterval,
        metrics: InfiniteCanvasMetrics
    ) -> (center: CGPoint, scale: CGFloat) {
        guard now < canvasRippleActiveUntil,
              canvasTransformHistory.count > 1 else {
            return (
                metrics.screenCenter(globalIndex: globalIndex, scale: canvasScale, pan: canvasPan),
                canvasScale
            )
        }

        // The reference transform is frozen when the wheel impulse arrives.
        // Recomputing distance from each animated center made the selected
        // history timestamp move backwards and forwards, which looked like jitter.
        let referenceCenter = metrics.screenCenter(
            globalIndex: globalIndex,
            scale: canvasRippleReferenceScale,
            pan: canvasRippleReferencePan
        )
        let distance = hypot(
            referenceCenter.x - canvasRippleCenter.x,
            referenceCenter.y - canvasRippleCenter.y
        )
        let maximumDistance = max(hypot(bounds.width, bounds.height) * 0.8, 1)
        let distancePhase = min(max(distance / maximumDistance, 0), 1)
        // Keep most of the canvas attached to the cursor; only the outer rings
        // accumulate meaningful delay. This reads as depth without a hard wave.
        let delay = canvasRippleMaximumDelay
            * CFTimeInterval(pow(distancePhase, 1.45))
        let sample = canvasTransformSample(at: now - delay)
        // A fixed end time makes one wheel burst produce one ripple. Taper the
        // delayed transform to zero before that deadline so it never snaps back.
        let fadeProgress = CGFloat(min(
            max((canvasRippleActiveUntil - now) / canvasRippleFadeDuration, 0),
            1
        ))
        let strength = canvasRippleMaximumStrength
            * smoothstep(distancePhase)
            * smoothstep(fadeProgress)
        let visualScale = canvasScale + (sample.scale - canvasScale) * strength
        let visualPan = CGPoint(
            x: canvasPan.x + (sample.pan.x - canvasPan.x) * strength,
            y: canvasPan.y + (sample.pan.y - canvasPan.y) * strength
        )
        return (
            metrics.screenCenter(
                globalIndex: globalIndex,
                scale: visualScale,
                pan: visualPan
            ),
            visualScale
        )
    }

    private var canvasMotionIsActive: Bool {
        abs(canvasZoomVelocity) > 0.002
            || hypot(canvasPanVelocity.x, canvasPanVelocity.y) > 0.5
            || canvasEdgePanCanContinue
            || CACurrentMediaTime() < canvasRippleActiveUntil
    }

    private var canvasEdgePanCanContinue: Bool {
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            return false
        }
        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) > 0.5 {
            return true
        }
        let target = canvasEdgePanTargetVelocity
        guard hypot(target.x, target.y) > 0.5 else { return false }
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let proposed = CGPoint(
            x: canvasPan.x + target.x / 60,
            y: canvasPan.y + target.y / 60
        )
        let clamped = metrics.clampedPan(proposed, scale: canvasScale)
        return hypot(clamped.x - canvasPan.x, clamped.y - canvasPan.y) > 0.01
    }

    private func isPointerInCanvasEdgeZone(_ pointer: CGPoint) -> Bool {
        CanvasEdgePan.isPointerInEdgeZone(
            pointer: pointer,
            bounds: bounds.size,
            edgeInset: canvasEdgePanInset
        )
    }

    private var canvasEdgePanTargetVelocity: CGPoint {
        guard GridLayoutPreset.current.isInfiniteCanvas,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              !isPanningPage,
              canvasEdgePanArmed,
              let pointer = canvasEdgePointer else {
            return .zero
        }

        let horizontalInset = CanvasEdgePan.horizontalInset(
            boundsWidth: bounds.width,
            edgeInset: canvasEdgePanInset
        )
        let verticalInset = CanvasEdgePan.verticalInset(
            boundsHeight: bounds.height,
            edgeInset: canvasEdgePanInset
        )
        func edgeStrength(_ distance: CGFloat, inset: CGFloat) -> CGFloat {
            guard inset > 0 else { return 0 }
            return smoothstep(min(max((inset - distance) / inset, 0), 1))
        }

        let left = edgeStrength(pointer.x, inset: horizontalInset)
        let right = edgeStrength(bounds.width - pointer.x, inset: horizontalInset)
        let top = edgeStrength(pointer.y, inset: verticalInset)
        let bottom = edgeStrength(bounds.height - pointer.y, inset: verticalInset)
        var direction = CGPoint(x: left - right, y: top - bottom)
        let magnitude = hypot(direction.x, direction.y)
        if magnitude > 1 {
            direction.x /= magnitude
            direction.y /= magnitude
        }
        return CGPoint(
            x: direction.x * canvasEdgePanMaximumSpeed,
            y: direction.y * canvasEdgePanMaximumSpeed
        )
    }

    private func resetCanvasMotion() {
        canvasZoomVelocity = 0
        canvasPanVelocity = .zero
        canvasEdgePanVelocity = .zero
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        isSpaceKeyDown = false
        isSpacePanning = false
        isMouseDown = false
        updateSpaceCursor()
        canvasRippleActiveUntil = 0
        canvasLastZoomInputTime = 0
        canvasPinchNeedsRipple = false
        canvasPanSampleTime = 0
        canvasTransformHistory.removeAll(keepingCapacity: true)
    }

    private func tickCanvasMotion(now: CFTimeInterval, dt: CGFloat) {
        guard GridLayoutPreset.current.isInfiniteCanvas else { return }
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)

        if abs(canvasZoomVelocity) > 0.002 {
            let oldScale = canvasScale
            let minimumScale = max(metrics.fittedScale, 0.12)
            let proposedScale = oldScale * exp(canvasZoomVelocity * dt)
            let newScale = min(max(proposedScale, minimumScale), canvasMaximumScale)
            let relativeX = canvasZoomAnchor.x - metrics.viewportCenter.x
            let relativeY = canvasZoomAnchor.y - metrics.viewportCenter.y
            let worldOffsetX = (relativeX - canvasPan.x) / max(oldScale, 0.001)
            let worldOffsetY = (relativeY - canvasPan.y) / max(oldScale, 0.001)
            canvasScale = newScale
            canvasPan = metrics.clampedPan(
                CGPoint(
                    x: relativeX - worldOffsetX * newScale,
                    y: relativeY - worldOffsetY * newScale
                ),
                scale: newScale
            )
            if abs(newScale - proposedScale) > 0.0001 {
                canvasZoomVelocity = 0
            } else {
                canvasZoomVelocity *= exp(-canvasZoomDamping * dt)
            }
        } else {
            canvasZoomVelocity = 0
        }

        if !isPanningPage,
           hypot(canvasPanVelocity.x, canvasPanVelocity.y) > 0.5 {
            let proposed = CGPoint(
                x: canvasPan.x + canvasPanVelocity.x * dt,
                y: canvasPan.y + canvasPanVelocity.y * dt
            )
            let clamped = metrics.clampedPan(proposed, scale: canvasScale)
            if abs(clamped.x - proposed.x) > 0.01 { canvasPanVelocity.x = 0 }
            if abs(clamped.y - proposed.y) > 0.01 { canvasPanVelocity.y = 0 }
            canvasPan = clamped
            let damping = exp(-canvasPanDamping * dt)
            canvasPanVelocity.x *= damping
            canvasPanVelocity.y *= damping
        } else if !isPanningPage {
            canvasPanVelocity = .zero
        }

        tickCanvasEdgePan(metrics: metrics, dt: dt)

        if now < canvasRippleActiveUntil {
            canvasTransformHistory.append(CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            ))
            let cutoff = now - canvasRippleMaximumDelay - 0.12
            if let firstKept = canvasTransformHistory.firstIndex(where: { $0.time >= cutoff }),
               firstKept > 0 {
                canvasTransformHistory.removeFirst(firstKept)
            }
        } else if canvasTransformHistory.count > 1 {
            canvasTransformHistory = [CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            )]
        }
    }

    private func tickCanvasEdgePan(metrics: InfiniteCanvasMetrics, dt: CGFloat) {
        guard !isPanningPage else {
            canvasEdgePanVelocity = .zero
            return
        }

        let target = canvasEdgePanTargetVelocity
        let isAccelerating = hypot(target.x, target.y)
            > hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y)
        let response: CGFloat = isAccelerating ? 9 : 5.5
        let blend = 1 - exp(-response * dt)
        canvasEdgePanVelocity.x += (target.x - canvasEdgePanVelocity.x) * blend
        canvasEdgePanVelocity.y += (target.y - canvasEdgePanVelocity.y) * blend

        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) <= 0.5,
           target == .zero {
            canvasEdgePanVelocity = .zero
            return
        }

        let proposed = CGPoint(
            x: canvasPan.x + canvasEdgePanVelocity.x * dt,
            y: canvasPan.y + canvasEdgePanVelocity.y * dt
        )
        let clamped = metrics.clampedPan(proposed, scale: canvasScale)
        if abs(clamped.x - proposed.x) > 0.01 { canvasEdgePanVelocity.x = 0 }
        if abs(clamped.y - proposed.y) > 0.01 { canvasEdgePanVelocity.y = 0 }
        canvasPan = clamped
    }

    private func canvasTransformSample(at time: CFTimeInterval) -> CanvasTransformSample {
        guard let first = canvasTransformHistory.first else {
            return CanvasTransformSample(time: time, scale: canvasScale, pan: canvasPan)
        }
        guard time > first.time else { return first }
        guard let upperIndex = canvasTransformHistory.firstIndex(where: { $0.time >= time }) else {
            return canvasTransformHistory.last ?? first
        }
        guard upperIndex > 0 else { return canvasTransformHistory[upperIndex] }
        let lower = canvasTransformHistory[upperIndex - 1]
        let upper = canvasTransformHistory[upperIndex]
        let span = max(upper.time - lower.time, 0.0001)
        let progress = CGFloat((time - lower.time) / span)
        return CanvasTransformSample(
            time: time,
            scale: lower.scale + (upper.scale - lower.scale) * progress,
            pan: CGPoint(
                x: lower.pan.x + (upper.pan.x - lower.pan.x) * progress,
                y: lower.pan.y + (upper.pan.y - lower.pan.y) * progress
            )
        )
    }

    private func zoomInfiniteCanvas(with event: NSEvent) {
        synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY
            : event.scrollingDeltaX
        guard abs(delta) > 0.001 else { return }

        let now = CACurrentMediaTime()
        let appKitPoint = convert(event.locationInWindow, from: nil)
        let anchor = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
        applyInfiniteCanvasZoomImpulse(
            delta * 0.7,
            anchor: anchor,
            now: now,
            forceNewRipple: false
        )
    }

    private func applyInfiniteCanvasZoomImpulse(
        _ impulse: CGFloat,
        anchor: CGPoint,
        now: CFTimeInterval,
        forceNewRipple: Bool
    ) {
        canvasZoomAnchor = anchor
        let inputGap = now - canvasLastZoomInputTime
        let startsNewRipple = forceNewRipple
            || canvasLastZoomInputTime == 0
            || (inputGap >= canvasRippleBurstGap && now >= canvasRippleActiveUntil)
        canvasLastZoomInputTime = now
        if startsNewRipple {
            canvasRippleCenter = anchor
            canvasRippleReferenceScale = canvasScale
            canvasRippleReferencePan = canvasPan
            canvasRippleActiveUntil = now
                + canvasRippleMaximumDelay
                + canvasRippleFadeDuration
            canvasTransformHistory = [CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            )]
        }
        canvasZoomVelocity = min(max(canvasZoomVelocity + impulse, -3), 3)
        startDisplayLink()
        needsDisplay = true
    }

    private func panInfiniteCanvas(with event: NSEvent) {
        synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let proposed = CGPoint(
            x: canvasPan.x + event.scrollingDeltaX,
            y: canvasPan.y + event.scrollingDeltaY
        )
        canvasPan = metrics.clampedPan(proposed, scale: canvasScale)
        // Trackpad events already include native momentum samples. Do not layer
        // the mouse-drag inertial velocity on top of the system's momentum.
        canvasPanVelocity = .zero
        startDisplayLink()
        needsDisplay = true
    }

    private func interactionIconPointSize(metrics: GridMetrics) -> CGFloat {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.iconSize
        }
        return GridLayoutPreset.current.isInfiniteCanvas
            ? 128 * canvasScale
            : metrics.iconSize
    }

    private func interactionIconCenter(globalIndex: Double, metrics: GridMetrics) -> CGPoint {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.iconCenter(globalIndex: globalIndex, pageOffset: interactionPageOffset)
        }
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            return metrics.iconCenter(globalIndex: globalIndex, pageOffset: interactionPageOffset)
        }
        let canvas = infiniteCanvasMetrics(itemCount: displayedItems.count)
        return canvasVisualTransform(
            globalIndex: globalIndex,
            now: CACurrentMediaTime(),
            metrics: canvas
        ).center
    }

    private func layoutItemIndex(at point: CGPoint, hitRadiusScale: CGFloat = 0.75) -> Int? {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.hitTestAppKit(
                point: point,
                pageOffset: interactionPageOffset,
                hitRadiusScale: hitRadiusScale
            )
        }
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            guard let hit = metrics.hitTest(
                point: point,
                pageOffset: interactionPageOffset,
                hitRadiusScale: hitRadiusScale
            ) else { return nil }
            if store.isCustomPagingActive {
                guard let item = store.item(atPage: hit.page, slot: hit.localIndex) else {
                    return nil
                }
                return displayedItems.firstIndex(where: { $0.id == item.id })
            }
            let index = hit.page * store.pageCapacity + hit.localIndex
            return displayedItems.indices.contains(index) ? index : nil
        }

        let topLeftPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        let canvas = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let now = CACurrentMediaTime()
        if now < canvasRippleActiveUntil {
            var nearest: (index: Int, distance: CGFloat)?
            for index in displayedItems.indices {
                let transform = canvasVisualTransform(
                    globalIndex: Double(index),
                    now: now,
                    metrics: canvas
                )
                let distance = hypot(
                    topLeftPoint.x - transform.center.x,
                    topLeftPoint.y - transform.center.y
                )
                let radius = 128 * transform.scale * hitRadiusScale
                guard distance <= radius else { continue }
                if nearest == nil || distance < nearest!.distance {
                    nearest = (index, distance)
                }
            }
            return nearest?.index
        }
        guard let index = canvas.itemIndex(
            atTopLeftPoint: topLeftPoint,
            scale: canvasScale,
            pan: canvasPan
        ) else { return nil }
        let center = canvas.screenCenter(
            globalIndex: Double(index),
            scale: canvasScale,
            pan: canvasPan
        )
        let radius = 128 * canvasScale * hitRadiusScale
        guard hypot(topLeftPoint.x - center.x, topLeftPoint.y - center.y) <= radius else {
            return nil
        }
        return index
    }

    private func folderTransitionItemPose(
        index: Int,
        local: CGFloat,
        transition: FolderTransition,
        destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics),
        activePage: Int,
        miniSize: CGFloat,
        midX: CGFloat,
        midY: CGFloat,
        snapScale: CGFloat?
    ) -> (center: CGPoint, size: CGFloat)? {
        let isPreviewIcon = (activePage == 0 && index < FolderPreviewLayout.capacity)
        if !isPreviewIcon, local <= 0.20 {
            return nil
        }
        let destCenter = destination.centers.indices.contains(index)
            ? destination.centers[index]
            : CGPoint(x: midX, y: midY)
        let fromCenter: CGPoint
        let fromSize: CGFloat
        if isPreviewIcon {
            let rawCenter = FolderPreviewLayout.miniCenter(
                index: index,
                folderCenter: transition.sourceCenter,
                folderSize: transition.sourceSize,
                yIncreasesDown: true
            )
            if let scale = snapScale {
                let originX = ((rawCenter.x - miniSize * 0.5) * scale).rounded() / scale
                let originY = ((rawCenter.y - miniSize * 0.5) * scale).rounded() / scale
                let snappedSize = (miniSize * scale).rounded() / scale
                fromCenter = CGPoint(x: originX + snappedSize * 0.5, y: originY + snappedSize * 0.5)
                fromSize = snappedSize
            } else {
                fromCenter = rawCenter
                fromSize = miniSize
            }
        } else {
            fromCenter = transition.sourceCenter
            fromSize = destination.iconSize * 0.18
        }
        return (
            center: folderMix(fromCenter, destCenter, local),
            size: folderMix(fromSize, destination.iconSize, local)
        )
    }

    private func postDismissNotification(openingAppID: String? = nil) {
        let userInfo: [AnyHashable: Any]? = openingAppID.map { ["openingAppID": $0] }
        NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil, userInfo: userInfo)
    }

    private func launchAppAndDismiss(_ app: AppInfo) {
        store.recordAppLaunch(app)
        postDismissNotification(openingAppID: app.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            QLaunchAppLauncher.open(app)
        }
    }

    private func handleQuickIconClick(item: LaunchpadItem) {
        switch item {
        case .app(let app):
            store.recordAppLaunch(app)
            stationaryDismissedAppID = app.id
            if folderTransition != nil {
                finishFolderTransition()
            }
            postDismissNotification(openingAppID: app.id)
            QLaunchAppLauncher.open(app)
        case .folder(let folder):
            if animatingPresentation {
                animatingPresentation = false
                applyPresentationPhase(1)
                store.markVisible()
            }
            if folderTransition != nil {
                finishFolderTransition()
            }
            store.enterFolder(folder.id)
        }
        isMouseDown = false
        dragSource = nil
        draggedAppID = nil
        isPanningPage = false
        needsDisplay = true
    }

    private func hitTestAnimatedItem(at appKitPoint: CGPoint) -> LaunchpadItem? {
        let topPoint = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
        let midX = bounds.midX
        let midY = bounds.midY

        // 1. In-flight folder transition (opening or closing)
        if let transition = folderTransition {
            let local = min(max(transition.progress, 0), 1)
            let destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
            if let cached = transition.destinationLayout {
                destination = cached
            } else {
                destination = folderOpenDestinationLayout(
                    itemCount: transition.folderItems.count,
                    pageOffset: transition.folderPageOffset
                )
            }

            let miniSize = FolderPreviewLayout.miniSize(in: transition.sourceSize)
            var bestFolderItem: (item: LaunchpadItem, distance: CGFloat)?

            let activePage = max(0, Int(round(transition.folderPageOffset)))
            let pageCapacity = destination.cardMetrics.pageCapacity
            let pageStartIndex = activePage * pageCapacity
            let pageEndIndex = min(transition.folderItems.count, pageStartIndex + pageCapacity)

            if pageStartIndex < pageEndIndex {
                for index in pageStartIndex..<pageEndIndex {
                    guard let pose = folderTransitionItemPose(
                        index: index,
                        local: local,
                        transition: transition,
                        destination: destination,
                        activePage: activePage,
                        miniSize: miniSize,
                        midX: midX,
                        midY: midY,
                        snapScale: nil
                    ) else {
                        continue
                    }
                    let item = transition.folderItems[index]
                    let radius = max(pose.size * 0.9, destination.iconSize * 0.85, 60)
                    let visualDist = hypot(topPoint.x - pose.center.x, topPoint.y - pose.center.y)

                    if visualDist <= radius {
                        if bestFolderItem == nil || visualDist < bestFolderItem!.distance {
                            bestFolderItem = (item, visualDist)
                        }
                    }
                }
            }
            if let match = bestFolderItem {
                return match.item
            }
            return nil
        }

        // 2. Opened folder during presentation
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            if let index = cardMetrics.hitTestAppKit(point: appKitPoint, pageOffset: interactionPageOffset, hitRadiusScale: 0.95),
               displayedItems.indices.contains(index) {
                return displayedItems[index]
            }
            return nil
        }

        let items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        guard !items.isEmpty else { return nil }

        // 3. Infinite canvas support
        if GridLayoutPreset.current.isInfiniteCanvas {
            let topLeftPoint = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
            let canvas = infiniteCanvasMetrics(itemCount: items.count)
            let now = CACurrentMediaTime()
            var nearest: (item: LaunchpadItem, distance: CGFloat)?
            for (index, item) in items.enumerated() {
                let transform = canvasVisualTransform(
                    globalIndex: Double(index),
                    now: now,
                    metrics: canvas
                )
                let distance = hypot(topLeftPoint.x - transform.center.x, topLeftPoint.y - transform.center.y)
                let radius = max(128 * transform.scale * 0.9, 60)
                if distance <= radius {
                    if nearest == nil || distance < nearest!.distance {
                        nearest = (item, distance)
                    }
                }
            }
            if let hit = nearest {
                return hit.item
            }
            return nil
        }

        // 4. Root grid items during presentation entrance or dismissal
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let pageOffset = interactionPageOffset
        let cap = store.pageCapacity
        let centerPage = max(0, Int(pageOffset.rounded()))
        let start = centerPage * cap
        let end = min(start + cap, items.count)
        guard start < end else { return nil }

        // Check direct cell slot hit first (covers clicks on label or icon margins)
        if let slot = metrics.cellSlot(topPoint: topPoint, pageOffset: pageOffset),
           slot.page == centerPage {
            if store.isCustomPagingActive && store.openedFolderID == nil {
                if let item = store.item(atPage: centerPage, slot: slot.localIndex) {
                    return item
                }
            } else {
                let slotIndex = start + slot.localIndex
                if items.indices.contains(slotIndex) {
                    return items[slotIndex]
                }
            }
        }

        var bestItem: (item: LaunchpadItem, distance: CGFloat)?

        let pageItems: [LaunchpadItem]
        if store.isCustomPagingActive && store.openedFolderID == nil {
            pageItems = store.items(onPage: centerPage)
        } else {
            pageItems = Array(items[start..<end])
        }

        for (local, item) in pageItems.enumerated() {
            let slotIndex = centerPage * cap + local
            let visualIndex = reorderVisualSlots[item.id] ?? Double(slotIndex)
            let finalCenter = metrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset)
            var c = finalCenter

            let zoom = iconZoom(localIndex: local)
            if presentationStyle == .zoom, presentationPhase < 0.999 {
                c.x = midX + (c.x - midX) * zoom.layoutScale
                c.y = midY + (c.y - midY) * zoom.layoutScale
            }
            if abs(contentScale - 1) > 0.0001 {
                c.x = midX + (c.x - midX) * contentScale
                c.y = midY + (c.y - midY) * contentScale
            }
            if contentOffsetY != 0 {
                c.y += contentOffsetY
            }

            let entrance = iconEntrance(localIndex: local)
            let landingCenter = CGPoint(
                x: c.x + entrance.horizontalOffset,
                y: c.y + entrance.verticalOffset
            )
            if abs(entrance.position - 1) > 0.0001 {
                let startPos = offscreenStart(
                    for: c,
                    screenCenter: CGPoint(x: midX, y: midY),
                    margin: metrics.iconSize * 0.65
                )
                c.x = startPos.x + (landingCenter.x - startPos.x) * entrance.position
                c.y = startPos.y + (landingCenter.y - startPos.y) * entrance.position
            } else {
                c = landingCenter
            }

            let radius = max(metrics.iconSize * 1.1, metrics.cellWidth * 0.55, 65)
            let visualDist = hypot(topPoint.x - c.x, topPoint.y - c.y)
            let restDist = hypot(topPoint.x - finalCenter.x, topPoint.y - finalCenter.y)
            let landingDist = hypot(topPoint.x - landingCenter.x, topPoint.y - landingCenter.y)
            let minDist = min(visualDist, min(restDist, landingDist))

            if minDist <= radius {
                if bestItem == nil || minDist < bestItem!.distance {
                    bestItem = (item, minDist)
                }
            }
        }

        return bestItem?.item
    }

    private var windowScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Actual framebuffer pixels per view point. Prefer drawable metrics over
    /// `backingScaleFactor` so a 1:1 label covers an integer number of pixels
    /// even if the layer scale and window scale briefly disagree.
    private var pixelsPerPoint: CGSize {
        let fallback = max(windowScale, 1)
        let scaleX = drawableSize.width / max(bounds.width, 1)
        let scaleY = drawableSize.height / max(bounds.height, 1)
        return CGSize(
            width: scaleX >= 0.5 ? scaleX : fallback,
            height: scaleY >= 0.5 ? scaleY : fallback
        )
    }

    /// Display size whose framebuffer coverage equals the atlas texel count.
    private func pixelAlignedLabelSize(_ label: LabelLayout) -> CGSize {
        let scale = pixelsPerPoint
        return CGSize(
            width: CGFloat(label.widthPixels) / scale.width,
            height: CGFloat(label.heightPixels) / scale.height
        )
    }

    override func layout() {
        super.layout()
        // Text atlas validity already includes backing scale in its signature.
        // Bounds-only layouts must not trigger a full atlas rebuild mid-animation.
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let canvasEdgeTrackingArea {
            removeTrackingArea(canvasEdgeTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        canvasEdgeTrackingArea = area
    }

    // MARK: - Input

    private func updateCanvasEdgePointer(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let pointer = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = pointer
        if !isPointerInCanvasEdgeZone(pointer) {
            canvasEdgePanArmed = true
        }
        if GridLayoutPreset.current.isInfiniteCanvas {
            startDisplayLink()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateCanvasEdgePointer(with: event)
        if GridLayoutPreset.current.isInfiniteCanvas {
            updateSpaceCursor()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if isPanningPage && (NSEvent.pressedMouseButtons & 1) == 0 {
            isPanningPage = false
            isSpacePanning = false
            isMouseDown = false
            updateSpaceCursor()
        }
        updateCanvasEdgePointer(with: event)
        if GridLayoutPreset.current.isInfiniteCanvas {
            updateSpaceCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        if !isMouseDown {
            updateSpaceCursor()
        }
        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) > 0.5 {
            startDisplayLink()
        }
    }

    private var interactionPageOffset: Double {
        contentTransitionPhase == .fadingOut || isFolderTransitionActive
            ? frozenPageOffset
            : currentPageOffset
    }

    private var isDragCancelledByLayout: Bool {
        dragGeneration != store.dragGeneration
    }

    private func discardCancelledDrag() {
        hasCreatedTentativePageDuringDrag = false
        if store.isDragSessionActive {
            store.endDragSession(committed: false)
        }
        dragSource = nil
        draggedAppID = nil
        dragDestination = nil
        dragHoverTargetID = nil
        dragHoverVisualTargetID = nil
        groupingCandidateID = nil
        groupingCandidateSince = 0
        pendingReorderDestination = nil
        pendingReorderSince = 0
        lastGroupingMotionPoint = nil
        groupingMotionSpeed = 0
        didDrag = false
        multiDragStartedAt = nil
        multiReleaseStartedAt = nil
        multiReorderTargetID = nil
        store.setFolderDragState(isDragging: false)
    }

    @discardableResult
    func cancelActiveDrag() -> Bool {
        guard didDrag || draggedAppID != nil || store.isDragSessionActive else { return false }
        discardCancelledDrag()
        startDisplayLink()
        needsDisplay = true
        return true
    }

    private func selectionRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(start.x - end.x), height: abs(start.y - end.y))
    }

    private func updateMarquee(at point: CGPoint) {
        guard let start = marqueeStart else { return }
        marqueePoint = point
        let rect = selectionRect(from: start, to: point)
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let size = interactionIconPointSize(metrics: metrics)
        let hitIDs = Set(displayedItems.enumerated().compactMap { index, item -> String? in
            let itemSlot = slotIndex(for: item.id, in: displayedItems, fallbackIndex: index)
            let visualIndex = reorderVisualSlots[item.id] ?? Double(itemSlot)
            let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
            let iconRect = CGRect(x: center.x - size / 2, y: center.y - size / 2,
                                  width: size, height: size)
            return rect.intersects(iconRect) ? item.id : nil
        })
        // A new rectangle defines a new selection. Keep the prior selection
        // only for a modifier-click, which is resolved on mouse-up below.
        selectedItemIDs = hitIDs
        selectionOverlay.marqueeRect = rect
        refreshSelectionOverlay()
        startDisplayLink()
    }

    private func refreshSelectionOverlay() {
        let validIDs = Set(displayedItems.map(\.id))
        selectedItemIDs.formIntersection(validIDs)
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let size = interactionIconPointSize(metrics: metrics)
        if didDrag, selectedItemIDs.count > 1, let started = multiDragStartedAt {
            let progress = smoothstep(min(1, CGFloat((CACurrentMediaTime() - started) / 0.18)))
            let center = CGPoint(x: dragPoint.x - dragGrabOffset.x + size * 0.39,
                                 y: dragPoint.y - dragGrabOffset.y - size * 0.39)
            selectionOverlay.badge = (center, selectedItemIDs.count, progress)
        } else {
            selectionOverlay.badge = nil
        }
    }

    private func beginMarquee(at point: CGPoint) {
        multiReleaseStartedAt = nil
        dragReleaseAnimation = nil
        marqueeStart = CGPoint(x: point.x, y: bounds.height - point.y)
        marqueePoint = marqueeStart
        marqueeBaseSelection = selectedItemIDs
        dragSource = nil
        draggedAppID = nil
        selectionOverlay.marqueeRect = nil
    }

    override func mouseDown(with event: NSEvent) {
        if isFolderCloseInputBlocked {
            isMouseDownSwallowedDuringLock = true
            isMouseDown = false
            dragSource = nil
            draggedAppID = nil
            pageIndicatorClick = false
            return
        }
        isMouseDownSwallowedDuringLock = false
        if window?.isKeyWindow == false {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
        }
        if store.openedFolderID == nil, !LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(convert(event.locationInWindow, from: nil)) {
            if window?.firstResponder is NSTextView {
                window?.makeFirstResponder(self)
            }
        }
        updateCanvasEdgePointer(with: event)
        isMouseDown = true
        dragStart = convert(event.locationInWindow, from: nil)
        draggedAppID = nil
        dragGeneration = store.dragGeneration
        dragPoint = CGPoint(x: dragStart.x, y: bounds.height - dragStart.y)
        dragGrabOffset = .zero
        edgePageDirection = 0
        dragHoverTargetID = nil
        dragHoverVisualTargetID = nil
        dragHoverProgress = 0
        groupingCandidateID = nil
        groupingCandidateSince = 0
        pendingReorderDestination = nil
        pendingReorderSince = 0
        lastGroupingMotionPoint = nil
        lastGroupingMotionTime = 0
        groupingMotionSpeed = 0
        dragReleaseAnimation = nil
        multiReleaseStartedAt = nil
        didDrag = false
        dragDestination = nil
        isPanningPage = false
        pageIndicatorClick = false
        pendingAutoLayoutReorderHint = false
        marqueeClickItemID = nil
        multiReorderTargetID = nil
        panStartPoint = dragStart

        if store.openedFolderID == nil, LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(dragStart) {
            return
        }
        let activeCardMetrics: FolderCardMetrics? = store.openedFolderID != nil ? FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        ) : nil
        if LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: store.pageCount,
            isSearching: store.isSearching
        ), LaunchpadPageIndicatorHitArea.rect(
            in: bounds,
            pageCount: store.pageCount,
            currentPage: store.currentPage,
            safeInsets: store.safeInsets,
            cardMetrics: activeCardMetrics
        ).contains(dragStart) {
            pageIndicatorClick = true
            return
        }

        if isFolderTransitionActive {
            if let transition = folderTransition {
                if transition.direction == .opening {
                    let padSize = transition.sourceSize * 0.8125
                    let sourcePadRect = CGRect(
                        x: transition.sourceCenter.x - padSize * 0.5,
                        y: transition.sourceCenter.y - padSize * 0.5,
                        width: padSize,
                        height: padSize
                    )
                    let destination = folderOpenDestinationLayout(
                        itemCount: transition.folderItems.count,
                        pageOffset: transition.folderPageOffset
                    )
                    let local = min(max(transition.progress, 0), 1)
                    let currentCardRect = folderMix(sourcePadRect, destination.cardMetrics.cardRect, local)
                    let topPoint = CGPoint(x: dragStart.x, y: bounds.height - dragStart.y)
                    if !currentCardRect.contains(topPoint) {
                        store.exitFolder()
                        isMouseDown = false
                        return
                    }
                    if let hitItem = hitTestAnimatedItem(at: dragStart) {
                        handleQuickIconClick(item: hitItem)
                        return
                    }
                    return
                } else {
                    // While closing, ignore clicks to avoid accidental triggers
                    return
                }
            }
            return
        }

        if animatingPresentation || store.presentation == .presenting || store.presentation == .dismissing {
            return
        }
        if contentTransitionPhase != .idle {
            beginEmptyAreaPagePan(from: dragStart)
            return
        }

        if isSpacePanActive {
            isSpacePanning = true
            beginEmptyAreaPagePan(from: dragStart)
            updateSpaceCursor()
            return
        }

        if !store.isSearching,
           !event.modifierFlags.intersection([.shift, .command]).isEmpty {
            marqueeClickItemID = layoutItemIndex(at: dragStart).flatMap {
                displayedItems.indices.contains($0) ? displayedItems[$0].id : nil
            }
            beginMarquee(at: dragStart)
            return
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        if let index = layoutItemIndex(at: dragStart) {
            if displayedItems.indices.contains(index) {
                let item = displayedItems[index]
                if !selectedItemIDs.contains(item.id) {
                    selectedItemIDs.removeAll()
                    refreshSelectionOverlay()
                }
                if store.openedFolderID != nil, case .app(let app) = item {
                    store.focusApp(id: app.id)
                } else if store.openedFolderID != nil {
                    return
                } else if case .app(let app) = item {
                    store.focusApp(id: app.id)
                }
                dragSource = index
                draggedAppID = item.id
                let globalIndex = Double(slotIndex(for: item.id, in: displayedItems, fallbackIndex: index))
                let iconCenter = interactionIconCenter(globalIndex: globalIndex, metrics: metrics)
                dragGrabOffset = CGPoint(
                    x: dragPoint.x - iconCenter.x,
                    y: dragPoint.y - iconCenter.y
                )
                lastGroupingMotionPoint = iconCenter
                lastGroupingMotionTime = CACurrentMediaTime()
                if GridLayoutPreset.current.isInfiniteCanvas {
                    canvasZoomVelocity = 0
                    canvasPanVelocity = .zero
                    canvasRippleActiveUntil = 0
                }
                if store.allowsUserLayoutEditing {
                    startDisplayLink()
                }
                needsDisplay = true
                return
            }
        }

        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            if !cardMetrics.isAppKitPointInsideCard(dragStart) {
                // Clicked outside the folder card in blank space -> exit folder immediately!
                store.exitFolder()
                return
            }
            // A drag that starts in blank space inside the card remains a normal page-pan gesture
            beginEmptyAreaPagePan(from: dragStart)
            return
        }

        selectedItemIDs.removeAll()
        refreshSelectionOverlay()
        beginEmptyAreaPagePan(from: dragStart)
    }

    override func rightMouseDown(with event: NSEvent) {
        if isFolderCloseInputBlocked {
            isRightMouseDownSwallowedDuringLock = true
            rightMouseStart = nil
            isRightMarquee = false
            return
        }
        isRightMouseDownSwallowedDuringLock = false
        rightMouseStart = convert(event.locationInWindow, from: nil)
        isRightMarquee = false
        marqueeClickItemID = nil
        didDrag = false
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isRightMouseDownSwallowedDuringLock || isFolderCloseInputBlocked {
            return
        }
        guard let start = rightMouseStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !isRightMarquee {
            guard hypot(point.x - start.x, point.y - start.y) > 6,
                  !store.isSearching, contentTransitionPhase == .idle,
                  !isFolderTransitionActive else { return }
            isRightMarquee = true
            beginMarquee(at: start)
        }
        updateMarquee(at: CGPoint(x: point.x, y: bounds.height - point.y))
    }

    override func rightMouseUp(with event: NSEvent) {
        let wasSwallowed = isRightMouseDownSwallowedDuringLock
        defer {
            isRightMouseDownSwallowedDuringLock = false
            rightMouseStart = nil
            isRightMarquee = false
            marqueeStart = nil
            marqueePoint = nil
            selectionOverlay.marqueeRect = nil
        }
        if wasSwallowed || isFolderCloseInputBlocked {
            return
        }
        guard !isRightMarquee else { return }
        if let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isFolderCloseInputBlocked,
              !isRightMouseDownSwallowedDuringLock,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              !isSpacePanActive else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        if LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(point) {
            return nil
        }
        let activeCardMetrics: FolderCardMetrics? = store.openedFolderID != nil ? FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        ) : nil
        if LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: store.pageCount,
            isSearching: store.isSearching
        ), LaunchpadPageIndicatorHitArea.rect(
            in: bounds,
            pageCount: store.pageCount,
            currentPage: store.currentPage,
            safeInsets: store.safeInsets,
            cardMetrics: activeCardMetrics
        ).contains(point) {
            return nil
        }

        if let index = layoutItemIndex(at: point) {
            if displayedItems.indices.contains(index) {
                if selectedItemIDs.count > 1,
                   selectedItemIDs.contains(displayedItems[index].id) {
                    return makeSelectionContextMenu()
                }
                if case .folder(let folder) = displayedItems[index] {
                    contextMenuApp = nil
                    contextMenuFolder = folder
                    return makeFolderContextMenu(for: folder)
                }
                if case .app(let app) = displayedItems[index] {
                    return makeAppContextMenu(for: app)
                }
            }
        }

        guard !store.isSearching else { return nil }
        contextMenuApp = nil
        contextMenuFolder = nil
        return makeLayoutSelectorMenu()
    }

    private func makeSelectionContextMenu() -> NSMenu {
        contextMenuSelectionIDs = displayedItems.compactMap { item in
            guard selectedItemIDs.contains(item.id) else { return nil }
            if case .app = item { return item.id }
            return nil
        }
        contextMenuSelectionFolderIDs = displayedItems.compactMap { item in
            guard selectedItemIDs.contains(item.id) else { return nil }
            if case .folder = item { return item.id }
            return nil
        }
        let menu = NSMenu(title: "")
        let canEdit = store.allowsUserLayoutEditing
        if store.openedFolderID == nil && contextMenuSelectionIDs.count == selectedItemIDs.count {
            let create = menu.addItem(withTitle: L10n.tr("context.createFolder"),
                                      action: #selector(createFolderFromSelection), keyEquivalent: "")
            create.target = self
            create.isEnabled = canEdit && !store.isSearching
        }
        if !contextMenuSelectionIDs.isEmpty || !contextMenuSelectionFolderIDs.isEmpty {
            let key = contextMenuSelectionFolderIDs.isEmpty
                ? "context.moveToFolder" : "context.mergeIntoFolder"
            let move = NSMenuItem(title: L10n.tr(key), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: L10n.tr(key))
            for folder in store.orderedFolders {
                let item = NSMenuItem(title: folder.name,
                                      action: #selector(moveSelectionToFolder(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = folder.id
                item.isEnabled = contextMenuSelectionIDs.contains { !folder.appIDs.contains($0) }
                    || contextMenuSelectionFolderIDs.contains { $0 != folder.id }
                submenu.addItem(item)
            }
            move.submenu = submenu
            move.isEnabled = canEdit && !submenu.items.isEmpty
            menu.addItem(move)
        }
        if store.openedFolderID != nil && !contextMenuSelectionIDs.isEmpty {
            menu.addItem(.separator())
            let remove = menu.addItem(
                withTitle: L10n.tr("context.removeFromFolder"),
                action: #selector(removeSelectionFromFolder),
                keyEquivalent: ""
            )
            remove.target = self
            remove.isEnabled = canEdit
        }
        return menu
    }

    @objc private func createFolderFromSelection() {
        guard store.createFolder(with: contextMenuSelectionIDs) != nil else { return }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    @objc private func moveSelectionToFolder(_ sender: NSMenuItem) {
        guard let folderID = sender.representedObject as? String else { return }
        store.moveApps(contextMenuSelectionIDs, toFolder: folderID)
        for sourceID in contextMenuSelectionFolderIDs where sourceID != folderID {
            _ = store.mergeFolder(sourceID: sourceID, into: folderID)
        }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        contextMenuSelectionFolderIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    @objc private func removeSelectionFromFolder() {
        guard let folderID = store.openedFolderID,
              store.removeAppsFromFolder(contextMenuSelectionIDs, folderID: folderID) else { return }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        contextMenuSelectionFolderIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    private func makeAppContextMenu(for app: AppInfo) -> NSMenu {
        contextMenuFolder = nil
        contextMenuApp = app
        store.focusApp(id: app.id)
        needsDisplay = true

        let menu = NSMenu(title: app.name)
        menu.addItem(withTitle: L10n.tr("common.open"), action: #selector(openContextMenuApp), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("common.revealInFinder"), action: #selector(revealContextMenuApp), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("context.showInfo"), action: #selector(showContextMenuAppInfo), keyEquivalent: "")
        menu.addItem(.separator())

        let iconImageItem = NSMenuItem(title: L10n.tr("context.iconImage"), action: nil, keyEquivalent: "")
        let iconImageMenu = NSMenu(title: L10n.tr("context.iconImage"))

        let changeIconItem = NSMenuItem(
            title: L10n.tr("context.changeIcon"),
            action: #selector(changeContextMenuAppIcon),
            keyEquivalent: ""
        )
        changeIconItem.target = self
        iconImageMenu.addItem(changeIconItem)

        let pasteIconItem = NSMenuItem(
            title: L10n.tr("context.pasteIcon"),
            action: #selector(pasteContextMenuAppIcon),
            keyEquivalent: ""
        )
        pasteIconItem.target = self
        pasteIconItem.isEnabled = canPasteIconFromClipboard()
        iconImageMenu.addItem(pasteIconItem)

        if CustomIconStore.shared.hasCustomIcon(for: app) {
            let resetIconItem = NSMenuItem(
                title: L10n.tr("context.resetIcon"),
                action: #selector(resetContextMenuAppIcon),
                keyEquivalent: ""
            )
            resetIconItem.target = self
            iconImageMenu.addItem(resetIconItem)
        }

        iconImageMenu.addItem(.separator())

        let currentSizeItem = NSMenuItem(
            title: L10n.tr("context.downloadCurrentIcon"),
            action: #selector(downloadContextMenuAppIconAtCurrentSize),
            keyEquivalent: ""
        )
        currentSizeItem.target = self
        iconImageMenu.addItem(currentSizeItem)
        let maximumSizeItem = NSMenuItem(
            title: L10n.tr("context.downloadMaximumIcon"),
            action: #selector(downloadContextMenuAppIconAtMaximumSize),
            keyEquivalent: ""
        )
        maximumSizeItem.target = self
        iconImageMenu.addItem(maximumSizeItem)
        iconImageItem.submenu = iconImageMenu
        menu.addItem(iconImageItem)
        menu.addItem(.separator())

        let currentFolderID = store.folderContaining(appID: app.id)?.id
        let moveToFolderItem = NSMenuItem(title: L10n.tr("context.moveToFolder"), action: nil, keyEquivalent: "")
        let folderSubmenu = NSMenu(title: L10n.tr("context.moveToFolder"))
        for folder in store.orderedFolders {
            let item = NSMenuItem(
                title: folder.name,
                action: #selector(moveContextMenuAppToFolder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = folder.id
            item.isEnabled = folder.id != currentFolderID
            folderSubmenu.addItem(item)
        }
        moveToFolderItem.submenu = folderSubmenu
        moveToFolderItem.isEnabled = store.allowsUserLayoutEditing && !store.orderedFolders.isEmpty
        menu.addItem(moveToFolderItem)

        if currentFolderID != nil {
            let removeItem = menu.addItem(
                withTitle: L10n.tr("context.removeFromFolder"),
                action: #selector(removeContextMenuAppFromFolder),
                keyEquivalent: ""
            )
            removeItem.target = self
            removeItem.isEnabled = store.allowsUserLayoutEditing
        }
        menu.addItem(.separator())
        let hideItem = menu.addItem(withTitle: L10n.tr("common.hide"), action: #selector(hideContextMenuApp), keyEquivalent: "")
        hideItem.isEnabled = !store.hiddenAppIDs.contains(app.id)
        for item in menu.items where item.action != nil {
            item.target = self
        }
        return menu
    }

    private func makeLayoutSelectorMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.tr("settings.layout"))

        let userHeader = NSMenuItem(title: L10n.tr("layout.user"), action: nil, keyEquivalent: "")
        userHeader.isEnabled = false
        menu.addItem(userHeader)
        for profile in store.layoutProfiles {
            let item = NSMenuItem(
                title: profile.id == LaunchpadLayoutProfileStore.defaultProfileID
                    ? L10n.tr("layout.profile.default") : profile.name,
                action: #selector(selectLayoutFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = LaunchpadLayoutSelectorID.user(profile.id)
            item.state = (store.layoutMode.isUser && store.activeLayoutProfileID == profile.id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let autoHeader = NSMenuItem(title: L10n.tr("layout.auto"), action: nil, keyEquivalent: "")
        autoHeader.isEnabled = false
        menu.addItem(autoHeader)
        for kind in LaunchpadAutoLayoutKind.allCases {
            let item = NSMenuItem(
                title: kind.localizedTitle,
                action: #selector(selectLayoutFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = LaunchpadLayoutSelectorID.auto(kind)
            if case .auto(let current) = store.layoutMode, current == kind {
                item.state = .on
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let settingsItem = menu.addItem(
            withTitle: L10n.tr("settings.window.title.short"),
            action: #selector(openSettingsFromContextMenu),
            keyEquivalent: ""
        )
        settingsItem.target = self
        return menu
    }

    @objc private func openSettingsFromContextMenu() {
        NotificationCenter.default.post(name: .qlaunchpadOpenSettings, object: nil)
    }

    @objc private func selectLayoutFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do {
            try store.selectLayoutSelector(id)
        } catch {
            let alert = NSAlert()
            alert.messageText = L10n.tr("error.layout.switch")
            alert.informativeText = (error as? LaunchpadLayoutProfileError)
                .map(L10n.profileError) ?? error.localizedDescription
            alert.addButton(withTitle: L10n.tr("common.ok"))
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    private func makeFolderContextMenu(for folder: AppFolder) -> NSMenu {
        let menu = NSMenu(title: folder.name)
        let renameItem = menu.addItem(
            withTitle: L10n.tr("common.rename"),
            action: #selector(renameContextMenuFolder),
            keyEquivalent: ""
        )
        renameItem.target = self

        let mergeItem = NSMenuItem(title: L10n.tr("context.mergeIntoFolder"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L10n.tr("context.mergeIntoFolder"))
        for target in store.orderedFolders where target.id != folder.id {
            let item = NSMenuItem(
                title: target.name,
                action: #selector(mergeContextMenuFolder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = target.id
            submenu.addItem(item)
        }
        mergeItem.submenu = submenu
        mergeItem.isEnabled = !submenu.items.isEmpty
        menu.addItem(mergeItem)
        menu.addItem(.separator())
        let dissolveItem = menu.addItem(
            withTitle: L10n.tr("context.dissolveFolder"),
            action: #selector(dissolveContextMenuFolder),
            keyEquivalent: ""
        )
        dissolveItem.target = self
        return menu
    }

    @objc private func openContextMenuApp() {
        guard let app = contextMenuApp else { return }
        launchAppAndDismiss(app)
    }

    @objc private func revealContextMenuApp() {
        guard let app = contextMenuApp else { return }
        NSWorkspace.shared.activateFileViewerSelecting([app.url])
    }

    @objc private func showContextMenuAppInfo() {
        guard let app = contextMenuApp else { return }
        let bundle = Bundle(url: app.url)
        let version = (bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? L10n.tr("common.unknown")
        let alert = NSAlert()
        alert.messageText = app.name
        alert.informativeText = L10n.tr("context.appInfo", version, app.bundleIdentifier, app.url.path)
        alert.icon = NSWorkspace.shared.icon(forFile: app.url.path)
        alert.addButton(withTitle: L10n.tr("common.ok"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @objc private func downloadContextMenuAppIconAtCurrentSize() {
        exportContextMenuAppIcon(pixelSize: AppIconExporter.currentPixelSize)
    }

    @objc private func downloadContextMenuAppIconAtMaximumSize() {
        guard let app = contextMenuApp else { return }
        exportContextMenuAppIcon(pixelSize: AppIconExporter.maximumPixelSize(for: app))
    }

    private func exportContextMenuAppIcon(pixelSize: Int) {
        guard let app = contextMenuApp else { return }
        do {
            _ = try AppIconExporter.exportPNG(for: app, pixelSize: pixelSize)
            presentFirstIconDownloadHintIfNeeded()
        } catch {
            let alert = NSAlert()
            alert.messageText = L10n.tr("error.icon.download")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L10n.tr("common.ok"))
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    private func presentFirstIconDownloadHintIfNeeded() {
        guard !Self.didShowIconDownloadHint else { return }
        Self.didShowIconDownloadHint = true
        let alert = NSAlert()
        alert.messageText = L10n.tr("context.iconDownloaded")
        alert.addButton(withTitle: L10n.tr("common.ok"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func canPasteIconFromClipboard() -> Bool {
        let pb = NSPasteboard.general
        if NSImage.canInit(with: pb) {
            return true
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], let first = urls.first {
            let ext = first.pathExtension.lowercased()
            let supported = ["png", "jpg", "jpeg", "icns", "webp", "tiff", "gif", "bmp", "heic"]
            return supported.contains(ext)
        }
        return false
    }

    private func imageFromClipboard() -> NSImage? {
        let pb = NSPasteboard.general
        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = images.first {
            return img
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], let first = urls.first {
            return NSImage(contentsOf: first)
        }
        return nil
    }

    @objc private func changeContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = L10n.tr("common.choose")

        let completionHandler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.applyCustomIcon(at: url, for: app)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: completionHandler)
        } else if panel.runModal() == .OK, let url = panel.url {
            applyCustomIcon(at: url, for: app)
        }
    }

    @objc private func pasteContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        guard let image = imageFromClipboard() else {
            presentAlert(title: L10n.tr("error.icon.clipboardNoImage"))
            return
        }
        applyCustomIcon(image, for: app)
    }

    @objc private func resetContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        CustomIconStore.shared.resetCustomIcon(for: app)
    }

    private func applyCustomIcon(at url: URL, for app: AppInfo) {
        guard let image = NSImage(contentsOf: url) else {
            presentAlert(
                title: L10n.tr("error.icon.invalidImage"),
                informativeText: url.lastPathComponent
            )
            return
        }
        applyCustomIcon(image, for: app)
    }

    private func applyCustomIcon(_ image: NSImage, for app: AppInfo) {
        CustomIconStore.shared.stageCustomIcon(sourceImage: image, for: app) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let staged):
                CustomIconStore.shared.commitCustomIcon(staged: staged, for: app)
            case .failure(let error):
                self.presentAlert(
                    title: L10n.tr("error.icon.invalidImage"),
                    informativeText: error.localizedDescription
                )
            }
        }
    }

    private func presentAlert(title: String, informativeText: String? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        if let informativeText {
            alert.informativeText = informativeText
        }
        alert.addButton(withTitle: L10n.tr("common.ok"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @objc private func hideContextMenuApp() {
        guard let app = contextMenuApp else { return }
        store.hide(app)
        contextMenuApp = nil
    }

    @objc private func moveContextMenuAppToFolder(_ sender: NSMenuItem) {
        guard let app = contextMenuApp,
              let folderID = sender.representedObject as? String else { return }
        _ = store.moveAppToFolder(appID: app.id, folderID: folderID)
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuApp = nil
        needsDisplay = true
    }

    @objc private func removeContextMenuAppFromFolder() {
        guard let app = contextMenuApp,
              let folderID = store.folderContaining(appID: app.id)?.id else { return }
        _ = store.removeAppFromFolder(appID: app.id, folderID: folderID)
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuApp = nil
        needsDisplay = true
    }

    @objc private func renameContextMenuFolder() {
        guard let folder = contextMenuFolder else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("context.renameFolder")
        alert.addButton(withTitle: L10n.tr("common.save"))
        alert.addButton(withTitle: L10n.tr("common.cancel"))
        let field = NSTextField(string: folder.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 26)
        field.selectText(nil)
        alert.accessoryView = field

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.store.renameFolder(folder.id, to: field.stringValue)
            }
            self.contextMenuFolder = nil
            self.needsDisplay = true
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    @objc private func mergeContextMenuFolder(_ sender: NSMenuItem) {
        guard let source = contextMenuFolder,
              let targetID = sender.representedObject as? String,
              store.mergeFolder(sourceID: source.id, into: targetID) else { return }
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuFolder = nil
    }

    @objc private func dissolveContextMenuFolder() {
        guard let folder = contextMenuFolder else { return }
        let originSlot = reorderVisualSlots[folder.id]
            ?? Double(displayedItems.firstIndex(where: { $0.id == folder.id }) ?? 0)
        guard let memberIDs = store.dissolveFolder(folder.id) else { return }
        applyAnimatedLayout(
            store.activeDisplayItems,
            emergingItemIDs: Set(memberIDs),
            emergingFrom: originSlot
        )
        contextMenuFolder = nil
    }

    override func mouseDragged(with event: NSEvent) {
        if isMouseDownSwallowedDuringLock || isFolderCloseInputBlocked {
            return
        }
        if isDragCancelledByLayout {
            discardCancelledDrag()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        dragPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = dragPoint
        if hypot(point.x - dragStart.x, point.y - dragStart.y) > 12 {
            if !didDrag {
                didDrag = true
                hasCreatedTentativePageDuringDrag = false
                let isRootIconDrag = draggedAppID != nil
                    && store.openedFolderID == nil
                    && marqueeStart == nil
                    && !pageIndicatorClick
                    && !isPanningPage
                    && !isSpacePanning
                if isRootIconDrag && store.allowsUserLayoutEditing {
                    store.beginDragSession()
                }
            }
        }
        if marqueeStart != nil {
            updateMarquee(at: dragPoint)
            return
        }
        if didDrag && selectedItemIDs.count > 1 && draggedAppID != nil && multiDragStartedAt == nil {
            multiDragStartedAt = CACurrentMediaTime()
        }
        if !isPointerInCanvasEdgeZone(dragPoint) || didDrag {
            canvasEdgePanArmed = true
        }

        if !store.allowsUserLayoutEditing,
           draggedAppID != nil,
           !isPanningPage,
           didDrag {
            if case .auto = store.layoutMode {
                pendingAutoLayoutReorderHint = true
            }
            draggedAppID = nil
            dragSource = nil
            beginEmptyAreaPagePan(from: dragStart)
            applyPagePan(at: point)
            return
        }

        if pageIndicatorClick {
            store.selectPage(at: point, in: bounds, scrubbing: true)
            startDisplayLink()
            needsDisplay = true
            return
        }

        if store.openedFolderID != nil, !isPanningPage {
            updateEdgePageDirection(for: point)
            updateFolderDrag(at: point)
            startDisplayLink()
            needsDisplay = true
            return
        }

        updateEdgePageDirection(for: point)

        if isPanningPage {
            applyPagePan(at: point)
            return
        }

        guard dragSource != nil else { return }
        updateReorderDestination(at: point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        isMouseDown = false
        if isMouseDownSwallowedDuringLock {
            isMouseDownSwallowedDuringLock = false
            dragSource = nil
            draggedAppID = nil
            return
        }
        if isFolderCloseInputBlocked {
            dragSource = nil
            draggedAppID = nil
            return
        }
        defer {
            if store.isDragSessionActive {
                store.endDragSession(committed: false)
            }
            dragSource = nil
            draggedAppID = nil
            dragDestination = nil
            dragPoint = .zero
            dragGrabOffset = .zero
            edgePageDirection = 0
            dragHoverTargetID = nil
            dragHoverVisualTargetID = nil
            dragHoverProgress = 0
            groupingCandidateID = nil
            groupingCandidateSince = 0
            pendingReorderDestination = nil
            pendingReorderSince = 0
            lastGroupingMotionPoint = nil
            lastGroupingMotionTime = 0
            groupingMotionSpeed = 0
            isPanningPage = false
            isSpacePanning = false
            hasCreatedTentativePageDuringDrag = false
            pageIndicatorClick = false
            pendingAutoLayoutReorderHint = false
            multiDragStartedAt = nil
            multiReorderTargetID = nil
            store.setFolderDragState(isDragging: false)
            needsDisplay = true
            updateSpaceCursor()
        }

        if marqueeStart != nil {
            if !didDrag, let id = marqueeClickItemID {
                selectedItemIDs = marqueeBaseSelection
                if selectedItemIDs.contains(id) { selectedItemIDs.remove(id) }
                else { selectedItemIDs.insert(id) }
            }
            marqueeClickItemID = nil
            marqueeStart = nil
            marqueePoint = nil
            selectionOverlay.marqueeRect = nil
            refreshSelectionOverlay()
            return
        }

        if isSpacePanning {
            if store.openedFolderID != nil || !GridLayoutPreset.current.isInfiniteCanvas || store.isPageGestureActive {
                store.endPagePan()
            }
            startDisplayLink()
            return
        }

        // AppKit may coalesce the last mouse-drag sample into mouse-up. Resolve
        // that final position before consuming `dragHoverTargetID`, otherwise a
        // visually valid drop can still use the previous non-grouping target.
        if didDrag,
           draggedAppID != nil,
           !isPanningPage,
           store.openedFolderID == nil,
           contentTransitionPhase == .idle,
           !isFolderTransitionActive {
            let releasePoint = convert(event.locationInWindow, from: nil)
            dragPoint = CGPoint(x: releasePoint.x, y: bounds.height - releasePoint.y)
            updateReorderDestination(at: releasePoint)
        }
        if pageIndicatorClick {
            let point = convert(event.locationInWindow, from: nil)
            store.selectPage(at: point, in: bounds, scrubbing: true)
            startDisplayLink()
            return
        }
        if isDragCancelledByLayout {
            if isPanningPage {
                if store.openedFolderID != nil || !GridLayoutPreset.current.isInfiniteCanvas {
                    store.endPagePan()
                }
            }
            discardCancelledDrag()
            return
        }
        if isPanningPage {
            let shouldHintAutoLayoutReorder = pendingAutoLayoutReorderHint && didDrag
            if store.openedFolderID != nil || !GridLayoutPreset.current.isInfiniteCanvas {
                store.endPagePan()
            }
            startDisplayLink()
            if store.openedFolderID != nil {
                let cardMetrics = FolderCardMetrics(
                    boundsSize: bounds.size,
                    safeInsets: store.safeInsets,
                    itemCount: displayedItems.count
                )
                if !cardMetrics.isAppKitPointInsideCard(dragStart) {
                    store.exitFolder()
                }
                return
            }
            // Search results: a blank click clears the query and returns to the
            // page that was visible before search. A drag still pans results.
            if store.isSearching {
                if !didDrag {
                    store.updateSearch("")
                }
                return
            }
            // An empty-area click is a dismissal gesture. Once the pointer
            // moves past the drag threshold, the same gesture remains a page
            // pan and must not dismiss the Launchpad on mouse-up.
            if !didDrag {
                postDismissNotification()
            } else if shouldHintAutoLayoutReorder {
                presentAutoLayoutReorderHintIfNeeded()
            }
            return
        }

        if store.openedFolderID != nil {
            guard let draggedAppID else { return }
            if didDrag {
                if store.isFolderRemovalTargeted,
                   let folderID = store.openedFolderID {
                    let ids = selectedItemIDs.count > 1 && selectedItemIDs.contains(draggedAppID)
                        ? displayedItems.map(\.id).filter { selectedItemIDs.contains($0) }
                        : [draggedAppID]
                    _ = store.removeAppsFromFolder(ids, folderID: folderID)
                    selectedItemIDs.removeAll()
                    applyAnimatedLayout(store.activeDisplayItems)
                } else {
                    if selectedItemIDs.count > 1 && selectedItemIDs.contains(draggedAppID) {
                        multiReleaseCenter = CGPoint(x: dragPoint.x - dragGrabOffset.x,
                                                     y: dragPoint.y - dragGrabOffset.y)
                        multiReleaseStartedAt = CACurrentMediaTime()
                    }
                    beginDragReleaseAnimation(itemID: draggedAppID)
                }
                return
            }
            guard let app = store.app(withID: draggedAppID) else { return }
            launchAppAndDismiss(app)
            return
        }

        if didDrag, let draggedAppID {
            if selectedItemIDs.count > 1 && selectedItemIDs.contains(draggedAppID) {
                commitDragSession(draggedID: draggedAppID)
                multiReleaseCenter = CGPoint(x: dragPoint.x - dragGrabOffset.x,
                                             y: dragPoint.y - dragGrabOffset.y)
                multiReleaseStartedAt = CACurrentMediaTime()
                beginDragReleaseAnimation(itemID: draggedAppID)
                return
            }
            var completedGrouping = false
            // Folder grouping is strictly gated by deliberate dwell (dragHoverTargetID != nil).
            // Quick drops or passing drops without confirmed folder preview MUST NEVER create a folder.
            if let dragHoverTargetID,
               let source = displayedItems.first(where: { $0.id == draggedAppID }),
               let target = displayedItems.first(where: { $0.id == dragHoverTargetID }) {
                switch (source, target) {
                case (.app, .folder):
                    store.moveAppIntoFolder(appID: draggedAppID, folderID: target.id)
                    completedGrouping = true
                case (.app, .app(let targetApp)):
                    if targetApp.id != draggedAppID {
                        completedGrouping = store.createFolder(
                            draggedAppID: draggedAppID,
                            targetAppID: targetApp.id
                        ) != nil
                    }
                case (.folder, _):
                    break
                }
                if completedGrouping {
                    commitDragSession(draggedID: draggedAppID)
                }
            }
            if !completedGrouping {
                // User dropped without dwelling for a folder -> REORDER gesture ("换一个地方").
                // If dropping quickly onto an icon (where reorder was paused to await dwell intent),
                // commit the destination slot move now so the item settles in the new spot.
                if store.isCustomPagingActive {
                    var targetPage: Int?
                    var targetSlot: Int?

                    if let candidateID = groupingCandidateID,
                       let pos = store.rootGridPosition(for: candidateID) {
                        targetPage = pos.page
                        targetSlot = pos.slot
                    } else if let pending = pendingReorderDestination {
                        let cap = store.pageCapacity
                        targetPage = pending / cap
                        targetSlot = pending % cap
                    } else {
                        let draggedCenter = CGPoint(
                            x: dragPoint.x - dragGrabOffset.x,
                            y: dragPoint.y - dragGrabOffset.y
                        )
                        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                        if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset),
                           slot.page >= 0 && slot.page < store.pageCount {
                            targetPage = slot.page
                            targetSlot = slot.localIndex
                        } else if store.currentPage >= 0 && store.currentPage < store.pageCount {
                            targetPage = store.currentPage
                            targetSlot = store.items(onPage: store.currentPage).count
                        }
                    }

                    if let targetPage, let targetSlot,
                       targetPage >= 0 && targetPage < store.pageCount {
                        let currentPos = store.rootGridPosition(for: draggedAppID)
                        if currentPos?.page != targetPage || currentPos?.slot != targetSlot {
                            if reorderVisualSlots.isEmpty {
                                resetReorderVisualSlots(to: displayedItems)
                            }
                            store.previewMoveItem(id: draggedAppID, toPage: targetPage, targetSlot: targetSlot)
                            applyAnimatedLayout(store.activeDisplayItems)
                        }
                    }
                    commitDragSession(draggedID: draggedAppID)
                    beginDragReleaseAnimation(itemID: draggedAppID)
                    return
                }

                if let source = dragSource, displayedItems.indices.contains(source) {
                    var destination: Int?
                    if let candidateID = groupingCandidateID,
                       let destIndex = displayedItems.firstIndex(where: { $0.id == candidateID }) {
                        destination = destIndex
                    } else if let pending = pendingReorderDestination,
                              displayedItems.indices.contains(pending) {
                        destination = pending
                    } else {
                        let draggedCenter = CGPoint(
                            x: dragPoint.x - dragGrabOffset.x,
                            y: dragPoint.y - dragGrabOffset.y
                        )
                        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                        if !GridLayoutPreset.current.isInfiniteCanvas,
                           let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) {
                            let slotIndex = slot.page * store.pageCapacity + slot.localIndex
                            destination = min(displayedItems.count - 1, max(0, slotIndex))
                        } else {
                            let releaseCenterAppKit = CGPoint(
                                x: dragPoint.x - dragGrabOffset.x,
                                y: bounds.height - (dragPoint.y - dragGrabOffset.y)
                            )
                            destination = layoutItemIndex(at: releaseCenterAppKit, hitRadiusScale: 0.85)
                        }
                    }
                    if let destination, destination != source {
                        if reorderVisualSlots.isEmpty {
                            resetReorderVisualSlots(to: displayedItems)
                        }
                        store.moveItem(from: source, to: destination)
                        applyAnimatedLayout(store.activeDisplayItems)
                        dragSource = destination
                        dragDestination = destination
                    }
                }
                commitDragSession(draggedID: draggedAppID)
                beginDragReleaseAnimation(itemID: draggedAppID)
            }
            return
        }

        guard let source = dragSource, displayedItems.indices.contains(source) else { return }
        if !didDrag, contentTransitionPhase == .idle, !isFolderTransitionActive, !isPreparingFolderOpen {
            let item = displayedItems[source]
            if case .folder(let folder) = item {
                store.enterFolder(folder.id)
                return
            }
            guard case .app(let app) = item else { return }
            launchAppAndDismiss(app)
        }
    }

    override func wantsScrollEventsForSwipeTracking(on axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal
    }

    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal
    }

    private var standardPinchCumulativeMagnification: CGFloat = 0
    private var standardPinchHandledInGesture = false
    private var lastStandardPinchTime: CFTimeInterval = 0

    override func magnify(with event: NSEvent) {
        if isFolderCloseInputBlocked { return }
        guard store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas else {
            handleStandardPinch(with: event)
            return
        }

        if event.phase.contains(.began) {
            canvasPinchNeedsRipple = true
        }
        let magnification = event.magnification
        if abs(magnification) > 0.0001 {
            synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
            let appKitPoint = convert(event.locationInWindow, from: nil)
            let anchor = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
            applyInfiniteCanvasZoomImpulse(
                magnification * 4,
                anchor: anchor,
                now: CACurrentMediaTime(),
                forceNewRipple: canvasPinchNeedsRipple
            )
            canvasPinchNeedsRipple = false
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            canvasPinchNeedsRipple = false
        }
    }

    private func handleStandardPinch(with event: NSEvent) {
        guard TrackpadGesturePreferences.isEnabled else {
            super.magnify(with: event)
            return
        }
        // Do not interrupt item dragging or marquee selection
        guard draggedAppID == nil, marqueeStart == nil else { return }

        let now = CACurrentMediaTime()
        if event.phase.contains(.began) || (now - lastStandardPinchTime > 0.35) {
            standardPinchCumulativeMagnification = 0
            standardPinchHandledInGesture = false
            standardPinchInteractiveDismissActive = false
        }
        lastStandardPinchTime = now

        if standardPinchHandledInGesture {
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                standardPinchCumulativeMagnification = 0
                standardPinchHandledInGesture = false
                standardPinchInteractiveDismissActive = false
            }
            return
        }

        standardPinchCumulativeMagnification += event.magnification

        // Inward pinch threshold: exit current folder if inside one. On root grid, pinch in does not dismiss Launchpad.
        if standardPinchCumulativeMagnification <= -0.06 {
            if store.openedFolderID != nil {
                standardPinchHandledInGesture = true
                standardPinchCumulativeMagnification = 0
                standardPinchInteractiveDismissActive = false
                store.exitFolder()
                return
            } else {
                standardPinchCumulativeMagnification = 0
            }
        }

        // Outward spread: check folder hover first, otherwise drive interactive dismissal
        if standardPinchCumulativeMagnification > 0.005 {
            if store.openedFolderID == nil {
                let appKitPoint = convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
                if let index = layoutItemIndex(at: point), displayedItems.indices.contains(index) {
                    if case .folder(let folder) = displayedItems[index] {
                        if standardPinchCumulativeMagnification >= 0.08 {
                            standardPinchHandledInGesture = true
                            standardPinchCumulativeMagnification = 0
                            standardPinchInteractiveDismissActive = false
                            store.enterFolder(folder.id)
                        }
                        return
                    }
                }
            }

            // Not hovering over a folder: continuous interactive dismissal
            standardPinchInteractiveDismissActive = true
            let dismissRatio = min(1.0, max(0.0, standardPinchCumulativeMagnification / 0.18))
            let presentationProgress = 1.0 - dismissRatio
            onInteractiveDismissProgress?(presentationProgress)
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            if standardPinchInteractiveDismissActive {
                let isCancelled = event.phase.contains(.cancelled)
                let completed = !isCancelled && standardPinchCumulativeMagnification >= 0.06
                onInteractiveDismissEnd?(completed)
            }
            standardPinchCumulativeMagnification = 0
            standardPinchHandledInGesture = false
            standardPinchInteractiveDismissActive = false
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if isFolderCloseInputBlocked { return }
        if window?.isKeyWindow == false {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
        }
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            if event.hasPreciseScrollingDeltas {
                panInfiniteCanvas(with: event)
            } else {
                zoomInfiniteCanvas(with: event)
            }
            return
        }
        store.handleScroll(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            isPrecise: event.hasPreciseScrollingDeltas
        )
        startDisplayLink()
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            updateDisplayScreen(window.screen)
            installSpaceKeyMonitor()
        } else {
            removeSpaceKeyMonitor()
            isSpaceKeyDown = false
            isSpacePanning = false
            isMouseDown = false
            updateSpaceCursor()
        }
    }

    private func installSpaceKeyMonitor() {
        guard spaceKeyMonitor == nil else { return }
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleSpaceKeyEvent(event)
        }
    }

    private func removeSpaceKeyMonitor() {
        if let spaceKeyMonitor {
            NSEvent.removeMonitor(spaceKeyMonitor)
            self.spaceKeyMonitor = nil
        }
    }

    private func handleSpaceKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                updateSpaceCursor()
            }
            return event
        }

        if isTextInputActive {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                updateSpaceCursor()
            }
            return event
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isSpace = CanvasSpacePan.isPlainSpace(
            keyCode: event.keyCode,
            hasCommand: modifiers.contains(.command),
            hasControl: modifiers.contains(.control),
            hasOption: modifiers.contains(.option)
        )

        if isSpace {
            switch event.type {
            case .keyDown:
                let wasActive = isSpaceKeyDown
                isSpaceKeyDown = true
                if !wasActive {
                    updateSpaceCursor()
                }
                return nil
            case .keyUp:
                isSpaceKeyDown = false
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    isPanningPage = false
                    isSpacePanning = false
                    isMouseDown = false
                }
                updateSpaceCursor()
                return nil
            default:
                break
            }
        } else if event.keyCode == CanvasSpacePan.spaceKeyCode {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    isPanningPage = false
                    isSpacePanning = false
                    isMouseDown = false
                }
                updateSpaceCursor()
            }
        }
        return event
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isSpacePanActive || (isSpacePanning && isMouseDown) {
            let cursor = (isSpacePanning && isMouseDown) ? NSCursor.closedHand : NSCursor.openHand
            addCursorRect(bounds, cursor: cursor)
        }
    }

    private func updateSpaceCursor() {
        if isSpacePanActive || (isSpacePanning && isMouseDown) {
            let cursor = (isSpacePanning && isMouseDown) ? NSCursor.closedHand : NSCursor.openHand
            cursor.set()
        } else if !isSpacePanning {
            NSCursor.arrow.set()
        }
        window?.invalidateCursorRects(for: self)
    }
}
