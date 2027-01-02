import AppKit
import ImageIO
import os
import QLaunchpadCore
import QuartzCore

/// Caches pre-rendered 3×3 mini-icon composites (with drop shadows) so folder
/// frames do not recompute 9 mini-icon layouts on every redraw.
@MainActor
final class FolderPreviewCompositeCache {
    static let shared = FolderPreviewCompositeCache()

    struct MemberKey: Hashable, Sendable {
        let id: String
        let sourcePath: String
        let iconRevision: UInt64
    }

    struct PreviewKey: Hashable, Sendable {
        let members: [MemberKey]
        let appearanceName: String
        let boundsPixelWidth: Int
        let boundsPixelHeight: Int
        let iconPixelSize: Int
        let scaleMilli: Int
        let incomingDropAppID: String?
    }

    private static let canonicalPlatePt: CGFloat = 104.0
    private static let canonicalIconPt: CGFloat = 128.0

    private var previewCache = BoundedLRUCache<PreviewKey, CGImage>(capacity: 128)

    private init() {}

    func clear() {
        previewCache.removeAll()
    }

    func cachedPreviewComposite(forKey key: PreviewKey) -> CGImage? {
        previewCache.get(key)
    }

    func invalidate(appearanceName: String) {
        previewCache.removeWhere { $0.appearanceName == appearanceName }
    }

    func invalidate(for appID: String) {
        previewCache.removeWhere { key in
            key.members.contains(where: { $0.id == appID })
        }
    }

    func makePreviewKey(
        boundsSize: CGSize,
        iconSize: CGFloat,
        scale: CGFloat,
        displayMembers: [AppInfo],
        incomingDropAppID: String?,
        appearanceName: String,
        customIconStore: CustomIconStore = .shared
    ) -> PreviewKey {
        let pxW = max(1, Int((Self.canonicalPlatePt * scale).rounded()))
        let pxH = pxW
        let iconPx = max(1, Int((Self.canonicalIconPt * scale).rounded()))
        let scaleMilli = Int((scale * 1000).rounded())
        let memberKeys = displayMembers.map {
            MemberKey(
                id: $0.id,
                sourcePath: $0.resourceSourcePath,
                iconRevision: customIconStore.iconRevision(for: $0)
            )
        }
        return PreviewKey(
            members: memberKeys,
            appearanceName: appearanceName,
            boundsPixelWidth: pxW,
            boundsPixelHeight: pxH,
            iconPixelSize: iconPx,
            scaleMilli: scaleMilli,
            incomingDropAppID: incomingDropAppID
        )
    }

    func previewCompositeImage(
        boundsSize: CGSize,
        iconSize: CGFloat,
        scale: CGFloat,
        displayMembers: [AppInfo],
        incomingDropAppID: String?,
        appearanceName: String,
        imagesByID: [String: CGImage],
        customIconStore: CustomIconStore = .shared
    ) -> CGImage? {
        guard !displayMembers.isEmpty, boundsSize.width >= 1, boundsSize.height >= 1 else {
            return nil
        }
        let key = makePreviewKey(
            boundsSize: boundsSize,
            iconSize: iconSize,
            scale: scale,
            displayMembers: displayMembers,
            incomingDropAppID: incomingDropAppID,
            appearanceName: appearanceName,
            customIconStore: customIconStore
        )
        if let cached = previewCache.get(key) {
            return cached
        }

        // Strict verification: only generate and cache if all required members have images.
        for app in displayMembers {
            if let incomingDropAppID, app.id == incomingDropAppID {
                continue
            }
            guard imagesByID[app.id] != nil else {
                return nil
            }
        }

        let pxW = key.boundsPixelWidth
        let pxH = key.boundsPixelHeight
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: IconPixelHelpers.displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.interpolationQuality = .high

        let side = Self.canonicalPlatePt
        let folderCenter = CGPoint(x: side * 0.5, y: side * 0.5)
        let effectiveIconSize = Self.canonicalIconPt
        let miniSize = FolderPreviewLayout.miniSize(in: effectiveIconSize)

        let shadowColor = NSColor.black.withAlphaComponent(0.24).cgColor
        let shadowOffsetY = -1.0 * (side / 128.0) * scale
        let shadowBlur = 1.5 * (side / 128.0) * scale
        ctx.setShadow(
            offset: CGSize(width: 0, height: shadowOffsetY),
            blur: shadowBlur,
            color: shadowColor
        )

        for (index, app) in displayMembers.enumerated() {
            if let incomingDropAppID, app.id == incomingDropAppID {
                continue
            }
            guard let cgImage = imagesByID[app.id] else {
                continue
            }
            let center = FolderPreviewLayout.miniCenter(
                index: index,
                folderCenter: folderCenter,
                folderSize: effectiveIconSize,
                yIncreasesDown: true
            )
            let originX = ((center.x - miniSize * 0.5) * scale).rounded()
            let originYTop = ((center.y - miniSize * 0.5) * scale).rounded()
            let snappedPx = (miniSize * scale).rounded()
            let originYBottom = CGFloat(pxH) - originYTop - snappedPx
            let drawRect = CGRect(x: originX, y: originYBottom, width: snappedPx, height: snappedPx)
            ctx.draw(cgImage, in: drawRect)
        }

        guard let image = ctx.makeImage() else { return nil }
        previewCache.set(key, value: image)
        return image
    }
}

/// Geometric and content descriptor for an active folder glass plate on screen.
struct FolderPlateModel: Equatable, Sendable {
    let id: String
    let rect: CGRect
    let alpha: Float
    let members: [AppInfo]
    let previewVisible: Bool
    let iconSize: CGFloat
    let incomingDropAppID: String?
    let isIsolated: Bool
    let customCornerRadius: CGFloat?
    let reusesExistingPresentation: Bool

    init(
        id: String,
        rect: CGRect,
        alpha: Float,
        members: [AppInfo],
        previewVisible: Bool,
        iconSize: CGFloat,
        incomingDropAppID: String? = nil,
        isIsolated: Bool = false,
        customCornerRadius: CGFloat? = nil,
        reusesExistingPresentation: Bool = false
    ) {
        self.id = id
        self.rect = rect
        self.alpha = alpha
        self.members = members
        self.previewVisible = previewVisible
        self.iconSize = iconSize
        self.incomingDropAppID = incomingDropAppID
        self.isIsolated = isIsolated
        self.customCornerRadius = customCornerRadius
        self.reusesExistingPresentation = reusesExistingPresentation
    }
}

/// High-resolution image provider that extracts crisp 512x512 retina CGImages directly.
final class AppIconImageProvider: @unchecked Sendable {
    static let shared = AppIconImageProvider()
    private struct CacheKey: Hashable, Sendable {
        let path: String
        let appearanceName: String
        let revision: UInt64
    }
    private var cache = BoundedLRUCache<CacheKey, CGImage>(capacity: 200, costLimit: 32 * 1024 * 1024)
    private let lock = NSLock()
    private var inflight = InflightDeduplicator<CacheKey, @MainActor (CGImage?) -> Void>()
    private var requestEpoch: UInt64 = 0
    private var appearanceState = AppearanceGenerationState()
    private let cacheVersionLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let customIconStore: CustomIconStore

    var cacheVersion: UInt64 {
        cacheVersionLock.withLock { $0 }
    }

    private func bumpCacheVersion() {
        cacheVersionLock.withLock { $0 &+= 1 }
    }

    init(customIconStore: CustomIconStore = .shared) {
        self.customIconStore = customIconStore
    }

    func setAppearance(_ appearance: NSAppearance) {
        lock.lock()
        guard appearanceState.setImmediate(appearance) else {
            lock.unlock()
            return
        }
        inflight.cancelAll()
        requestEpoch &+= 1
        lock.unlock()
        bumpCacheVersion()
    }

    func setTargetAppearance(_ appearance: NSAppearance, generation: UInt64) {
        lock.lock()
        appearanceState.setTarget(appearance, generation: generation)
        inflight.cancelAll()
        requestEpoch &+= 1
        lock.unlock()
        bumpCacheVersion()
    }

    func invalidate(for app: AppInfo) {
        let path = app.url.path
        lock.lock()
        cache.removeWhere { $0.path == path }
        inflight.cancelAll()
        requestEpoch &+= 1
        lock.unlock()
        bumpCacheVersion()
    }

    func commitAppearanceChange(_ appearance: NSAppearance) {
        let name = appearance.name.rawValue
        lock.lock()
        appearanceState.commit(appearance)

        let readyPaths = Set(cache.keys(where: { $0.appearanceName == name }).map(\.path))
        cache.removeWhere { $0.appearanceName != name && readyPaths.contains($0.path) }
        inflight.cancelAll()
        requestEpoch &+= 1
        lock.unlock()
        bumpCacheVersion()
    }

    private func cacheKey(for app: AppInfo, appearanceName: String, revision: UInt64) -> CacheKey {
        CacheKey(path: app.url.path, appearanceName: appearanceName, revision: revision)
    }

    func hasCachedCGImage(for app: AppInfo, appearanceName: String? = nil) -> Bool {
        cachedCGImage(for: app, appearanceName: appearanceName, allowFallback: false) != nil
    }

    func cachedCGImage(
        for app: AppInfo,
        appearanceName: String,
        minPixelSize: Int
    ) -> CGImage? {
        let revision = customIconStore.iconRevision(for: app)
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(for: app, appearanceName: appearanceName, revision: revision)
        guard let exact = cache.get(key),
              exact.width >= minPixelSize,
              exact.height >= minPixelSize else {
            return nil
        }
        return exact
    }

    func cachedCGImage(
        for app: AppInfo,
        appearanceName: String? = nil,
        allowFallback: Bool = true
    ) -> CGImage? {
        let revision = customIconStore.iconRevision(for: app)
        lock.lock()
        let name = appearanceName ?? appearanceState.currentAppearanceName
        let key = cacheKey(for: app, appearanceName: name, revision: revision)
        if let exact = cache.get(key) {
            lock.unlock()
            return exact
        }
        let epoch = requestEpoch
        lock.unlock()

        if let custom = customIconStore.renderedCGImage(for: app, appearanceName: name, pixelSize: 256) {
            return cacheImage(custom, for: app, key: key, revision: revision, epoch: epoch)
        }

        guard allowFallback else { return nil }
        guard customIconStore.iconRevision(for: app) == revision else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard requestEpoch == epoch else { return nil }
        let path = app.url.path
        return cache.firstValue { $0.path == path && $0.revision == revision }
    }

    /// Returns cached image if available. If missing, only creates synchronously
    /// if `allowCreate` is true (non-animation contexts). In animation frames,
    /// pass `allowCreate: false` to avoid blocking the main thread.
    func cgImage(for app: AppInfo, appearanceName: String? = nil, allowCreate: Bool = true) -> CGImage? {
        let revision = customIconStore.iconRevision(for: app)
        lock.lock()
        let name = appearanceName ?? appearanceState.currentAppearanceName
        let key = cacheKey(for: app, appearanceName: name, revision: revision)
        if let cached = cache.get(key) {
            lock.unlock()
            return cached
        }
        let epoch = requestEpoch
        let appAppearance = (appearanceName != nil ? NSAppearance(named: NSAppearance.Name(name)) : nil) ?? appearanceState.currentAppearance
        lock.unlock()

        if let custom = customIconStore.renderedCGImage(for: app, appearanceName: name, pixelSize: 256) {
            return cacheImage(custom, for: app, key: key, revision: revision, epoch: epoch)
        }

        guard allowCreate else { return nil }
        return createAndCacheImage(for: app, key: key, appearance: appAppearance, revision: revision, epoch: epoch)
    }

    @discardableResult
    func prepare(app: AppInfo) -> CGImage? {
        cgImage(for: app, allowCreate: true)
    }

    func prepare(
        apps: [AppInfo],
        appearance: NSAppearance? = nil,
        generation: UInt64? = nil
    ) {
        for app in apps {
            loadAsync(for: app, appearance: appearance, generation: generation) { _ in }
        }
    }

    func loadAsync(
        for app: AppInfo,
        appearance: NSAppearance? = nil,
        generation: UInt64? = nil,
        completion: @escaping @MainActor (CGImage?) -> Void
    ) {
        let revision = customIconStore.iconRevision(for: app)
        lock.lock()
        let targetApp = appearance ?? appearanceState.activeBakeAppearance
        let targetName = targetApp.name.rawValue
        let key = cacheKey(for: app, appearanceName: targetName, revision: revision)
        let reqGen = generation ?? appearanceState.generation
        let epoch = requestEpoch
        guard reqGen == appearanceState.generation else {
            lock.unlock()
            return
        }
        if let cached = cache.get(key) {
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentRequest(epoch: epoch, app: app, revision: revision) else { return }
                completion(cached)
            }
            return
        }

        guard let requestID = inflight.beginOrJoin(key: key, callback: completion) else {
            lock.unlock()
            return
        }
        lock.unlock()

        AppIconSource.rasterQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.appearanceState.generation == reqGen, self.requestEpoch == epoch,
                  self.inflight.isCurrent(key: key, id: requestID) else {
                self.lock.unlock()
                return
            }
            let cachedInQueue = self.cache.get(key)
            self.lock.unlock()

            let cgImage = cachedInQueue ?? self.createAndCacheImage(
                for: app,
                key: key,
                appearance: targetApp,
                revision: revision,
                epoch: epoch
            )

            self.lock.lock()
            guard self.appearanceState.generation == reqGen, self.requestEpoch == epoch,
                  let pending = self.inflight.complete(key: key, id: requestID) else {
                self.lock.unlock()
                return
            }
            self.lock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for callback in pending {
                    guard self.isCurrentRequest(epoch: epoch, app: app, revision: revision) else { return }
                    callback(cgImage)
                }
            }
        }
    }

    private func isCurrentRequest(epoch: UInt64, app: AppInfo, revision: UInt64) -> Bool {
        guard customIconStore.iconRevision(for: app) == revision else { return false }
        lock.lock()
        defer { lock.unlock() }
        return requestEpoch == epoch
    }

    private func createAndCacheImage(
        for app: AppInfo,
        key: CacheKey,
        appearance: NSAppearance,
        revision: UInt64,
        epoch: UInt64
    ) -> CGImage? {
        var cg: CGImage?
        if let custom = customIconStore.renderedCGImage(
            for: app,
            appearanceName: appearance.name.rawValue,
            pixelSize: 256
        ) {
            cg = custom
        } else {
            appearance.performAsCurrentDrawingAppearance {
                let image = NSWorkspace.shared.icon(forFile: app.url.path)
                // Request 128pt (256px on Retina, >4x for ~24pt 3x3 mini icons)
                image.size = NSSize(width: 128, height: 128)
                var proposedRect = CGRect(origin: .zero, size: image.size)
                cg = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
            }
        }
        guard let cg else { return nil }
        return cacheImage(cg, for: app, key: key, revision: revision, epoch: epoch)
    }

    private func cacheImage(
        _ image: CGImage,
        for app: AppInfo,
        key: CacheKey,
        revision: UInt64,
        epoch: UInt64
    ) -> CGImage? {
        guard customIconStore.iconRevision(for: app) == revision else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard requestEpoch == epoch else { return nil }
        let cost = image.bytesPerRow * image.height
        cache.set(key, value: image, cost: cost)
        bumpCacheVersion()
        return image
    }

    func clear() {
        lock.lock()
        cache.removeAll()
        inflight.cancelAll()
        requestEpoch &+= 1
        lock.unlock()
        bumpCacheVersion()
    }
}

/// Simple container view with flipped geometry (y = 0 at the top).
private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@available(macOS 26.0, *)
private final class FlippedGlassEffectContainerView: NSGlassEffectContainerView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

internal func withoutImplicitAnimations(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
}

/// Tracks the layer, array index, and pixel radius of a named Core Image
/// filter so repeated frames can update its radius without re-scanning the
/// layer's filter array or resolving a string-based KVC name path.
private final class LayerFilterSlot {
    weak var layer: CALayer?
    var filterIndex: Int?
    var appliedPixelRadius: CGFloat?

    func invalidate() {
        layer = nil
        filterIndex = nil
        appliedPixelRadius = nil
    }
}

/// An individual folder glass plate item using native CALayer architecture.
///
/// On macOS 26+: uses genuine system `NSGlassEffectView` with `.regular` style
/// and embeds the 3×3 mini-icon preview in `contentView` on top of the glass plate.
/// Preview mini-icons are rendered as independent GPU `CALayer`s inside `contentView`,
/// completely eliminating CPU CoreGraphics bitmap drawing, cache churn, and scale blur.
final class FolderGlassPlateItemView: NSView {
    private struct PlateLayoutState: Equatable {
        var boundsSize: CGSize = .zero
        var cornerRadius: CGFloat = -1
        var alpha: Float = -1
    }

    private struct PlatePreviewState: Equatable {
        var boundsSize: CGSize = .zero
        var memberIDs: [String] = []
        var memberSourcePaths: [String] = []
        var memberRevisions: [UInt64] = []
        var previewVisible: Bool = false
        var iconSize: CGFloat = -1
        var scale: CGFloat = -1
        var incomingDropAppID: String? = nil
        var appearanceName: String? = nil
        var customIconGlobalRevision: UInt64 = 0
        var imageCacheVersion: UInt64 = 0

        func matchesWithTolerance(_ other: PlatePreviewState, ignoreBoundsAndIconSize: Bool) -> Bool {
            let boundsMatch = ignoreBoundsAndIconSize || (
                abs(boundsSize.width - other.boundsSize.width) < 0.05
                    && abs(boundsSize.height - other.boundsSize.height) < 0.05
                    && abs(iconSize - other.iconSize) < 0.05
            )
            return boundsMatch
                && memberIDs == other.memberIDs
                && memberSourcePaths == other.memberSourcePaths
                && memberRevisions == other.memberRevisions
                && previewVisible == other.previewVisible
                && abs(scale - other.scale) < 0.001
                && incomingDropAppID == other.incomingDropAppID
                && appearanceName == other.appearanceName
        }
    }

    private struct PlateUpdateInput: Equatable {
        let rect: CGRect
        let cornerRadius: CGFloat
        let alpha: Float
        let members: [AppInfo]
        let previewVisible: Bool
        let iconSize: CGFloat
        let incomingDropAppID: String?
        let customIconGlobalRevision: UInt64
        let imageCacheVersion: UInt64
        let backingScale: CGFloat
        let appearanceName: String
        let usesNativeGlassBlur: Bool
    }

    private static let scrollEdgeFilterName = "scrollEdgeBlur"
    private static let depthBlurFilterName = "plateDepthBlur"
    private var scrollEdgeRadius: CGFloat = 0
    private var depthBlurRadius: CGFloat = 0
    private let scrollEdgeSlot = LayerFilterSlot()
    private let depthGlassSlot = LayerFilterSlot()
    private let depthContentSlot = LayerFilterSlot()

    /// Scroll-edge blur belongs to the preview content only. Filtering the
    /// plate's root layer would also filter the native glass view, which
    /// samples the desktop behind the panel and would blur that text too.
    var scrollEdgeBlurTargetLayer: CALayer? { contentView.layer }

    /// Depth-of-field blur applies to the native glass frame and the preview
    /// content together. The glass view's own layer is filtered directly so
    /// the system glass material recedes with the thumbnails instead of
    /// leaving a sharp rounded outline around them.
    var depthBlurTargetLayers: [CALayer] {
        var layers: [CALayer] = []
        if let glassLayer = glassEffectView?.layer {
            layers.append(glassLayer)
        }
        if let contentLayer = contentView.layer {
            layers.append(contentLayer)
        }
        return layers
    }

    var currentScrollEdgeBlurRadius: CGFloat { scrollEdgeRadius }
    var currentDepthBlurRadius: CGFloat { depthBlurRadius }
    /// Locked to the plate bounds in the same step as the native glass view.
    var previewPresentationFrame: CGRect { previewPresentationLayer.frame }

    private func namedFilter(named name: String, on layer: CALayer?) -> (index: Int, filter: CIFilter)? {
        guard let filters = layer?.filters else { return nil }
        for (index, item) in filters.enumerated() {
            if let filter = item as? CIFilter, filter.name == name {
                return (index, filter)
            }
        }
        return nil
    }

    /// Mutates the cached filter by array index and reassigns the layer's
    /// filter array. This avoids KVC name resolution (which rescans the filter
    /// array) while still notifying Core Animation of the parameter change.
    @discardableResult
    private func setFilterRadius(_ pixelRadius: CGFloat, at index: Int, on layer: CALayer) -> Bool {
        guard let filters = layer.filters,
              index >= 0, index < filters.count,
              let filter = filters[index] as? CIFilter else {
            return false
        }
        filter.setValue(pixelRadius, forKey: kCIInputRadiusKey)
        layer.filters = filters
        return true
    }

    private func invalidateSlots(on layer: CALayer) {
        for slot in [scrollEdgeSlot, depthGlassSlot, depthContentSlot] where slot.layer === layer {
            slot.invalidate()
        }
    }

    /// Layer filter radii are supplied in points regardless of backing scale.
    private func pixelRadius(_ radius: CGFloat, for layer: CALayer) -> CGFloat {
        radius
    }

    private func filterMatches(_ slot: LayerFilterSlot, radius: CGFloat, layer: CALayer) -> Bool {
        guard slot.layer === layer, let applied = slot.appliedPixelRadius else {
            return false
        }
        return abs(applied - pixelRadius(radius, for: layer)) <= 0.001
    }

    private func applyNamedFilter(
        named name: String,
        radius: CGFloat,
        on layer: CALayer?,
        slot: LayerFilterSlot
    ) {
        guard let layer else { return }
        let targetPixelRadius = pixelRadius(radius, for: layer)
        if slot.layer === layer,
           let index = slot.filterIndex,
           let applied = slot.appliedPixelRadius {
            if abs(applied - targetPixelRadius) <= 0.001 {
                return
            }
            if setFilterRadius(targetPixelRadius, at: index, on: layer) {
                slot.appliedPixelRadius = targetPixelRadius
                return
            }
            slot.invalidate()
        }
        if let existing = namedFilter(named: name, on: layer) {
            let current = (existing.filter.value(forKey: kCIInputRadiusKey) as? NSNumber)?.doubleValue
            if current == nil || abs(CGFloat(current!) - targetPixelRadius) > 0.001 {
                _ = setFilterRadius(targetPixelRadius, at: existing.index, on: layer)
            }
            slot.filterIndex = existing.index
        } else {
            guard let created = CIFilter(name: "CIGaussianBlur") else { return }
            created.name = name
            created.setValue(targetPixelRadius, forKey: kCIInputRadiusKey)
            var filters = layer.filters ?? []
            filters.append(created)
            layer.filters = filters
            slot.filterIndex = filters.count - 1
        }
        slot.layer = layer
        slot.appliedPixelRadius = targetPixelRadius
    }

    private func removeNamedFilter(
        named name: String,
        from layer: CALayer?,
        slot: LayerFilterSlot
    ) {
        slot.invalidate()
        guard let layer, let filters = layer.filters, !filters.isEmpty else { return }
        let remaining = filters.filter { ($0 as? CIFilter)?.name != name }
        if remaining.count != filters.count {
            // Removing an entry shifts the indexes of sibling filters on the
            // same layer; force them to re-resolve on their next update.
            invalidateSlots(on: layer)
            layer.filters = remaining.isEmpty ? nil : remaining
        }
    }

    private func clearDepthFilters() {
        removeNamedFilter(named: Self.depthBlurFilterName, from: glassEffectView?.layer, slot: depthGlassSlot)
        removeNamedFilter(named: Self.depthBlurFilterName, from: contentView.layer, slot: depthContentSlot)
    }

    private struct EdgeMask: Equatable {
        let size: CGSize
        let top: CGFloat
        let header: CGFloat
        let intensity: CGFloat
        let scale: CGFloat
    }
    private static let wholePlateFilterName = "plateEdge"
    private struct EdgeRimProxyPresentation: Equatable {
        let bounds: CGRect
        let cornerRadius: CGFloat
        let isDark: Bool
    }
    private var edgeMask: EdgeMask?
    private let edgeRimProxy = CAShapeLayer()
    private var edgeRimProxyPresentation: EdgeRimProxyPresentation?
    private let nativeEdgeMask = CAGradientLayer()
    private let proxyEdgeMask = CAGradientLayer()
    private let glassMaskWrapper = FlippedContainerView()
    private weak var maskedGlassLayer: CALayer?
    private var usesGlassMaskWrapper = false
    private lazy var wholePlateGradientFilter: CIFilter? = {
        guard let filter = CIFilter(name: "CISmoothLinearGradient") else { return nil }
        filter.setValue(CIColor.black, forKey: "inputColor0")
        filter.setValue(CIColor.white, forKey: "inputColor1")
        return filter
    }()

    private var shouldHideNativeGlass: Bool {
        isGlassCulled
    }

    private func applyNativeGlassVisibility() {
        guard let glass = glassEffectView else { return }
        let hidden = shouldHideNativeGlass
        glass.isHidden = hidden
    }

    /// A small soft silhouette supplies the outline compensation where the
    /// native material fades, without a hard stroke or filtering live glass.
    private func updateEdgeRimProxy(intensity: CGFloat) {
        let corner = layoutState.cornerRadius > 0 ? layoutState.cornerRadius : bounds.width * 0.225
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let nextPresentation = EdgeRimProxyPresentation(
            bounds: bounds,
            cornerRadius: corner,
            isDark: dark
        )
        if nextPresentation != edgeRimProxyPresentation {
            let path = CGPath(
                roundedRect: bounds,
                cornerWidth: corner,
                cornerHeight: corner,
                transform: nil
            )
            edgeRimProxy.frame = bounds
            edgeRimProxy.path = path
            edgeRimProxy.fillColor = NSColor(white: 1, alpha: dark ? 0.20 : 0.26).cgColor
            edgeRimProxy.strokeColor = nil
            edgeRimProxy.lineWidth = 0
            edgeRimProxy.shadowPath = path
            edgeRimProxy.shadowColor = NSColor.white.cgColor
            edgeRimProxy.shadowOpacity = dark ? 0.12 : 0.16
            edgeRimProxy.shadowRadius = 3
            edgeRimProxy.shadowOffset = .zero
            edgeRimProxyPresentation = nextPresentation
        }
    }

    private func clearWholePlateScrollBlur() {
        if let layer = contentView.layer, let filters = layer.filters, !filters.isEmpty {
            let remaining = filters.filter { ($0 as? CIFilter)?.name != Self.wholePlateFilterName }
            if remaining.count != filters.count {
                invalidateSlots(on: layer)
                layer.filters = remaining.isEmpty ? nil : remaining
            }
        }
        edgeMask = nil
        edgeRimProxy.isHidden = true
        edgeRimProxy.mask = nil
        if maskedGlassLayer?.mask === nativeEdgeMask {
            maskedGlassLayer?.mask = nil
        }
        maskedGlassLayer = nil
        if usesGlassMaskWrapper, let glass = glassEffectView {
            glassMaskWrapper.layer?.mask = nil
            if let parent = glassMaskWrapper.superview {
                glass.removeFromSuperview()
                parent.addSubview(glass, positioned: .below, relativeTo: glassMaskWrapper)
                glass.frame = bounds
            }
            glassMaskWrapper.removeFromSuperview()
            usesGlassMaskWrapper = false
        }
    }

    private static let edgeMaskColors: [CGColor] = (0...255).map {
        NSColor(white: 1, alpha: CGFloat($0) / 255).cgColor
    }

    private func updateComplementaryEdgeMasks(top: CGFloat, header: CGFloat, intensity: CGFloat, scale: CGFloat) {
        guard let glass = glassEffectView, let glassLayer = glass.layer,
              let contentLayer = contentView.layer else { return }
        let target: CALayer
        if usesGlassMaskWrapper {
            guard let wrapperLayer = glassMaskWrapper.layer else { return }
            target = wrapperLayer
            glassMaskWrapper.frame = bounds
            glass.frame = glassMaskWrapper.bounds
        } else if glassLayer.mask == nil || glassLayer.mask === nativeEdgeMask {
            target = glassLayer
        } else {
            guard let parent = glass.superview else { return }
            glassMaskWrapper.wantsLayer = true
            glassMaskWrapper.frame = glass.frame
            glassMaskWrapper.autoresizingMask = [.width, .height]
            parent.addSubview(glassMaskWrapper, positioned: .below, relativeTo: glass)
            glass.removeFromSuperview()
            glassMaskWrapper.addSubview(glass)
            glass.frame = glassMaskWrapper.bounds
            guard let wrapperLayer = glassMaskWrapper.layer else { return }
            usesGlassMaskWrapper = true
            target = wrapperLayer
        }
        if maskedGlassLayer !== target, maskedGlassLayer?.mask === nativeEdgeMask {
            maskedGlassLayer?.mask = nil
        }
        maskedGlassLayer = target
        let sampleCount = 17
        var nativeColors: [CGColor] = []
        var proxyColors: [CGColor] = []
        nativeColors.reserveCapacity(sampleCount)
        proxyColors.reserveCapacity(sampleCount)
        for index in 0..<sampleCount {
            let fraction = CGFloat(index) / CGFloat(sampleCount - 1)
            let weight = min(1, max(0, ScrollEdgeBlur.radius(
                at: top + fraction * bounds.height, header: header, intensity: intensity
            ) / ScrollEdgeBlur.maximumRadius))
            let proxyIndex = Int((weight * 255).rounded())
            nativeColors.append(Self.edgeMaskColors[255 - proxyIndex])
            proxyColors.append(Self.edgeMaskColors[proxyIndex])
        }
        let nativeView: NSView = usesGlassMaskWrapper ? glassMaskWrapper : glass
        let topPoint = CGPoint(x: bounds.midX, y: bounds.minY)
        let bottomPoint = CGPoint(x: bounds.midX, y: bounds.maxY)
        let nativeTop = nativeView.convertToLayer(nativeView.convert(topPoint, from: self))
        let nativeBottom = nativeView.convertToLayer(nativeView.convert(bottomPoint, from: self))
        let contentTop = contentView.convertToLayer(contentView.convert(topPoint, from: self))
        let contentBottom = contentView.convertToLayer(contentView.convert(bottomPoint, from: self))
        let proxyTop = edgeRimProxy.convert(contentTop, from: contentLayer)
        let proxyBottom = edgeRimProxy.convert(contentBottom, from: contentLayer)
        for (mask, owner, localTop, localBottom) in [
            (nativeEdgeMask, target, nativeTop, nativeBottom),
            (proxyEdgeMask, edgeRimProxy, proxyTop, proxyBottom)
        ] {
            mask.frame = owner.bounds
            mask.contentsScale = scale
            let ownerBounds = owner.bounds
            guard ownerBounds.width > 0, ownerBounds.height > 0 else { return }
            mask.startPoint = CGPoint(x: (localTop.x - ownerBounds.minX) / ownerBounds.width,
                                      y: (localTop.y - ownerBounds.minY) / ownerBounds.height)
            mask.endPoint = CGPoint(x: (localBottom.x - ownerBounds.minX) / ownerBounds.width,
                                    y: (localBottom.y - ownerBounds.minY) / ownerBounds.height)
            mask.locations = nil
        }
        let centerWeight = ScrollEdgeBlur.radius(
            at: top + bounds.height * 0.5, header: header, intensity: intensity
        ) / ScrollEdgeBlur.maximumRadius
        let rimFade = min(1, max(0, (centerWeight - 0.95) / 0.05))
        let rimOpacity = 1 - rimFade * rimFade * (3 - 2 * rimFade)
        edgeRimProxy.opacity = Float(rimOpacity)
        edgeRimProxy.isHidden = rimOpacity <= 0.001
        nativeEdgeMask.colors = nativeColors
        proxyEdgeMask.colors = proxyColors
        target.mask = nativeEdgeMask
        edgeRimProxy.mask = proxyEdgeMask
    }

    /// Fade the live glass into a proxy that shares the preview blur.
    func setWholePlateScrollBlur(header: CGFloat, intensity: CGFloat, offsetY: CGFloat) {
        guard !isGlassCulled else { return }
        let top = frame.minY - offsetY
        let name = Self.wholePlateFilterName
        let target = contentView.layer
        guard header > 0, intensity > 0, top < ScrollEdgeBlur.endY(header: header),
              top + bounds.height > 0, !bounds.isEmpty, let target else {
            if edgeMask != nil || maskedGlassLayer != nil {
                clearWholePlateScrollBlur()
                applyNativeGlassVisibility()
            }
            return
        }
        let scale = window?.backingScaleFactor
            ?? (target.contentsScale > 0 ? target.contentsScale : 1)
        let next = EdgeMask(
            size: bounds.size,
            top: top,
            header: header,
            intensity: intensity,
            scale: scale
        )
        updateEdgeRimProxy(intensity: intensity)
        let existing = namedFilter(named: name, on: target)
        guard next != edgeMask || existing == nil || maskedGlassLayer?.mask !== nativeEdgeMask else {
            return
        }
        updateComplementaryEdgeMasks(top: top, header: header, intensity: intensity, scale: scale)
        let gradient = ScrollEdgeBlur.maskGradient(header: header, travel: -top)
        let radius = ScrollEdgeBlur.maximumRadius * intensity
        let filterBounds = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: bounds.height
        )
        let margin = ceil(radius * 3) + 2
        let extent = filterBounds.insetBy(dx: -margin, dy: -margin)
        // The gradient is in flipped view points; Core Image uses bottom-up coordinates.
        let maskBlackY = bounds.height - gradient.black.y
        let maskWhiteY = bounds.height - gradient.white.y
        guard let gradientFilter = wholePlateGradientFilter else { return }
        gradientFilter.setValue(CIVector(x: 0, y: maskBlackY), forKey: "inputPoint0")
        gradientFilter.setValue(CIVector(x: 0, y: maskWhiteY), forKey: "inputPoint1")
        guard let mask = gradientFilter.outputImage?.cropped(to: extent) else { return }

        if let existing {
            let filters = target.filters ?? []
            guard existing.index >= 0, existing.index < filters.count,
                  let installed = filters[existing.index] as? CIFilter,
                  installed === existing.filter else {
                return
            }
            let currentRadius = (installed.value(forKey: kCIInputRadiusKey) as? NSNumber)?.doubleValue
            target.setValue(mask, forKeyPath: "filters.\(name).inputMask")
            if currentRadius == nil || abs(CGFloat(currentRadius!) - radius) > 0.001 {
                target.setValue(radius, forKeyPath: "filters.\(name).inputRadius")
            }
        } else {
            guard let created = CIFilter(name: "CIMaskedVariableBlur") else { return }
            created.name = name
            created.setValue(mask, forKey: "inputMask")
            created.setValue(radius, forKey: kCIInputRadiusKey)
            var filters = target.filters ?? []
            filters.append(created)
            target.filters = filters
        }
        edgeMask = next
    }

    func setScrollEdgeBlurRadius(_ radius: CGFloat) {
        guard !isGlassCulled else { return }
        // Skip ordinary unblurred plates and insignificant frame-to-frame changes.
        let next = radius > 0.1 ? radius : 0
        let targetLayer = scrollEdgeBlurTargetLayer
        if next == 0 {
            guard scrollEdgeRadius != 0 || scrollEdgeSlot.appliedPixelRadius != nil else {
                return
            }
            scrollEdgeRadius = 0
            removeNamedFilter(named: Self.scrollEdgeFilterName, from: targetLayer, slot: scrollEdgeSlot)
            return
        }
        if abs(next - scrollEdgeRadius) <= 0.05,
           let targetLayer,
           filterMatches(scrollEdgeSlot, radius: next, layer: targetLayer) {
            return
        }
        scrollEdgeRadius = next
        applyNamedFilter(
            named: Self.scrollEdgeFilterName,
            radius: next,
            on: targetLayer,
            slot: scrollEdgeSlot
        )
    }

    func setDepthBlurRadius(_ radius: CGFloat) {
        guard !isGlassCulled else { return }
        let next = radius > 0.1 ? radius : 0
        if usesNativeGlassBlur {
            guard depthBlurRadius != 0
                || depthGlassSlot.appliedPixelRadius != nil
                || depthContentSlot.appliedPixelRadius != nil else {
                return
            }
            depthBlurRadius = 0
            clearDepthFilters()
            return
        }
        if next == 0 {
            guard depthBlurRadius != 0
                || depthGlassSlot.appliedPixelRadius != nil
                || depthContentSlot.appliedPixelRadius != nil else {
                return
            }
            depthBlurRadius = 0
            clearDepthFilters()
            return
        }
        let glassLayer = glassEffectView?.layer
        let contentLayer = contentView.layer
        let glassMatches: Bool = if let glassLayer {
            filterMatches(depthGlassSlot, radius: next, layer: glassLayer)
        } else {
            depthGlassSlot.appliedPixelRadius == nil
        }
        let contentMatches: Bool = if let contentLayer {
            filterMatches(depthContentSlot, radius: next, layer: contentLayer)
        } else {
            depthContentSlot.appliedPixelRadius == nil
        }
        if abs(next - depthBlurRadius) <= 0.05 && glassMatches && contentMatches {
            return
        }
        depthBlurRadius = next
        applyNamedFilter(
            named: Self.depthBlurFilterName,
            radius: next,
            on: glassLayer,
            slot: depthGlassSlot
        )
        applyNamedFilter(
            named: Self.depthBlurFilterName,
            radius: next,
            on: contentLayer,
            slot: depthContentSlot
        )
    }

    private var glassEffectView: NSView?
    private var isGlassCulled = false
    private let contentView = FlippedContainerView()
    private let previewPresentationLayer = CALayer()
    private let compositePreviewLayer = CALayer()
    private var compositePreviewActive = false
    private var previewLayers: [CALayer] = []
    private var previewSlotPresentationLayers: [CALayer] = []
    private var frameOwnedPreviewIDs: Set<String>?
    private var crossfadePreviewLayers: [CALayer] = []
    private var currentDisplayMemberIDs: [String] = []
    private var loadedMemberImages: [String: CGImage] = [:]

    var usesNativeGlassBlur: Bool = false {
        didSet {
            guard usesNativeGlassBlur != oldValue else { return }
            clearWholePlateScrollBlur()
            if usesNativeGlassBlur {
                setDepthBlurRadius(0)
                setScrollEdgeBlurRadius(0)
            }
            updateViewHierarchy()
        }
    }

    private var layoutState = PlateLayoutState()
    private var previewState = PlatePreviewState()
    private var lastUpdateInput: PlateUpdateInput?
    private var reusablePresentationActive = false
    private var currentMembers: [AppInfo] = []
    private var currentPreviewVisible: Bool = false
    private var currentIncomingDropAppID: String? = nil
    private var previewRequestGeneration: UInt64 = 0

    func resetCachedState() {
        clearReusablePresentation()
        previewRequestGeneration &+= 1
        currentDisplayMemberIDs = []
        loadedMemberImages.removeAll(keepingCapacity: true)
        compositePreviewLayer.contents = nil
        compositePreviewLayer.isHidden = true
        compositePreviewActive = false
        layoutState = PlateLayoutState()
        previewState = PlatePreviewState()
        lastUpdateInput = nil
        clearWholePlateScrollBlur()
        scrollEdgeRadius = 0
        depthBlurRadius = 0
        scrollEdgeSlot.invalidate()
        depthGlassSlot.invalidate()
        depthContentSlot.invalidate()
        layer?.filters = nil
        glassEffectView?.layer?.filters = nil
        contentView.layer?.filters = nil
        glassEffectView?.frame = bounds
        applyNativeGlassVisibility()
        contentView.frame = bounds
        contentView.isHidden = isGlassCulled
        contentView.alphaValue = 1
        previewPresentationLayer.frame = bounds
        for slot in previewSlotPresentationLayers {
            slot.frame = previewPresentationLayer.bounds
        }
    }

    func setGlassCulled(_ culled: Bool) {
        guard isGlassCulled != culled else { return }
        withoutImplicitAnimations {
            if culled {
                clearWholePlateScrollBlur()
                setScrollEdgeBlurRadius(0)
                setDepthBlurRadius(0)
            }
            isGlassCulled = culled
            applyNativeGlassVisibility()
            contentView.isHidden = culled
        }
    }

    var isReadyForMotionComposite: Bool {
        guard currentPreviewVisible,
              compositePreviewActive,
              !compositePreviewLayer.isHidden,
              let contents = compositePreviewLayer.contents,
              CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else {
            return false
        }
        let image = unsafeBitCast(contents as CFTypeRef, to: CGImage.self)
        return image.width > 0 && image.height > 0
    }

    var hasIdentityMotionPresentation: Bool {
        guard let transform = layer?.transform else { return true }
        return CATransform3DIsIdentity(transform)
    }

    func previewImages() -> [String: CGImage] {
        var result: [String: CGImage] = [:]
        for (i, id) in currentDisplayMemberIDs.enumerated() {
            if let image = loadedMemberImages[id] {
                result[id] = image
            } else if i < previewLayers.count, let image = previewLayers[i].contents {
                result[id] = (image as! CGImage)
            }
        }
        return result
    }

    private var isCompositePreviewActive: Bool {
        compositePreviewActive
    }

    var hasReadyPreviews: Bool {
        guard currentPreviewVisible, !currentDisplayMemberIDs.isEmpty else { return false }
        if isCompositePreviewActive {
            return true
        }
        for (i, id) in currentDisplayMemberIDs.enumerated() {
            if let incoming = currentIncomingDropAppID, id == incoming {
                continue
            }
            if loadedMemberImages[id] != nil {
                continue
            }
            guard i < previewLayers.count else { return false }
            if previewLayers[i].contents == nil || previewLayers[i].isHidden {
                return false
            }
        }
        return true
    }

    private var eligiblePreviewIDs: Set<String> {
        Set(currentDisplayMemberIDs.filter { $0 != currentIncomingDropAppID })
    }

    private var mayUseComposite: Bool {
        frameOwnedPreviewIDs.map { eligiblePreviewIDs.isSubset(of: $0) } ?? true
    }

    func preparePreviewFrame() {
        frameOwnedPreviewIDs = nil
        // Only the transition plate needs a gate per slot; desktop plates keep their existing layers.
        guard previewSlotPresentationLayers.isEmpty else { return }
        for (layer, crossLayer) in zip(previewLayers, crossfadePreviewLayers) {
            let slot = CALayer()
            slot.frame = previewPresentationLayer.bounds
            slot.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            previewPresentationLayer.addSublayer(slot)
            slot.addSublayer(layer)
            slot.addSublayer(crossLayer)
            previewSlotPresentationLayers.append(slot)
        }
    }

    func resolvePreviewFrame() -> Set<String> {
        let owned: Set<String>
        if !currentPreviewVisible {
            owned = []
        } else if isCompositePreviewActive {
            owned = eligiblePreviewIDs
        } else {
            owned = Set(currentDisplayMemberIDs.enumerated().compactMap { index, id in
                guard id != currentIncomingDropAppID, previewLayers.indices.contains(index),
                      previewLayers[index].contents != nil,
                      !previewLayers[index].isHidden,
                      previewLayers[index].opacity > 0 else { return nil }
                return id
            })
        }
        // Async image loads can fill the child layers but cannot reveal unowned slots.
        frameOwnedPreviewIDs = owned
        for (index, slot) in previewSlotPresentationLayers.enumerated() {
            let hidden = !currentDisplayMemberIDs.indices.contains(index)
                || !owned.contains(currentDisplayMemberIDs[index])
            if slot.isHidden != hidden { slot.isHidden = hidden }
        }
        return owned
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        // Core Image filters on the plate's layer tree require in-process
        // rendering; without this AppKit renders out-of-process and ignores
        // the filters.
        layerUsesCoreImageFilters = true

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            let isMacOS26 =
                ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26

            glass.style = isMacOS26 ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = false
            }
            glass.wantsLayer = true
            glass.layerUsesCoreImageFilters = true
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            glassEffectView = glass
        } else {
            let visual = NSVisualEffectView(frame: bounds)
            visual.wantsLayer = true
            visual.layerUsesCoreImageFilters = true
            visual.autoresizingMask = [.width, .height]
            visual.blendingMode = .withinWindow
            visual.material = .hudWindow
            visual.state = .active
            visual.layer?.cornerCurve = .continuous
            visual.layer?.masksToBounds = true
            addSubview(visual)
            glassEffectView = visual
        }

        contentView.frame = bounds
        contentView.wantsLayer = true
        contentView.layerUsesCoreImageFilters = true
        contentView.layer?.masksToBounds = false
        contentView.autoresizingMask = [.width, .height]
        addSubview(contentView, positioned: .above, relativeTo: glassEffectView)
        updateFallbackVisualAppearance()

        edgeRimProxy.isHidden = true
        edgeRimProxy.masksToBounds = false
        contentView.layer?.addSublayer(edgeRimProxy)
        previewPresentationLayer.frame = bounds
        previewPresentationLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        previewPresentationLayer.masksToBounds = false
        contentView.layer?.addSublayer(previewPresentationLayer)

        compositePreviewLayer.frame = bounds
        compositePreviewLayer.contentsGravity = .resizeAspect
        compositePreviewLayer.masksToBounds = false
        compositePreviewLayer.shadowOpacity = 0.0
        compositePreviewLayer.isHidden = true
        previewPresentationLayer.addSublayer(compositePreviewLayer)

        // Pre-create 9 reusable CALayers for fallback / crossfade without live per-icon CALayer drop shadows
        for _ in 0..<FolderPreviewLayout.capacity {
            let layer = CALayer()
            layer.contentsGravity = .resizeAspect
            layer.masksToBounds = false
            layer.shadowColor = NSColor.black.withAlphaComponent(0.24).cgColor
            layer.shadowOpacity = 0.0
            layer.shadowOffset = CGSize(width: 0, height: 1)
            layer.shadowRadius = 1.5
            layer.isHidden = true
            previewPresentationLayer.addSublayer(layer)
            previewLayers.append(layer)

            let crossLayer = CALayer()
            crossLayer.contentsGravity = .resizeAspect
            crossLayer.masksToBounds = false
            crossLayer.shadowColor = NSColor.black.withAlphaComponent(0.24).cgColor
            crossLayer.shadowOpacity = 0.0
            crossLayer.shadowOffset = CGSize(width: 0, height: 1)
            crossLayer.shadowRadius = 1.5
            crossLayer.isHidden = true
            crossLayer.opacity = 0.0
            previewPresentationLayer.addSublayer(crossLayer)
            crossfadePreviewLayers.append(crossLayer)
        }

        updateViewHierarchy()
    }

    private func updateViewHierarchy() {
        guard let glass = glassEffectView else { return }
        withoutImplicitAnimations {
            if usesNativeGlassBlur {
                if #available(macOS 26.0, *), let glassView = glass as? NSGlassEffectView {
                    if glassView.superview !== self {
                        glassView.removeFromSuperview()
                        addSubview(glassView)
                    }
                    if glassView.contentView !== contentView {
                        glassView.contentView = contentView
                    }
                } else {
                    if glass.superview !== self {
                        glass.removeFromSuperview()
                        addSubview(glass)
                    }
                    if contentView.superview !== self {
                        addSubview(contentView, positioned: .above, relativeTo: glass)
                    }
                }
            } else {
                if #available(macOS 26.0, *), let glassView = glass as? NSGlassEffectView {
                    if glassView.contentView === contentView {
                        glassView.contentView = nil
                    }
                }
                if glass.superview !== self {
                    glass.removeFromSuperview()
                    addSubview(glass)
                }
                if contentView.superview !== self {
                    addSubview(contentView, positioned: .above, relativeTo: glass)
                }
            }
            glass.frame = bounds
            applyNativeGlassVisibility()
            contentView.frame = bounds
            contentView.alphaValue = 1.0
            contentView.isHidden = isGlassCulled
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        withoutImplicitAnimations {
            let currentBounds = bounds
            glassEffectView?.frame = currentBounds
            applyNativeGlassVisibility()
            contentView.frame = currentBounds
            // Keep the preview container locked to the plate bounds in the same
            // transaction as the native glass view. Relying on CA autoresizing
            // lets the mini-icon composite trail the plate by a frame while the
            // half-screen panel is being resized.
            previewPresentationLayer.frame = currentBounds
            compositePreviewLayer.frame = currentBounds
            for slot in previewSlotPresentationLayers {
                slot.frame = previewPresentationLayer.bounds
            }
            if currentBounds.size != layoutState.boundsSize {
                layoutState.boundsSize = currentBounds.size
            }
            if depthBlurRadius > 0 { setDepthBlurRadius(depthBlurRadius) }
            if scrollEdgeRadius > 0 { setScrollEdgeBlurRadius(scrollEdgeRadius) }
            if let edgeMask {
                setWholePlateScrollBlur(header: edgeMask.header, intensity: edgeMask.intensity,
                                        offsetY: frame.minY - edgeMask.top)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Moving into a window can recreate the glass backing layer; restore
        // any active plate filters on the current layer instances.
        applyNativeGlassVisibility()
        if depthBlurRadius > 0 { setDepthBlurRadius(depthBlurRadius) }
        if scrollEdgeRadius > 0 { setScrollEdgeBlurRadius(scrollEdgeRadius) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFallbackVisualAppearance()
        // Appearance crossfade is coordinated uniformly via updateAppearanceCrossfade / commitAppearanceCrossfade
    }

    private func updateFallbackVisualAppearance() {
        guard let visual = glassEffectView as? NSVisualEffectView else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            visual.material = .hudWindow
            if isDark {
                visual.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.20).cgColor
                visual.layer?.borderColor = NSColor(white: 1.0, alpha: 0.18).cgColor
            } else {
                visual.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.05).cgColor
                visual.layer?.borderColor = NSColor(white: 1.0, alpha: 0.35).cgColor
            }
            visual.layer?.borderWidth = 0.5
        }
    }

    private func applyPreviewCompositeOrFallback(
        displayMembers: [AppInfo],
        boundsSize: CGSize,
        iconSize: CGFloat,
        scale: CGFloat,
        incomingDropAppID: String?,
        appearanceName: String
    ) {
        guard mayUseComposite else {
            useIndividualLayers(displayMembers: displayMembers, incomingDropAppID: incomingDropAppID)
            return
        }
        let key = FolderPreviewCompositeCache.shared.makePreviewKey(
            boundsSize: boundsSize,
            iconSize: iconSize,
            scale: scale,
            displayMembers: displayMembers,
            incomingDropAppID: incomingDropAppID,
            appearanceName: appearanceName
        )

        // 1. If we already have a cached composite for this exact key, use it directly.
        if let cached = FolderPreviewCompositeCache.shared.cachedPreviewComposite(forKey: key) {
            useComposite(cached, boundsSize: boundsSize, scale: scale)
            return
        }

        // 2. Only generate composite if ALL target images are ready for appearanceName
        var allTargetImagesReady = true
        var targetImagesByID: [String: CGImage] = [:]

        for app in displayMembers {
            if let incomingDropAppID, app.id == incomingDropAppID {
                continue
            }
            if let exact = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: appearanceName, allowFallback: false) {
                targetImagesByID[app.id] = exact
                loadedMemberImages[app.id] = exact
            } else {
                allTargetImagesReady = false
                break
            }
        }

        if allTargetImagesReady,
           let composite = FolderPreviewCompositeCache.shared.previewCompositeImage(
               boundsSize: boundsSize,
               iconSize: iconSize,
               scale: scale,
               displayMembers: displayMembers,
               incomingDropAppID: incomingDropAppID,
               appearanceName: appearanceName,
               imagesByID: targetImagesByID
           ) {
            useComposite(composite, boundsSize: boundsSize, scale: scale)
        } else {
            useIndividualLayers(displayMembers: displayMembers, incomingDropAppID: incomingDropAppID)
        }
    }

    private func useComposite(_ composite: CGImage, boundsSize: CGSize, scale: CGFloat) {
        compositePreviewLayer.frame = CGRect(origin: .zero, size: boundsSize)
        compositePreviewLayer.contentsScale = scale
        compositePreviewLayer.contents = composite
        compositePreviewLayer.opacity = 1.0
        compositePreviewLayer.isHidden = false
        compositePreviewActive = true
        for layer in previewLayers {
            layer.isHidden = true
        }
        for crossLayer in crossfadePreviewLayers {
            crossLayer.isHidden = true
            crossLayer.contents = nil
        }
    }

    private func useIndividualLayers(displayMembers: [AppInfo], incomingDropAppID: String?) {
        compositePreviewLayer.isHidden = true
        compositePreviewLayer.contents = nil
        compositePreviewActive = false
        for (index, layer) in previewLayers.enumerated() {
            if index < displayMembers.count {
                let app = displayMembers[index]
                if let incomingDropAppID, app.id == incomingDropAppID {
                    layer.isHidden = true
                    continue
                }
                if let img = loadedMemberImages[app.id] {
                    layer.contents = img
                    layer.opacity = 1.0
                    layer.isHidden = false
                } else {
                    layer.isHidden = true
                    layer.contents = nil
                }
            } else {
                layer.isHidden = true
                layer.contents = nil
            }
        }
    }

    private func applyMissingSeedImages(
        _ seedImages: [String: CGImage],
        displayMembers: [AppInfo],
        incomingDropAppID: String?
    ) {
        for (index, app) in displayMembers.enumerated() {
            guard index < previewLayers.count else { break }
            if let incomingDropAppID, app.id == incomingDropAppID {
                continue
            }
            let layer = previewLayers[index]
            let isSlotMissing = loadedMemberImages[app.id] == nil
                || layer.contents == nil
                || layer.isHidden
            guard isSlotMissing, let seed = seedImages[app.id] else {
                continue
            }
            loadedMemberImages[app.id] = seed
            layer.contents = seed
            layer.opacity = 1.0
            layer.isHidden = false
        }
    }

    private func areAllPreviewImagesReady(
        displayMembers: [AppInfo],
        incomingDropAppID: String?,
        appearanceName: String
    ) -> Bool {
        displayMembers.allSatisfy { member in
            if let incomingDropAppID, member.id == incomingDropAppID { return true }
            return AppIconImageProvider.shared.hasCachedCGImage(for: member, appearanceName: appearanceName)
        }
    }

    private func applyPreviewImage(_ image: CGImage, for appID: String, to layer: CALayer) {
        loadedMemberImages[appID] = image
        layer.contents = image
        layer.opacity = 1.0
        layer.isHidden = false
    }

    private func loadPreviewIconAsync(
        for app: AppInfo,
        at index: Int,
        layer: CALayer,
        appearance: NSAppearance,
        requestGen: UInt64
    ) {
        AppIconImageProvider.shared.loadAsync(for: app, appearance: appearance) { [weak self, weak layer] cgImage in
            guard let self, let layer, let cgImage else { return }
            guard self.previewRequestGeneration == requestGen,
                  self.currentPreviewVisible,
                  self.currentDisplayMemberIDs.indices.contains(index),
                  self.currentDisplayMemberIDs[index] == app.id,
                  self.currentIncomingDropAppID != app.id else { return }
            self.loadedMemberImages[app.id] = cgImage
            guard !self.isCompositePreviewActive else { return }
            layer.contents = cgImage
            layer.opacity = 1.0
            layer.isHidden = false

            let curDisplay = Array(self.currentMembers.prefix(FolderPreviewLayout.capacity))
            let curAppearanceName = self.effectiveAppearance.name.rawValue
            guard self.areAllPreviewImagesReady(
                displayMembers: curDisplay,
                incomingDropAppID: self.currentIncomingDropAppID,
                appearanceName: curAppearanceName
            ) else { return }

            let curScale = self.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? self.previewState.scale
            withoutImplicitAnimations {
                self.applyPreviewCompositeOrFallback(
                    displayMembers: curDisplay,
                    boundsSize: self.bounds.size,
                    iconSize: self.previewState.iconSize,
                    scale: curScale > 0 ? curScale : 2.0,
                    incomingDropAppID: self.currentIncomingDropAppID,
                    appearanceName: curAppearanceName
                )
            }
        }
    }

    private func clearReusablePresentation() {
        guard reusablePresentationActive else { return }
        reusablePresentationActive = false
        layer?.transform = CATransform3DIdentity
        let alpha = layoutState.alpha >= 0 ? layoutState.alpha : 1
        alphaValue = CGFloat(alpha)
        layer?.opacity = alpha
    }

    /// Root folders only recede for the first 22% of a folder transition.
    /// Transform the already rendered plate instead of resizing its native
    /// glass view and recomposing its preview on each display-link frame.
    func applyReusablePresentation(
        rect: CGRect,
        cornerRadius: CGFloat,
        alpha: Float,
        members: [AppInfo],
        previewVisible: Bool,
        iconSize: CGFloat,
        incomingDropAppID: String?,
        customIconGlobalRevision: UInt64,
        imageCacheVersion: UInt64,
        backingScale: CGFloat,
        appearanceName: String
    ) -> Bool {
        guard !isHidden, previewVisible, hasReadyPreviews,
              let base = lastUpdateInput, let layer, frame == base.rect,
              base.previewVisible, base.members == members,
              base.incomingDropAppID == incomingDropAppID,
              base.customIconGlobalRevision == customIconGlobalRevision,
              base.imageCacheVersion == imageCacheVersion,
              abs(base.backingScale - backingScale) < 0.001,
              base.appearanceName == appearanceName,
              base.usesNativeGlassBlur == usesNativeGlassBlur,
              base.iconSize > 0,
              base.rect.width > 0, base.rect.height > 0,
              rect.width > 0, rect.height > 0, alpha > 0.001 else {
            return false
        }
        let scale = rect.width / base.rect.width
        guard abs(rect.height / base.rect.height - scale) < 0.002,
              abs(base.cornerRadius * scale - cornerRadius) < max(0.05, abs(cornerRadius) * 0.002),
              abs(base.iconSize * scale - iconSize) < max(0.05, abs(iconSize) * 0.002),
              scale.isFinite, scale > 0 else {
            return false
        }
        reusablePresentationActive = true
        setWholePlateScrollBlur(header: 0, intensity: 0, offsetY: 0)
        setScrollEdgeBlurRadius(0)
        setDepthBlurRadius(0)
        let anchor = layer.anchorPoint
        let baseSize = base.rect.size
        let targetOrigin = rect.origin
        let baseOrigin = base.rect.origin
        let tx = targetOrigin.x - baseOrigin.x
            + (scale - 1) * anchor.x * baseSize.width
        let ty = targetOrigin.y - baseOrigin.y
            + (scale - 1) * anchor.y * baseSize.height
        let resize = CATransform3DMakeScale(scale, scale, 1)
        let translate = CATransform3DMakeTranslation(tx, ty, 0)
        layer.transform = CATransform3DConcat(resize, translate)
        alphaValue = CGFloat(alpha)
        layer.opacity = alpha
        return true
    }

    func update(
        rect: CGRect,
        cornerRadius: CGFloat,
        alpha: Float,
        members: [AppInfo],
        previewVisible: Bool,
        iconSize: CGFloat,
        incomingDropAppID: String?,
        seedImages: [String: CGImage]? = nil,
        customIconGlobalRevision: UInt64 = CustomIconStore.shared.globalRevision,
        imageCacheVersion: UInt64 = AppIconImageProvider.shared.cacheVersion,
        backingScale: CGFloat? = nil,
        appearanceName: String? = nil
    ) {
        clearReusablePresentation()
        let scale = backingScale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let resolvedAppearanceName = appearanceName ?? effectiveAppearance.name.rawValue
        let nextUpdateInput = PlateUpdateInput(
            rect: rect,
            cornerRadius: cornerRadius,
            alpha: alpha,
            members: members,
            previewVisible: previewVisible,
            iconSize: iconSize,
            incomingDropAppID: incomingDropAppID,
            customIconGlobalRevision: customIconGlobalRevision,
            imageCacheVersion: imageCacheVersion,
            backingScale: scale,
            appearanceName: resolvedAppearanceName,
            usesNativeGlassBlur: usesNativeGlassBlur
        )
        let hasSeedImages = seedImages?.isEmpty == false
        if !hasSeedImages, lastUpdateInput == nextUpdateInput, frame == rect {
            return
        }
        defer { lastUpdateInput = nextUpdateInput }

        currentMembers = members
        currentPreviewVisible = previewVisible
        currentIncomingDropAppID = incomingDropAppID

        if frame != rect {
            frame = rect
        }
        let currentBounds = bounds
        let sizeChanged = currentBounds.size != layoutState.boundsSize
        if sizeChanged {
            glassEffectView?.frame = currentBounds
            applyNativeGlassVisibility()
            contentView.frame = currentBounds
            previewPresentationLayer.frame = currentBounds
            compositePreviewLayer.frame = currentBounds
            for slot in previewSlotPresentationLayers {
                slot.frame = previewPresentationLayer.bounds
            }
            layoutState.boundsSize = currentBounds.size
        }
        if alpha != layoutState.alpha {
            alphaValue = CGFloat(alpha)
            layoutState.alpha = alpha
        }

        if cornerRadius != layoutState.cornerRadius || sizeChanged {
            if #available(macOS 26.0, *), let glass = glassEffectView as? NSGlassEffectView {
                glass.cornerRadius = cornerRadius
            } else if let visual = glassEffectView as? NSVisualEffectView {
                visual.layer?.cornerRadius = cornerRadius
            }
            layoutState.cornerRadius = cornerRadius
        }

        guard previewVisible, !members.isEmpty else {
            if previewState.previewVisible != previewVisible || !previewState.memberIDs.isEmpty {
                previewRequestGeneration &+= 1
                loadedMemberImages.removeAll(keepingCapacity: true)
                compositePreviewLayer.isHidden = true
                compositePreviewLayer.contents = nil
                compositePreviewActive = false
                for layer in previewLayers {
                    layer.isHidden = true
                    layer.contents = nil
                }
                for layer in crossfadePreviewLayers {
                    layer.isHidden = true
                    layer.contents = nil
                }
                previewState.previewVisible = previewVisible
                previewState.memberIDs = []
                currentDisplayMemberIDs = []
            }
            return
        }

        let isCompositeActive = isCompositePreviewActive
        let membersPrefix = members.prefix(FolderPreviewLayout.capacity)

        let boundsMatchFast = isCompositeActive || (
            abs(currentBounds.size.width - previewState.boundsSize.width) < 0.05
                && abs(currentBounds.size.height - previewState.boundsSize.height) < 0.05
                && abs(iconSize - previewState.iconSize) < 0.05
        )
        let membersMatchFast = membersPrefix.count == previewState.memberIDs.count
            && zip(membersPrefix, previewState.memberIDs).allSatisfy { $0.id == $1 }
            && membersPrefix.elementsEqual(previewState.memberSourcePaths) { $0.resourceSourcePath == $1 }
        let basicStateMatches = boundsMatchFast
            && membersMatchFast
            && previewVisible == previewState.previewVisible
            && abs(scale - previewState.scale) < 0.001
            && incomingDropAppID == previewState.incomingDropAppID
            && resolvedAppearanceName == previewState.appearanceName
            && customIconGlobalRevision == previewState.customIconGlobalRevision

        if basicStateMatches {
            if isCompositeActive {
                return
            }
            if imageCacheVersion == previewState.imageCacheVersion {
                if let seedImages, !seedImages.isEmpty {
                    applyMissingSeedImages(
                        seedImages,
                        displayMembers: Array(membersPrefix),
                        incomingDropAppID: incomingDropAppID
                    )
                }
                return
            }
        }

        let displayMembers = Array(membersPrefix)
        let memberIDs = displayMembers.map(\.id)
        let currentRevisions = displayMembers.map { CustomIconStore.shared.iconRevision(for: $0) }
        let nextPreviewState = PlatePreviewState(
            boundsSize: currentBounds.size,
            memberIDs: memberIDs,
            memberSourcePaths: displayMembers.map(\.resourceSourcePath),
            memberRevisions: currentRevisions,
            previewVisible: previewVisible,
            iconSize: iconSize,
            scale: scale,
            incomingDropAppID: incomingDropAppID,
            appearanceName: resolvedAppearanceName,
            customIconGlobalRevision: customIconGlobalRevision,
            imageCacheVersion: imageCacheVersion
        )

        let needsPromotionToComposite = !isCompositeActive && areAllPreviewImagesReady(
            displayMembers: displayMembers,
            incomingDropAppID: incomingDropAppID,
            appearanceName: resolvedAppearanceName
        )
        let contentUnchanged = !needsPromotionToComposite
            && nextPreviewState.matchesWithTolerance(previewState, ignoreBoundsAndIconSize: isCompositeActive)

        if contentUnchanged {
            previewState.customIconGlobalRevision = customIconGlobalRevision
            previewState.imageCacheVersion = imageCacheVersion
            if !isCompositeActive, let seedImages, !seedImages.isEmpty {
                applyMissingSeedImages(
                    seedImages,
                    displayMembers: displayMembers,
                    incomingDropAppID: incomingDropAppID
                )
            }
            return
        }

        previewRequestGeneration &+= 1
        let requestGen = previewRequestGeneration

        let previousDisplayMemberIDs = currentDisplayMemberIDs
        let previousMemberRevisions = previewState.memberRevisions
        let previousAppearanceName = previewState.appearanceName
        let previousLoadedImages = loadedMemberImages
        let previousPaths = previewState.memberSourcePaths

        previewState = nextPreviewState
        currentDisplayMemberIDs = memberIDs
        loadedMemberImages.removeAll(keepingCapacity: true)

        let side = min(currentBounds.width, currentBounds.height)
        let folderCenter = CGPoint(x: side * 0.5, y: side * 0.5)
        let effectiveIconSize = iconSize > 0 ? iconSize : (side / 0.8125)
        let miniSize = FolderPreviewLayout.miniSize(in: effectiveIconSize)

        for (index, layer) in previewLayers.enumerated() {
            if index < displayMembers.count {
                let app = displayMembers[index]

                // Ghost icon elimination: hide mini icon if this app is actively being dragged over the folder
                if let incomingDropAppID, app.id == incomingDropAppID {
                    layer.isHidden = true
                    if index < crossfadePreviewLayers.count {
                        crossfadePreviewLayers[index].isHidden = true
                    }
                    continue
                }

                let center = FolderPreviewLayout.miniCenter(
                    index: index,
                    folderCenter: folderCenter,
                    folderSize: effectiveIconSize,
                    yIncreasesDown: true
                )

                // Pixel snap to avoid retina subpixel blur
                let originX = ((center.x - miniSize * 0.5) * scale).rounded() / scale
                let originY = ((center.y - miniSize * 0.5) * scale).rounded() / scale
                let snappedSize = (miniSize * scale).rounded() / scale

                layer.frame = CGRect(x: originX, y: originY, width: snappedSize, height: snappedSize)
                layer.contentsScale = scale

                let hasSameMemberRevision = index < previousMemberRevisions.count
                    && index < currentRevisions.count
                    && previousMemberRevisions[index] == currentRevisions[index]
                let canRetainExistingImage = hasSameMemberRevision
                    && previousAppearanceName == resolvedAppearanceName
                    && previousDisplayMemberIDs.indices.contains(index) && previousDisplayMemberIDs[index] == app.id
                    && previousPaths.indices.contains(index) && previousPaths[index] == app.resourceSourcePath
                    && previousLoadedImages[app.id] != nil

                let isTargetImageCached = AppIconImageProvider.shared.hasCachedCGImage(for: app, appearanceName: resolvedAppearanceName)

                if isTargetImageCached,
                   let exact = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: resolvedAppearanceName, allowFallback: false) {
                    applyPreviewImage(exact, for: app.id, to: layer)
                } else {
                    // Target image is not yet cached for this appearance.
                    // Temporary display: fallback image / seed / retained image to avoid flashing blank
                    if let fallback = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: resolvedAppearanceName, allowFallback: true) {
                        applyPreviewImage(fallback, for: app.id, to: layer)
                    } else if let seed = seedImages?[app.id] {
                        applyPreviewImage(seed, for: app.id, to: layer)
                    } else if canRetainExistingImage, let retained = previousLoadedImages[app.id] {
                        applyPreviewImage(retained, for: app.id, to: layer)
                    } else {
                        layer.isHidden = true
                        layer.contents = nil
                        loadedMemberImages.removeValue(forKey: app.id)
                    }

                    // Continue loading target theme icon asynchronously
                    loadPreviewIconAsync(
                        for: app,
                        at: index,
                        layer: layer,
                        appearance: effectiveAppearance,
                        requestGen: requestGen
                    )
                }
            } else {
                layer.isHidden = true
                layer.contents = nil
                if index < crossfadePreviewLayers.count {
                    crossfadePreviewLayers[index].isHidden = true
                    crossfadePreviewLayers[index].contents = nil
                }
            }
        }

        applyPreviewCompositeOrFallback(
            displayMembers: displayMembers,
            boundsSize: currentBounds.size,
            iconSize: iconSize,
            scale: scale,
            incomingDropAppID: incomingDropAppID,
            appearanceName: resolvedAppearanceName
        )
    }

    private static func blendCrossfadeImages(old: CGImage, new: CGImage, progress: CGFloat) -> CGImage? {
        if old === new { return new }
        let w = max(old.width, new.width)
        let h = max(old.height, new.height)
        guard w > 0, h > 0 else { return new }
        let colorSpace = new.colorSpace
            ?? old.colorSpace
            ?? IconPixelHelpers.sRGB
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return new }

        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setAlpha(1.0 - progress)
        ctx.draw(old, in: rect)
        ctx.setBlendMode(.plusLighter)
        ctx.setAlpha(progress)
        ctx.draw(new, in: rect)
        return ctx.makeImage()
    }

    func updateAppearanceCrossfade(
        progress: CGFloat,
        fromAppearance: NSAppearance,
        toAppearance: NSAppearance
    ) {
        guard currentPreviewVisible, !currentMembers.isEmpty else { return }
        let displayMembers = Array(currentMembers.prefix(FolderPreviewLayout.capacity))
        let toName = toAppearance.name.rawValue
        let fromName = fromAppearance.name.rawValue
        let p = Float(min(1.0, max(0.0, progress)))

        withoutImplicitAnimations {
            compositePreviewLayer.isHidden = true
            compositePreviewLayer.contents = nil
            compositePreviewActive = false

            for (index, layer) in previewLayers.enumerated() {
                guard index < displayMembers.count, index < crossfadePreviewLayers.count else {
                    continue
                }
                let app = displayMembers[index]
                if let incoming = currentIncomingDropAppID, app.id == incoming {
                    layer.isHidden = true
                    crossfadePreviewLayers[index].isHidden = true
                    continue
                }
                let crossLayer = crossfadePreviewLayers[index]
                crossLayer.isHidden = true
                crossLayer.contents = nil
                crossLayer.opacity = 0.0

                let newImg = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: toName, allowFallback: false)
                    ?? AppIconImageProvider.shared.cachedCGImage(for: app)
                let oldImg = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: fromName, allowFallback: false)
                    ?? AppIconImageProvider.shared.cachedCGImage(for: app, allowFallback: true)

                guard oldImg != nil || newImg != nil else {
                    layer.isHidden = true
                    continue
                }
                layer.isHidden = false
                if let oldImg, let newImg {
                    if p <= 0.001 {
                        layer.contents = oldImg
                    } else if p >= 0.999 {
                        layer.contents = newImg
                    } else {
                        layer.contents = Self.blendCrossfadeImages(old: oldImg, new: newImg, progress: CGFloat(p)) ?? newImg
                    }
                    layer.opacity = 1.0
                } else if let oldImg {
                    layer.contents = oldImg
                    layer.opacity = Float(1.0 - p)
                } else if let newImg {
                    layer.contents = newImg
                    layer.opacity = Float(p)
                }
            }
        }
    }

    func commitAppearanceCrossfade(toAppearance: NSAppearance) {
        let toName = toAppearance.name.rawValue
        lastUpdateInput = nil
        previewState.appearanceName = toName
        withoutImplicitAnimations {
            let displayMembers = Array(currentMembers.prefix(FolderPreviewLayout.capacity))
            let requestGen = previewRequestGeneration
            for (index, layer) in previewLayers.enumerated() {
                if index < displayMembers.count {
                    let app = displayMembers[index]
                    if let newImg = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: toName, allowFallback: false) {
                        loadedMemberImages[app.id] = newImg
                        layer.contents = newImg
                    } else {
                        if let fallback = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: toName, allowFallback: true) {
                            loadedMemberImages[app.id] = fallback
                            layer.contents = fallback
                        }
                        loadPreviewIconAsync(
                            for: app,
                            at: index,
                            layer: layer,
                            appearance: toAppearance,
                            requestGen: requestGen
                        )
                    }
                    layer.opacity = 1.0
                }
                if index < crossfadePreviewLayers.count {
                    let crossLayer = crossfadePreviewLayers[index]
                    crossLayer.contents = nil
                    crossLayer.opacity = 0.0
                    crossLayer.isHidden = true
                }
            }
            let scale = window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? (previewState.scale > 0 ? previewState.scale : 2.0)
            applyPreviewCompositeOrFallback(
                displayMembers: displayMembers,
                boundsSize: bounds.size,
                iconSize: previewState.iconSize,
                scale: scale,
                incomingDropAppID: currentIncomingDropAppID,
                appearanceName: toName
            )
        }
    }

}

/// Host view placed directly behind `LaunchpadMetalView`.
///
/// On macOS 26+: each folder is rendered with genuine system `NSGlassEffectView`
/// as independent glass surfaces without a shared proximity-fusion container.
/// This guarantees:
/// 1. Folders never fuse/melt together into a single liquid blob when dragged near each other.
/// 2. Dragging/reordering is 100% artifact-free with zero ghosting.
@MainActor
final class FolderGlassHostView: NSView {
    var reusableSinglePlateID: String? = nil
    var scrollBlurHeader: CGFloat = 0
    var scrollBlurIntensity: CGFloat = 0
    var scrollBlurOffsetY: CGFloat = 0
    var usesWholePlateScrollBlur: Bool = false {
        didSet {
            guard usesWholePlateScrollBlur != oldValue else { return }
            refreshIndividualPlateBlur()
        }
    }
    var usesIndividualDepthBlur: Bool = false {
        didSet {
            guard usesIndividualDepthBlur != oldValue else { return }
            refreshIndividualPlateBlur()
        }
    }
    var usesNativeGlassBlur: Bool = false {
        didSet {
            guard usesNativeGlassBlur != oldValue else { return }
            if hasMotionComposite {
                endMotionComposite()
            }
            withoutImplicitAnimations {
                updateHierarchy()
                for item in itemsByID.values {
                    if usesNativeGlassBlur {
                        item.setWholePlateScrollBlur(header: 0, intensity: 0, offsetY: 0)
                        item.setScrollEdgeBlurRadius(0)
                        item.setDepthBlurRadius(0)
                    }
                    if item.usesNativeGlassBlur != usesNativeGlassBlur {
                        item.usesNativeGlassBlur = usesNativeGlassBlur
                    }
                }
                if usesNativeGlassBlur {
                    individualPlateBlurActive = false
                }
                if !usesNativeGlassBlur {
                    hostBlurFilter = nil
                    lastHostBlurRadius = -1
                    blurContainerView?.layer?.filters = nil
                    compactBounds = .zero
                    updateContainerFrames()
                    refreshIndividualPlateBlur()
                } else {
                    updateContainerFrames()
                    let hasVisiblePlate = hasVisiblePlateForHostBlur
                    let blurRadius = (hasVisiblePlate && currentTransitionProgress > 0)
                        ? 16.0 * min(max(currentTransitionProgress, 0), 1)
                        : 0.0
                    applyHostBlurRadius(blurRadius)
                }
            }
        }
    }

    private let motionGroupView = FlippedContainerView()
    private let motionExcludedTargetView = FlippedContainerView()
    private var blurContainerView: FlippedContainerView?
    private var glassContainerView: NSView?
    private var contentRootView: FlippedContainerView?
    private let hostView = FlippedContainerView()
    private var itemsByID: [String: FolderGlassPlateItemView] = [:]
    private struct MotionPlateState {
        let rect: CGRect
        let incomingDropAppID: String?
        let isIsolated: Bool
    }
    private var plateStateByID: [String: MotionPlateState] = [:]
    private var motionTargetID: String?
    private var motionTargetWasVisible = false
    private var motionTargetWasMigrated = false
    private var motionTargetVisibilityOverride: Bool?
    private var motionTargetSubviewIndex: Int?
    private var motionHostBounds: CGRect = .zero
    private(set) var hasMotionComposite = false
    private var glassViewport: CGRect?
    private var offscreenPlateIDs = Set<String>()
    private var currentRawSinkTransform: CATransform3D?
    private var currentTransitionProgress: CGFloat = 0
    private var compactBounds: CGRect = .zero
    // Folder depth texture and native glass share a padded source extent
    // while receding. Keep the native group pivot in the logical viewport.
    var depthOverscan: CGFloat = 0

    private static let hostFilterName = "hostGlassBlur"
    private static let motionGroupLayerName = "folderMotionGroup"
    private var hostBlurFilter: CIFilter?
    private var lastHostBlurRadius: CGFloat = -1
    private var individualPlateBlurActive = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layerUsesCoreImageFilters = true
        motionGroupView.wantsLayer = true
        motionGroupView.frame = bounds
        motionGroupView.layer?.name = Self.motionGroupLayerName
        motionGroupView.layer?.masksToBounds = false
        motionGroupView.layer?.isOpaque = false
        motionGroupView.layer?.backgroundColor = nil
        addSubview(motionGroupView)
        motionExcludedTargetView.wantsLayer = true
        motionExcludedTargetView.frame = bounds
        motionExcludedTargetView.layer?.masksToBounds = false
        motionExcludedTargetView.layer?.isOpaque = false
        motionExcludedTargetView.layer?.backgroundColor = nil
        addSubview(motionExcludedTargetView)

        let blurContainer = FlippedContainerView(frame: bounds)
        blurContainer.wantsLayer = true
        blurContainer.layerUsesCoreImageFilters = true
        blurContainer.layer?.masksToBounds = false
        hostView.wantsLayer = true
        hostView.layer?.masksToBounds = false
        hostView.frame = bounds
        blurContainer.addSubview(hostView)
        motionGroupView.addSubview(blurContainer)
        blurContainerView = blurContainer
    }

    convenience init() {
        self.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var hasVisiblePlateForHostBlur: Bool {
        itemsByID.contains { !$0.value.isHidden && !offscreenPlateIDs.contains($0.key) }
    }

    private func updateHierarchy() {
        if usesNativeGlassBlur {
            guard let blurContainer = blurContainerView else { return }
            if #available(macOS 26.0, *) {
                if glassContainerView == nil {
                    let container = FlippedGlassEffectContainerView(frame: blurContainer.bounds)
                    container.spacing = 0
                    container.wantsLayer = true
                    container.layer?.masksToBounds = false

                    let root = FlippedContainerView(frame: container.bounds)
                    root.wantsLayer = true
                    root.layer?.masksToBounds = false
                    container.contentView = root
                    hostView.removeFromSuperview()
                    root.addSubview(hostView)
                    blurContainer.addSubview(container)
                    self.glassContainerView = container
                    self.contentRootView = root
                }
            } else if glassContainerView != nil || hostView.superview !== blurContainer {
                hostView.removeFromSuperview()
                glassContainerView?.removeFromSuperview()
                glassContainerView = nil
                contentRootView = nil
                if hostView.superview !== blurContainer {
                    blurContainer.addSubview(hostView)
                }
            }
        } else if let blurContainer = blurContainerView {
            if glassContainerView != nil || hostView.superview !== blurContainer {
                hostView.removeFromSuperview()
                glassContainerView?.removeFromSuperview()
                glassContainerView = nil
                contentRootView = nil
                if hostView.superview !== blurContainer {
                    blurContainer.addSubview(hostView)
                }
            }
        }
    }

    private func computeCompactBounds(for plates: [FolderPlateModel], in totalBounds: CGRect) -> CGRect {
        guard totalBounds.width > 0, totalBounds.height > 0 else { return totalBounds }
        var unionRect = CGRect.null
        for plate in plates {
            guard plate.rect.width >= 1, plate.rect.height >= 1, plate.alpha > 0.005, !plate.isIsolated else {
                continue
            }
            unionRect = unionRect.union(plate.rect)
        }
        guard !unionRect.isNull, !unionRect.isEmpty else {
            return totalBounds
        }
        let padding: CGFloat = 48

        let expanded = CGRect(
            x: unionRect.minX - padding,
            y: unionRect.minY - padding,
            width: unionRect.width + padding * 2,
            height: unionRect.height + padding * 2
        )
        return expanded.intersection(totalBounds.insetBy(dx: 0, dy: -max(0, depthOverscan))).integral
    }

    private func updateSinkTransform() {
        let hostLayer = hostView.layer
        let resetsHost = hostLayer.map {
            !CATransform3DIsIdentity($0.sublayerTransform)
        } ?? false
        let nextTransform = currentRawSinkTransform.map {
            centeredTransform(for: $0, in: bounds)
        } ?? CATransform3DIdentity
        let updatesTransform = layer.map {
            !CATransform3DEqualToTransform($0.sublayerTransform, nextTransform)
        } ?? false
        guard resetsHost || updatesTransform else { return }
        withoutImplicitAnimations {
            if resetsHost {
                hostLayer?.sublayerTransform = CATransform3DIdentity
            }
            if updatesTransform {
                layer?.sublayerTransform = nextTransform
            }
        }
    }

    private func updateContainerFrames() {
        if motionGroupView.frame != bounds {
            motionGroupView.frame = bounds
        }
        if motionExcludedTargetView.frame != bounds {
            motionExcludedTargetView.frame = bounds
        }
        let effectiveCompact: CGRect
        if usesNativeGlassBlur, !compactBounds.isEmpty {
            effectiveCompact = compactBounds
        } else {
            effectiveCompact = bounds
        }
        if let blurContainer = blurContainerView {
            blurContainer.frame = effectiveCompact
            glassContainerView?.frame = blurContainer.bounds
            contentRootView?.frame = blurContainer.bounds
            hostView.frame = CGRect(
                x: -effectiveCompact.minX,
                y: -effectiveCompact.minY,
                width: bounds.width,
                height: bounds.height
            )
        } else {
            hostView.frame = bounds
        }
        updateSinkTransform()
    }

    private func centeredTransform(for transform: CATransform3D, in bounds: CGRect) -> CATransform3D {
        guard bounds.width > 0, bounds.height > 0 else { return transform }
        let midX = bounds.midX
        let midY = bounds.midY
        let toOrigin = CATransform3DMakeTranslation(-midX, -midY, 0)
        let fromOrigin = CATransform3DMakeTranslation(midX, midY, 0)
        return CATransform3DConcat(CATransform3DConcat(toOrigin, transform), fromOrigin)
    }

    override func layout() {
        super.layout()
        if hasMotionComposite, motionHostBounds.size != bounds.size {
            endMotionComposite()
        }
        withoutImplicitAnimations {
            updateContainerFrames()
        }
    }

    private func applyHostBlurRadius(_ radius: CGFloat) {
        let isZero = radius <= 0.001
        let normalizedRadius = isZero ? 0 : radius
        guard let targetLayer = blurContainerView?.layer else {
            lastHostBlurRadius = normalizedRadius
            return
        }
        let hasFilter = targetLayer.filters?.isEmpty == false
        let unchanged = (!isZero && hasFilter && abs(normalizedRadius - lastHostBlurRadius) < 0.02)
            || (isZero && lastHostBlurRadius == 0 && targetLayer.filters == nil)
        guard !unchanged else {
            lastHostBlurRadius = normalizedRadius
            return
        }
        withoutImplicitAnimations {
            if isZero {
                // Remove the filter instead of leaving a zero-radius Core Image
                // pass attached; the latter keeps the whole host soft after close.
                if targetLayer.filters != nil {
                    targetLayer.filters = nil
                }
                hostBlurFilter = nil
            } else if targetLayer.filters == nil || targetLayer.filters?.isEmpty == true {
                let filter = hostBlurFilter ?? CIFilter(name: "CIGaussianBlur")
                hostBlurFilter = filter
                filter?.name = Self.hostFilterName
                filter?.setValue(normalizedRadius, forKey: kCIInputRadiusKey)
                if let filter {
                    targetLayer.filters = [filter]
                }
            } else {
                targetLayer.setValue(
                    normalizedRadius,
                    forKeyPath: "filters.\(Self.hostFilterName).inputRadius"
                )
            }
        }
        lastHostBlurRadius = normalizedRadius
    }

    func prewarmPlate(id: String) {
        if itemsByID[id] == nil {
            let item = FolderGlassPlateItemView(frame: .zero)
            item.usesNativeGlassBlur = usesNativeGlassBlur
            item.isHidden = true
            hostView.addSubview(item)
            itemsByID[id] = item
        }
    }

    func previewImages(for id: String) -> [String: CGImage] {
        itemsByID[reusableSinglePlateID ?? id]?.previewImages() ?? itemsByID[id]?.previewImages() ?? [:]
    }

    func hasReadyPreviews(for id: String) -> Bool {
        itemsByID[reusableSinglePlateID ?? id]?.hasReadyPreviews ?? itemsByID[id]?.hasReadyPreviews ?? false
    }

    private func isRectOutsideGlassViewport(_ rect: CGRect) -> Bool {
        guard let glassViewport else { return false }
        return !rect.intersects(glassViewport)
    }

    @discardableResult
    private func syncGlassCulling(
        for id: String,
        rect: CGRect,
        item: FolderGlassPlateItemView
    ) -> (isOffscreen: Bool, changed: Bool) {
        let wasOffscreen = offscreenPlateIDs.contains(id)
        let isOffscreen = isRectOutsideGlassViewport(rect)
        guard wasOffscreen != isOffscreen else {
            return (isOffscreen, false)
        }
        if isOffscreen {
            offscreenPlateIDs.insert(id)
        } else {
            offscreenPlateIDs.remove(id)
        }
        item.setGlassCulled(isOffscreen)
        return (isOffscreen, true)
    }

    private func restorePlateBlurIfNeeded(_ item: FolderGlassPlateItemView) {
        guard !item.isHidden else { return }
        if usesNativeGlassBlur { return }
        applyPlateScrollBlur(
            to: item,
            edgeRadius: plateScrollEdgeBlurRadius(at: item.frame.midY)
        )
        item.setDepthBlurRadius(plateDepthBlurRadius())
    }

    func setGlassViewport(_ rect: CGRect?) {
        guard glassViewport != rect else { return }
        glassViewport = rect
        withoutImplicitAnimations {
            for (id, item) in itemsByID {
                let itemRect = plateStateByID[id]?.rect ?? item.frame
                let state = syncGlassCulling(for: id, rect: itemRect, item: item)
                if state.changed, !state.isOffscreen {
                    restorePlateBlurIfNeeded(item)
                    migrateMotionTargetIfNeeded()
                }
            }
            if usesNativeGlassBlur, currentTransitionProgress > 0 {
                let blurRadius = hasVisiblePlateForHostBlur
                    ? 16.0 * min(max(currentTransitionProgress, 0), 1)
                    : 0.0
                applyHostBlurRadius(blurRadius)
            }
        }
    }

    private func resolvedMotionItemID(for id: String) -> String {
        if itemsByID[id] != nil { return id }
        if let reusableSinglePlateID, itemsByID[reusableSinglePlateID] != nil {
            return reusableSinglePlateID
        }
        return id
    }

    private func motionVisibleItems(
        excluding excludedID: String? = nil
    ) -> [(String, FolderGlassPlateItemView)]? {
        var subviewIndexByView: [ObjectIdentifier: Int] = [:]
        subviewIndexByView.reserveCapacity(hostView.subviews.count)
        for (index, subview) in hostView.subviews.enumerated() {
            subviewIndexByView[ObjectIdentifier(subview)] = index
        }
        let visibleItems = itemsByID.compactMap { itemID, item -> (String, FolderGlassPlateItemView)? in
            guard itemID != excludedID,
                  !item.isHidden,
                  !offscreenPlateIDs.contains(itemID),
                  item.alphaValue > 0.005 else { return nil }
            return (itemID, item)
        }.sorted { lhs, rhs in
            let lhsIndex = subviewIndexByView[ObjectIdentifier(lhs.1)] ?? Int.max
            let rhsIndex = subviewIndexByView[ObjectIdentifier(rhs.1)] ?? Int.max
            return lhsIndex < rhsIndex
        }
        for (itemID, item) in visibleItems {
            guard let state = plateStateByID[itemID],
                  !state.isIsolated,
                  state.incomingDropAppID == nil,
                  item.hasIdentityMotionPresentation,
                  abs(item.frame.minX - state.rect.minX) < 0.5,
                  abs(item.frame.minY - state.rect.minY) < 0.5,
                  abs(item.frame.width - state.rect.width) < 0.5,
                  abs(item.frame.height - state.rect.height) < 0.5,
                  item.isReadyForMotionComposite else {
                return nil
            }
        }
        return visibleItems
    }

    /// Transforms the permanent group containing the live glass and previews.
    @discardableResult
    func beginMotionComposite(excluding id: String) -> Bool {
        if hasMotionComposite {
            endMotionComposite()
        }
        guard bounds.width >= 1, bounds.height >= 1, motionGroupView.layer != nil else {
            return false
        }

        let excludedID = resolvedMotionItemID(for: id)
        guard let visibleItems = motionVisibleItems() else { return false }
        let visibleTotal = visibleItems.count
        let backgroundItems = visibleItems.filter { $0.0 != excludedID }
        let hiddenExcludedTargetCount = itemsByID[excludedID] != nil
            && !visibleItems.contains(where: { $0.0 == excludedID }) ? 1 : 0
        guard backgroundItems.count >= 4
                || (backgroundItems.count >= 3
                    && visibleTotal + hiddenExcludedTargetCount >= 4) else {
            return false
        }

        guard let groupLayer = motionGroupView.layer else { return false }
        let targetItem = itemsByID[excludedID]
        let targetWasVisible = targetItem.map { !$0.isHidden } ?? false
        let targetShouldMigrate = targetWasVisible && !offscreenPlateIDs.contains(excludedID)
        motionTargetWasMigrated = false
        motionTargetSubviewIndex = nil
        withoutImplicitAnimations {
            updateContainerFrames()
            groupLayer.transform = CATransform3DIdentity
            groupLayer.opacity = 1
            motionGroupView.isHidden = false
            if let targetItem, targetShouldMigrate {
                motionTargetSubviewIndex = hostView.subviews.firstIndex(of: targetItem)
                let targetFrame = motionExcludedTargetView.convert(
                    targetItem.bounds,
                    from: targetItem
                )
                targetItem.removeFromSuperview()
                motionExcludedTargetView.addSubview(targetItem)
                targetItem.frame = targetFrame
                motionTargetWasMigrated = true
            }
        }
        motionTargetID = targetItem == nil ? nil : excludedID
        motionTargetWasVisible = targetWasVisible
        motionTargetVisibilityOverride = nil
        motionHostBounds = bounds
        hasMotionComposite = true
        return true
    }

    func endMotionComposite() {
        guard hasMotionComposite else { return }
        withoutImplicitAnimations {
            if let groupLayer = motionGroupView.layer {
                groupLayer.transform = CATransform3DIdentity
                groupLayer.opacity = 1
            }
            motionGroupView.isHidden = false
            if motionTargetWasMigrated,
               let targetID = motionTargetID,
               let targetItem = itemsByID[targetID] {
                let restoredFrame = hostView.convert(targetItem.bounds, from: targetItem)
                targetItem.removeFromSuperview()
                let insertionIndex = min(
                    max(0, motionTargetSubviewIndex ?? hostView.subviews.count),
                    hostView.subviews.count
                )
                if insertionIndex < hostView.subviews.count {
                    hostView.addSubview(
                        targetItem,
                        positioned: .below,
                        relativeTo: hostView.subviews[insertionIndex]
                    )
                } else {
                    hostView.addSubview(targetItem)
                }
                targetItem.frame = restoredFrame
                if motionTargetVisibilityOverride == nil {
                    applyVisibility(!motionTargetWasVisible, to: targetItem, id: targetID)
                }
            }
        }
        motionTargetID = nil
        motionTargetWasVisible = false
        motionTargetWasMigrated = false
        motionTargetVisibilityOverride = nil
        motionTargetSubviewIndex = nil
        motionHostBounds = .zero
        hasMotionComposite = false
    }

    /// Updates the permanent group without adding filters or implicit animations.
    func updateMotionComposite(scale: CGFloat, opacity: Float) {
        guard hasMotionComposite, let groupLayer = motionGroupView.layer else { return }
        let nextOpacity = opacity.isFinite ? min(1, max(0, opacity)) : nil
        if motionGroupView.isHidden, nextOpacity == 0 {
            return
        }
        let nextScale = (scale.isFinite && scale > 0) ? scale : nil
        let scaleChanged = nextScale.map {
            abs(groupLayer.transform.m11 - $0) > 0.0001
                || abs(groupLayer.transform.m22 - $0) > 0.0001
        } ?? false
        let opacityChanged = nextOpacity.map { abs(groupLayer.opacity - $0) > 0.0001 } ?? false
        let shouldHide = nextOpacity.map { $0 <= 0 } ?? motionGroupView.isHidden
        let visibilityChanged = shouldHide != motionGroupView.isHidden
        guard scaleChanged || opacityChanged || visibilityChanged else { return }
        withoutImplicitAnimations {
            if let nextScale, scaleChanged {
                groupLayer.transform = centeredTransform(
                    for: CATransform3DMakeScale(nextScale, nextScale, 1),
                    in: motionGroupView.bounds
                )
            }
            if let nextOpacity {
                if nextOpacity <= 0 {
                    if groupLayer.opacity != 0 {
                        groupLayer.opacity = 0
                    }
                    if !motionGroupView.isHidden {
                        motionGroupView.isHidden = true
                    }
                } else {
                    if motionGroupView.isHidden {
                        motionGroupView.isHidden = false
                    }
                    if opacityChanged {
                        groupLayer.opacity = nextOpacity
                    }
                }
            }
        }
    }

    private func plateScrollEdgeBlurRadius(at y: CGFloat) -> CGFloat {
        guard !usesNativeGlassBlur else { return 0 }
        let edge = ScrollEdgeBlur.radius(at: y - scrollBlurOffsetY, header: scrollBlurHeader, intensity: scrollBlurIntensity)
        let p = usesIndividualDepthBlur ? min(max(currentTransitionProgress, 0), 1) : 0
        return edge * (1 - p)
    }

    private func plateDepthBlurRadius() -> CGFloat {
        guard !usesNativeGlassBlur, usesIndividualDepthBlur else { return 0 }
        let p = min(max(currentTransitionProgress, 0), 1)
        return ScrollEdgeBlur.maximumRadius * p
    }

    private func applyPlateScrollBlur(to item: FolderGlassPlateItemView, edgeRadius: CGFloat) {
        if usesWholePlateScrollBlur && !usesNativeGlassBlur {
            item.setScrollEdgeBlurRadius(0)
            item.setWholePlateScrollBlur(
                header: scrollBlurHeader,
                intensity: scrollBlurIntensity,
                offsetY: scrollBlurOffsetY
            )
        } else {
            item.setWholePlateScrollBlur(header: 0, intensity: 0, offsetY: 0)
            item.setScrollEdgeBlurRadius(edgeRadius)
        }
    }

    private func refreshIndividualPlateBlur() {
        let depthRadius = plateDepthBlurRadius()
        let scrollActive = !usesNativeGlassBlur && scrollBlurHeader > 0 && scrollBlurIntensity > 0
        let anyActive = depthRadius > 0 || scrollActive
        if !anyActive && !individualPlateBlurActive {
            return
        }
        withoutImplicitAnimations {
            if anyActive {
                for (id, item) in itemsByID where !offscreenPlateIDs.contains(id) && !item.isHidden {
                    applyPlateScrollBlur(
                        to: item,
                        edgeRadius: plateScrollEdgeBlurRadius(at: item.frame.midY)
                    )
                    item.setDepthBlurRadius(depthRadius)
                }
            } else {
                for (id, item) in itemsByID where !offscreenPlateIDs.contains(id) && !item.isHidden {
                    applyPlateScrollBlur(to: item, edgeRadius: 0)
                    item.setDepthBlurRadius(0)
                }
            }
        }
        individualPlateBlurActive = anyActive
    }

    func updateScrollEdgeBlur(header: CGFloat, intensity: CGFloat, offsetY: CGFloat = 0) {
        guard abs(header - scrollBlurHeader) > 0.001 || abs(intensity - scrollBlurIntensity) > 0.001
            || abs(offsetY - scrollBlurOffsetY) > 0.001 else { return }
        scrollBlurHeader = header
        scrollBlurIntensity = intensity
        scrollBlurOffsetY = offsetY
        refreshIndividualPlateBlur()
    }

    @discardableResult
    func update(
        plates: [FolderPlateModel],
        removeUnused: Bool = true,
        seedImagesByID: [String: [String: CGImage]]? = nil,
        tracksPreviewOwnership: Bool = false
    ) -> Set<String> {
        if hasMotionComposite {
            endMotionComposite()
        }
        var ownedPreviewIDs = Set<String>()
        withoutImplicitAnimations {
            if usesNativeGlassBlur {
                let newCompact = computeCompactBounds(for: plates, in: bounds)
                if newCompact != compactBounds {
                    compactBounds = newCompact
                    updateContainerFrames()
                }
            }

            let customIconGlobalRevision = CustomIconStore.shared.globalRevision
            let imageCacheVersion = AppIconImageProvider.shared.cacheVersion
            let depthBlurRadius = plateDepthBlurRadius()
            let scrollBlurActive = !usesNativeGlassBlur && scrollBlurHeader > 0 && scrollBlurIntensity > 0
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let appearanceName = effectiveAppearance.name.rawValue
            if depthBlurRadius > 0 || scrollBlurActive {
                individualPlateBlurActive = true
            }
            var activeIDs = Set<String>()
            for plate in plates {
                guard plate.rect.width >= 1, plate.rect.height >= 1, plate.alpha > 0.005 else {
                    continue
                }
                let plateID = reusableSinglePlateID ?? plate.id
                activeIDs.insert(plateID)
                let cornerRadius = plate.customCornerRadius ?? (plate.rect.width * 0.225)
                plateStateByID[plateID] = MotionPlateState(
                    rect: plate.rect,
                    incomingDropAppID: plate.incomingDropAppID,
                    isIsolated: plate.isIsolated
                )
                let item: FolderGlassPlateItemView
                if let existing = itemsByID[plateID] {
                    item = existing
                } else {
                    item = FolderGlassPlateItemView(frame: plate.rect)
                    hostView.addSubview(item)
                    itemsByID[plateID] = item
                }
                let isOffscreen = syncGlassCulling(
                    for: plateID,
                    rect: plate.rect,
                    item: item
                ).isOffscreen
                if item.usesNativeGlassBlur != usesNativeGlassBlur {
                    item.usesNativeGlassBlur = usesNativeGlassBlur
                }

                // If an item is being actively dragged, bring it to the front so it floats above stationary folders
                if plate.isIsolated && item.superview === hostView && hostView.subviews.last !== item {
                    hostView.addSubview(item)
                }

                let seedImages = seedImagesByID?[plateID] ?? seedImagesByID?[plate.id]
                if tracksPreviewOwnership { item.preparePreviewFrame() }
                let reusedExistingPresentation = plate.reusesExistingPresentation
                    && !tracksPreviewOwnership
                    && seedImages?.isEmpty != false
                    && item.applyReusablePresentation(
                       rect: plate.rect,
                       cornerRadius: cornerRadius,
                       alpha: plate.alpha,
                       members: plate.members,
                       previewVisible: plate.previewVisible,
                       iconSize: plate.iconSize,
                       incomingDropAppID: plate.incomingDropAppID,
                       customIconGlobalRevision: customIconGlobalRevision,
                       imageCacheVersion: imageCacheVersion,
                       backingScale: backingScale,
                       appearanceName: appearanceName
                   )
                if !reusedExistingPresentation {
                    item.update(
                        rect: plate.rect,
                        cornerRadius: cornerRadius,
                        alpha: plate.alpha,
                        members: plate.members,
                        previewVisible: plate.previewVisible,
                        iconSize: plate.iconSize,
                        incomingDropAppID: plate.incomingDropAppID,
                        seedImages: seedImages,
                        customIconGlobalRevision: customIconGlobalRevision,
                        imageCacheVersion: imageCacheVersion,
                        backingScale: backingScale,
                        appearanceName: appearanceName
                    )
                }
                if !isOffscreen {
                    applyPlateScrollBlur(
                        to: item,
                        edgeRadius: plateScrollEdgeBlurRadius(at: plate.rect.midY)
                    )
                    item.setDepthBlurRadius(depthBlurRadius)
                }
                if tracksPreviewOwnership {
                    ownedPreviewIDs.formUnion(item.resolvePreviewFrame())
                }
                if item.isHidden { item.isHidden = false }
            }

            if removeUnused {
                for (id, item) in itemsByID where !activeIDs.contains(id) && !item.isHidden {
                    item.setWholePlateScrollBlur(header: 0, intensity: 0, offsetY: 0)
                    item.isHidden = true
                }
                plateStateByID = plateStateByID.filter { activeIDs.contains($0.key) }
            }
        }
        return ownedPreviewIDs
    }

    private func applyVisibility(
        _ isHidden: Bool,
        to item: FolderGlassPlateItemView,
        id: String
    ) {
        if isHidden {
            item.setWholePlateScrollBlur(header: 0, intensity: 0, offsetY: 0)
        } else {
            if item.usesNativeGlassBlur != usesNativeGlassBlur {
                item.usesNativeGlassBlur = usesNativeGlassBlur
            }
            if !offscreenPlateIDs.contains(id) {
                applyPlateScrollBlur(
                    to: item,
                    edgeRadius: plateScrollEdgeBlurRadius(at: item.frame.midY)
                )
                item.setDepthBlurRadius(plateDepthBlurRadius())
            }
        }
        if item.isHidden != isHidden { item.isHidden = isHidden }
    }

    private func migrateMotionTargetIfNeeded() {
        guard hasMotionComposite,
              !motionTargetWasMigrated,
              let targetID = motionTargetID,
              let targetItem = itemsByID[targetID],
              !targetItem.isHidden,
              !offscreenPlateIDs.contains(targetID),
              targetItem.superview === hostView else {
            return
        }
        motionTargetSubviewIndex = hostView.subviews.firstIndex(of: targetItem)
        let targetFrame = motionExcludedTargetView.convert(
            targetItem.bounds,
            from: targetItem
        )
        targetItem.removeFromSuperview()
        motionExcludedTargetView.addSubview(targetItem)
        targetItem.frame = targetFrame
        motionTargetWasMigrated = true
    }

    func setPlateHidden(_ isHidden: Bool, for id: String) {
        guard let item = itemsByID[id] else { return }
        let resolvedID = resolvedMotionItemID(for: id)
        if hasMotionComposite, motionTargetID == resolvedID {
            motionTargetVisibilityOverride = isHidden
        }
        withoutImplicitAnimations {
            applyVisibility(isHidden, to: item, id: id)
            if hasMotionComposite, motionTargetID == resolvedID, !isHidden {
                migrateMotionTargetIfNeeded()
            }
        }
    }

    func setAllPlatesHidden(_ isHidden: Bool) {
        if hasMotionComposite {
            endMotionComposite()
        }
        withoutImplicitAnimations {
            for (id, item) in itemsByID {
                applyVisibility(isHidden, to: item, id: id)
            }
        }
    }

    /// Applies the shared depth backdrop sink transform (scale and translateY) and drives native host blur.
    func applySinkTransform(_ transform: CATransform3D, progress: CGFloat) {
        currentRawSinkTransform = transform
        currentTransitionProgress = progress
        updateSinkTransform()
        if usesIndividualDepthBlur { refreshIndividualPlateBlur() }
        if usesNativeGlassBlur {
            let blurRadius = hasVisiblePlateForHostBlur
                ? 16.0 * min(max(progress, 0), 1)
                : 0.0
            applyHostBlurRadius(blurRadius)
        }
    }

    /// Resets the sink transform to identity and clears native host blur.
    func resetSinkTransform() {
        depthOverscan = 0
        currentRawSinkTransform = nil
        currentTransitionProgress = 0
        updateSinkTransform()
        // Always refresh: depth blur must not survive a close even if the
        // mode flag was already cleared before this reset.
        refreshIndividualPlateBlur()
        if usesNativeGlassBlur {
            applyHostBlurRadius(0.0)
        }
    }

    func removeAllPlates() {
        if hasMotionComposite {
            endMotionComposite()
        }
        withoutImplicitAnimations {
            for (_, item) in itemsByID {
                item.resetCachedState()
                item.removeFromSuperview()
            }
            itemsByID.removeAll()
            plateStateByID.removeAll(keepingCapacity: false)
            offscreenPlateIDs.removeAll(keepingCapacity: false)
            currentRawSinkTransform = nil
            currentTransitionProgress = 0
            compactBounds = .zero
            individualPlateBlurActive = false
            updateSinkTransform()
            if usesNativeGlassBlur {
                applyHostBlurRadius(0.0)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if hasMotionComposite {
            endMotionComposite()
        }
        AppIconImageProvider.shared.setAppearance(effectiveAppearance)
        for item in itemsByID.values {
            item.viewDidChangeEffectiveAppearance()
        }
    }

    func updateAppearanceCrossfade(
        progress: CGFloat,
        fromAppearance: NSAppearance,
        toAppearance: NSAppearance
    ) {
        if hasMotionComposite {
            endMotionComposite()
        }
        for item in itemsByID.values {
            item.updateAppearanceCrossfade(
                progress: progress,
                fromAppearance: fromAppearance,
                toAppearance: toAppearance
            )
        }
    }

    func commitAppearanceCrossfade(toAppearance: NSAppearance) {
        if hasMotionComposite {
            endMotionComposite()
        }
        for item in itemsByID.values {
            item.commitAppearanceCrossfade(toAppearance: toAppearance)
        }
    }

    func clearCache() {
        if hasMotionComposite {
            endMotionComposite()
        }
        AppIconImageProvider.shared.clear()
        FolderPreviewCompositeCache.shared.clear()
        for item in itemsByID.values {
            item.resetCachedState()
        }
    }
}
