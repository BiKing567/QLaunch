import AppKit
import CoreGraphics
import ImageIO
import Metal
import QLaunchpadCore

internal enum IconPixelHelpers {
    static let displayP3: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    static let linearDisplayP3: CGColorSpace =
        CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? displayP3

    static let sRGB: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Rasterize into linear extended Display P3 float16. Caller owns the returned context buffer.
    static func makeLinearFloat16Context(
        width: Int,
        height: Int
    ) -> (context: CGContext, data: UnsafeMutableRawPointer, bytesPerRow: Int)? {
        let bytesPerComponent = MemoryLayout<Float16>.size
        let bytesPerRow = width * 4 * bytesPerComponent
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 16,
            bytesPerRow: bytesPerRow,
            space: linearDisplayP3,
            bitmapInfo: bitmapInfo
        ), let data = context.data else {
            return nil
        }
        return (context, data, bytesPerRow)
    }

    /// Display P3 uses the sRGB OETF. Encode premultiplied linear RGB; leave alpha linear.
    static func linearToSRGB8(_ linear: Float) -> UInt8 {
        let x = min(max(linear, 0), 1)
        let encoded: Float
        if x <= 0.0031308 {
            encoded = x * 12.92
        } else {
            encoded = 1.055 * pow(x, 1.0 / 2.4) - 0.055
        }
        return UInt8(encoded * 255.0 + 0.5)
    }
}

internal struct AppearanceGenerationState {
    private(set) var currentAppearanceName: String
    private(set) var currentAppearance: NSAppearance
    private(set) var targetAppearance: NSAppearance?
    private(set) var generation: UInt64 = 0

    init(appearance: NSAppearance = NSApp.effectiveAppearance) {
        self.currentAppearanceName = appearance.name.rawValue
        self.currentAppearance = appearance
    }

    var activeBakeAppearance: NSAppearance {
        targetAppearance ?? currentAppearance
    }

    @discardableResult
    mutating func setImmediate(_ appearance: NSAppearance) -> Bool {
        let name = appearance.name.rawValue
        guard name != currentAppearanceName else { return false }
        currentAppearanceName = name
        currentAppearance = appearance
        targetAppearance = nil
        generation &+= 1
        return true
    }

    mutating func setTarget(_ appearance: NSAppearance, generation: UInt64) {
        targetAppearance = appearance
        self.generation = generation
    }

    mutating func commit(_ appearance: NSAppearance) {
        currentAppearanceName = appearance.name.rawValue
        currentAppearance = appearance
        targetAppearance = nil
    }
}

/// One slice inside a chunked `MTLTexture` 2D array so multiple icons share
/// one fragment binding and draw in a single instanced Metal call.
struct IconTextureSlice: @unchecked Sendable {
    fileprivate let allocation: TextureSlicePool<IconChunkDescriptor, MTLTexture>.Allocation

    var texture: MTLTexture { allocation.backing }
    var slice: UInt32 { allocation.slice }
}

private struct IconChunkDescriptor: Equatable {
    let pixelSize: Int
    let pixelFormat: MTLPixelFormat
}

/// One linear Display P3 texture slice per app.
///
/// - **Quality:** `RGBA16Float`, normally 4× raster.
/// - **Performance:** same linear bake, packed as `RGBA8Unorm_srgb`, normally 2× raster.
/// - **Low memory:** same 2× sRGB8 bake as performance (residency is page-windowed).
/// - **64pt layouts:** fixed 128px textures in every quality mode.
///
/// 8-bit modes store `sRGB(premul)` in `RGBA8Unorm_srgb` so sampling returns
/// linear light (no dark posterization). The shader then converts to
/// `sRGB(C)*a` before presenting into a non-sRGB Display P3 drawable —
/// an sRGB framebuffer would encode `sRGB(C*a)` and harden icon AA.
final class IconTextureStore: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let appID: String
        /// The same stable app ID may resolve to another installed bundle after
        /// a rescan. Never serve the previous bundle's pixels for the new path.
        let sourcePath: String
        let pixelSize: Int
        /// Avoid reusing a texture when quality/format flips at the same size.
        let quality: String
        let appearanceName: String
        let iconRevision: UInt64
    }

    private enum RasterizedPixels {
        case float16(context: CGContext, data: UnsafeMutableRawPointer, bytesPerRow: Int)
        case unorm8(bytes: [UInt8], bytesPerRow: Int)

        var pixelFormat: MTLPixelFormat {
            switch self {
            case .float16: .rgba16Float
            case .unorm8: .rgba8Unorm_srgb
            }
        }
    }

    private let device: MTLDevice
    private let customIconStore: CustomIconStore
    private let cacheLock = NSCondition()
    private var slicePool = TextureSlicePool<IconChunkDescriptor, MTLTexture>()
    private var cache: [CacheKey: IconTextureSlice] = [:]
    /// O(1) fallback index keyed by appID for appearance transitions when the
    /// exact target-appearance texture has not finished baking yet.
    private var fallbackByAppID: [String: (key: CacheKey, entry: IconTextureSlice)] = [:]
    /// In-flight background bakes use the same complete identity as the cache.
    private var inflightBakes = Set<CacheKey>()
    /// When non-nil, only these app IDs may be baked or retained (page window).
    private var allowedAppIDs: Set<String>?
    private let bakeNotifyQueue = DispatchQueue(label: "com.biking567.qlaunch.icon-bake.notify")
    private var bakeNotifyScheduled = false

    private var pixelSize = GridLayoutPreset.current.iconPixelSize(
        for: IconRenderQuality.current
    )
    private var cachedQualityRaw = IconRenderQuality.current.rawValue
    private var appearanceState = AppearanceGenerationState()
    private var knownApps: [String: AppInfo] = [:]
    private var isHiddenForPurgeability = false
    private var chunksMarkedVolatile = false
    private var purgeGeneration: UInt64 = 0
    private var contentRevisionCounter: UInt64 = 0

    init(device: MTLDevice, customIconStore: CustomIconStore = .shared) {
        self.device = device
        self.customIconStore = customIconStore
    }

    /// Switch texture resolution when the grid preset or render quality changes.
    func configure(for preset: GridLayoutPreset) {
        let quality = IconRenderQuality.current
        let requestedPixelSize = preset.iconPixelSize(for: quality)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard pixelSize != requestedPixelSize || cachedQualityRaw != quality.rawValue else {
            return
        }
        applyPixelSizeAndClearLocked(requestedPixelSize, quality: quality)
    }

    /// Drop all cached textures and sync pixel size to the active quality/layout.
    func resetForRenderQualityChange() {
        let quality = IconRenderQuality.current
        let requestedPixelSize = GridLayoutPreset.current.iconPixelSize(for: quality)
        cacheLock.lock()
        applyPixelSizeAndClearLocked(requestedPixelSize, quality: quality)
        cacheLock.unlock()
    }

    private static func chunkCapacity(for quality: IconRenderQuality) -> Int {
        switch quality {
        case .quality: 8
        case .performance, .lowMemory: 64
        }
    }

    private func allocateSliceLocked(
        pixelFormat: MTLPixelFormat,
        pixelSize: Int,
        capacity: Int
    ) -> IconTextureSlice? {
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        let descriptor = IconChunkDescriptor(pixelSize: pixelSize, pixelFormat: pixelFormat)
        let allocation = slicePool.allocate(descriptor: descriptor, capacity: capacity) {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: pixelSize,
                height: pixelSize,
                mipmapped: false
            )
            desc.textureType = .type2DArray
            desc.arrayLength = capacity
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            return device.makeTexture(descriptor: desc)
        }
        return allocation.map(IconTextureSlice.init(allocation:))
    }

    private func releaseSliceLocked(_ entry: IconTextureSlice) {
        slicePool.release(entry.allocation)
    }

    private func removeCachedValueLocked(forKey key: CacheKey) {
        if let removed = cache.removeValue(forKey: key) {
            releaseSliceLocked(removed)
        }
    }

    private func applyPixelSizeAndClearLocked(_ requestedPixelSize: Int, quality: IconRenderQuality) {
        let contentChanged = pixelSize != requestedPixelSize
            || cachedQualityRaw != quality.rawValue
            || !cache.isEmpty
            || !fallbackByAppID.isEmpty
        pixelSize = requestedPixelSize
        cachedQualityRaw = quality.rawValue
        cache.removeAll(keepingCapacity: true)
        slicePool.removeAll()
        chunksMarkedVolatile = false
        fallbackByAppID.removeAll(keepingCapacity: true)
        inflightBakes.removeAll(keepingCapacity: true)
        if contentChanged {
            contentRevisionCounter &+= 1
        }
        cacheLock.broadcast()
    }

    func setHiddenForPurgeability(_ hidden: Bool) {
        cacheLock.lock()
        isHiddenForPurgeability = hidden
        purgeGeneration &+= 1
        if !hidden {
            _ = restoreNonVolatileChunksLocked()
            cacheLock.unlock()
            return
        }
        let gen = purgeGeneration
        cacheLock.unlock()

        AppIconSource.rasterQueue.async { [weak self] in
            guard let self else { return }
            self.cacheLock.lock()
            defer { self.cacheLock.unlock() }
            guard self.isHiddenForPurgeability,
                  self.purgeGeneration == gen,
                  self.inflightBakes.isEmpty else {
                return
            }
            self.chunksMarkedVolatile = true
            self.slicePool.forEachBacking { _, texture in
                _ = texture.setPurgeableState(.volatile)
            }
        }
    }

    @discardableResult
    func restoreNonVolatileChunks() -> Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        isHiddenForPurgeability = false
        purgeGeneration &+= 1
        return restoreNonVolatileChunksLocked()
    }

    @discardableResult
    private func restoreNonVolatileChunksLocked() -> Bool {
        guard chunksMarkedVolatile else { return false }
        chunksMarkedVolatile = false
        var purgedChunkIDs = Set<UInt64>()
        slicePool.forEachBacking { chunkID, texture in
            if texture.setPurgeableState(.nonVolatile) == .empty {
                purgedChunkIDs.insert(chunkID)
            }
        }
        guard !purgedChunkIDs.isEmpty else { return false }
        let removedKeys = cache.compactMap { key, entry in
            purgedChunkIDs.contains(entry.allocation.chunkID) ? key : nil
        }
        for key in removedKeys {
            cache.removeValue(forKey: key)
        }
        slicePool.removeChunks(withIDs: purgedChunkIDs)
        rebuildFallbackIndexLocked()
        if !removedKeys.isEmpty {
            contentRevisionCounter &+= 1
        }
        return true
    }

    /// Update appearance immediately without crossfade (used when window is hidden or for initial setup).
    func setAppearance(_ appearance: NSAppearance) {
        cacheLock.lock()
        guard appearanceState.setImmediate(appearance) else {
            cacheLock.unlock()
            return
        }
        inflightBakes.removeAll(keepingCapacity: true)
        contentRevisionCounter &+= 1
        cacheLock.broadcast()
        cacheLock.unlock()
    }

    /// Prepare a target appearance for crossfade. Keeps existing textures intact for fallback.
    func setTargetAppearance(_ appearance: NSAppearance, generation: UInt64) {
        cacheLock.lock()
        appearanceState.setTarget(appearance, generation: generation)
        inflightBakes.removeAll(keepingCapacity: true)
        cacheLock.broadcast()
        cacheLock.unlock()
    }

    /// Commit the appearance change when crossfade completes. Prunes old appearance textures only for apps with ready textures.
    func commitAppearanceChange(_ appearance: NSAppearance) {
        let name = appearance.name.rawValue
        cacheLock.lock()
        let previousAppearanceName = appearanceState.currentAppearanceName
        appearanceState.commit(appearance)

        var readyAppIDs = Set<String>()
        for key in cache.keys where key.appearanceName == name {
            readyAppIDs.insert(key.appID)
        }
        let staleKeys = cache.keys.filter { key in
            key.appearanceName != name && readyAppIDs.contains(key.appID)
        }
        for key in staleKeys {
            removeCachedValueLocked(forKey: key)
        }
        rebuildFallbackIndexLocked()
        inflightBakes = inflightBakes.filter { $0.appearanceName == name }
        if previousAppearanceName != name || !staleKeys.isEmpty {
            contentRevisionCounter &+= 1
        }
        cacheLock.broadcast()
        cacheLock.unlock()
    }

    func clear() {
        cacheLock.lock()
        let contentChanged = !cache.isEmpty || !fallbackByAppID.isEmpty
        cache.removeAll(keepingCapacity: true)
        slicePool.removeAll()
        fallbackByAppID.removeAll(keepingCapacity: true)
        inflightBakes.removeAll(keepingCapacity: true)
        allowedAppIDs = nil
        if contentChanged {
            contentRevisionCounter &+= 1
        }
        cacheLock.broadcast()
        cacheLock.unlock()
    }

    func rebuild(with apps: [AppInfo]) {
        let sourcePaths = Dictionary(uniqueKeysWithValues: apps.map {
            ($0.id, $0.resourceSourcePath)
        })
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for a in apps {
            knownApps[a.id] = a
        }
        let staleKeys = cache.keys.filter { sourcePaths[$0.appID] != $0.sourcePath }
        for key in staleKeys {
            removeCachedValueLocked(forKey: key)
        }
        if !staleKeys.isEmpty {
            rebuildFallbackIndexLocked()
            contentRevisionCounter &+= 1
        }
    }

    /// Restrict which apps may be baked/kept. Pass `nil` only for unrestricted tools.
    func setAllowedAppIDs(_ ids: Set<String>?) {
        cacheLock.lock()
        allowedAppIDs = ids
        cacheLock.unlock()
    }

    /// Expand the bake allow-list without dropping already-cached textures.
    func expandAllowedAppIDs(_ ids: Set<String>) {
        cacheLock.lock()
        if let existing = allowedAppIDs {
            allowedAppIDs = existing.union(ids)
        } else {
            allowedAppIDs = ids
        }
        cacheLock.unlock()
    }

    /// Drop GPU textures whose app IDs are outside the active page window.
    func retainOnly(appIDs: Set<String>) {
        cacheLock.lock()
        allowedAppIDs = appIDs
        let staleKeys = cache.keys.filter { !appIDs.contains($0.appID) }
        for key in staleKeys {
            removeCachedValueLocked(forKey: key)
            fallbackByAppID.removeValue(forKey: key.appID)
        }
        // Drop stale in-flight work for apps that left the window.
        inflightBakes = inflightBakes.filter { appIDs.contains($0.appID) }
        if !staleKeys.isEmpty {
            contentRevisionCounter &+= 1
        }
        cacheLock.broadcast()
        cacheLock.unlock()
    }

    var cachedTextureCount: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache.count
    }

    var contentRevision: UInt64 {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        return contentRevisionCounter
    }

    /// Cache-only lookup for the Metal draw loop. Resource prewarming owns all
    /// production so rendering never starts a second CoreGraphics worker.
    func cachedTexture(
        for app: AppInfo,
        appearanceName: String? = nil,
        allowFallback: Bool = true,
        quality overrideQuality: IconRenderQuality? = nil,
        pixelSize overridePixelSize: Int? = nil,
        iconRevision overrideRevision: UInt64? = nil
    ) -> IconTextureSlice? {
        let quality = overrideQuality ?? IconRenderQuality.current
        let requestedPixelSize = overridePixelSize ?? GridLayoutPreset.current.iconPixelSize(for: quality)
        let revision = overrideRevision ?? customIconStore.iconRevision(for: app)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        guard pixelSize == requestedPixelSize, cachedQualityRaw == quality.rawValue else {
            return nil
        }
        let name = appearanceName ?? appearanceState.currentAppearanceName
        let key = makeCacheKey(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality.rawValue,
            appearanceName: name,
            iconRevision: revision
        )
        if let exact = cache[key] {
            return exact
        }
        guard allowFallback else { return nil }
        if let fb = fallbackByAppID[app.id],
           fb.key.sourcePath == app.resourceSourcePath,
           fb.key.iconRevision == revision,
           fb.key.pixelSize == requestedPixelSize,
           fb.key.quality == quality.rawValue {
            return fb.entry
        }
        return nil
    }

    func hasCachedTexture(for app: AppInfo, appearanceName: String) -> Bool {
        cachedTexture(for: app, appearanceName: appearanceName, allowFallback: false) != nil
    }

    func app(forID id: String) -> AppInfo? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return knownApps[id]
    }

    func prepareAsync(app: AppInfo, appearance: NSAppearance, generation: UInt64) {
        cacheLock.lock()
        knownApps[app.id] = app
        cacheLock.unlock()
        let quality = IconRenderQuality.current
        let requestedPixelSize = GridLayoutPreset.current.iconPixelSize(for: quality)
        enqueueBake(
            app: app,
            pixelSize: requestedPixelSize,
            quality: quality,
            appearance: appearance,
            generation: generation
        )
    }

    /// Asynchronously rebake a customized or reset app icon on the serial bake
    /// queue so the main thread never blocks, then evict stale revisions.
    func refreshCustomIcon(for app: AppInfo, forceBake: Bool = false) {
        let quality = IconRenderQuality.current
        let requestedPixelSize = GridLayoutPreset.current.iconPixelSize(for: quality)
        let revision = customIconStore.iconRevision(for: app)
        cacheLock.lock()
        knownApps[app.id] = app
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        if pixelSize != requestedPixelSize || cachedQualityRaw != quality.rawValue {
            applyPixelSizeAndClearLocked(requestedPixelSize, quality: quality)
        }
        if forceBake, var allowed = allowedAppIDs {
            allowed.insert(app.id)
            allowedAppIDs = allowed
        }
        let bakeApp = appearanceState.activeBakeAppearance
        let bakeGen = appearanceState.generation
        let key = makeCacheKey(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality.rawValue,
            appearanceName: bakeApp.name.rawValue,
            iconRevision: revision
        )
        let allowed = allowedAppIDs?.contains(app.id) ?? true
        if (!forceBake && !allowed) || cache[key] != nil || !inflightBakes.insert(key).inserted {
            cacheLock.unlock()
            invalidate(for: app.id, keepingRevision: revision)
            scheduleBakeNotification()
            return
        }
        cacheLock.unlock()

        dispatchSerialBake(
            app: app,
            key: key,
            pixelSize: requestedPixelSize,
            quality: quality,
            appearance: bakeApp,
            generation: bakeGen,
            invalidateStaleRevisions: true
        )
    }

    /// - Parameter allowCreate: When `false`, never rasterize on the caller
    ///   thread (used by the Metal draw loop). A background bake is enqueued
    ///   instead so scrolling stays smooth.
    /// Bake if missing. If another worker already owns this icon, wait on the
    /// condition variable instead of busy-sleeping.
    func ensureTexture(for app: AppInfo) -> IconTextureSlice? {
        let quality = IconRenderQuality.current
        let requestedPixelSize = GridLayoutPreset.current.iconPixelSize(for: quality)
        let revision = customIconStore.iconRevision(for: app)
        let deadline = Date().addingTimeInterval(3.0)

        cacheLock.lock()
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        knownApps[app.id] = app
        let key = makeCacheKey(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality.rawValue,
            appearanceName: appearanceState.currentAppearanceName,
            iconRevision: revision
        )
        while true {
            if pixelSize == requestedPixelSize,
               cachedQualityRaw == quality.rawValue,
               let existing = cache[key] {
                cacheLock.unlock()
                return existing
            }
            if Task.isCancelled {
                cacheLock.unlock()
                return nil
            }
            guard inflightBakes.contains(key) else {
                cacheLock.unlock()
                return texture(for: app, allowCreate: true)
            }
            if !cacheLock.wait(until: deadline) {
                cacheLock.unlock()
                return cachedTexture(
                    for: app,
                    allowFallback: false,
                    quality: quality,
                    pixelSize: requestedPixelSize
                ) ?? texture(for: app, allowCreate: true)
            }
        }
    }

    func texture(for app: AppInfo, allowCreate: Bool = true) -> IconTextureSlice? {
        let quality = IconRenderQuality.current
        let requestedPixelSize = GridLayoutPreset.current.iconPixelSize(for: quality)
        let revision = customIconStore.iconRevision(for: app)
        cacheLock.lock()
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        knownApps[app.id] = app
        if pixelSize != requestedPixelSize || cachedQualityRaw != quality.rawValue {
            applyPixelSizeAndClearLocked(requestedPixelSize, quality: quality)
        }
        let activeAppearance = appearanceState.currentAppearance
        let key = makeCacheKey(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality.rawValue,
            appearanceName: activeAppearance.name.rawValue,
            iconRevision: revision
        )
        if let existing = cache[key] {
            cacheLock.unlock()
            return existing
        }
        if !allowCreate {
            cacheLock.unlock()
            enqueueBake(app: app, pixelSize: requestedPixelSize, quality: quality)
            return nil
        }
        if let allowed = allowedAppIDs, !allowed.contains(app.id) {
            cacheLock.unlock()
            return nil
        }
        // The draw path may have enqueued the same miss immediately before a
        // resident prewarm task reaches it. Let the first producer own the bake
        // so opening a window never doubles the expensive icon raster work.
        if inflightBakes.contains(key) {
            cacheLock.unlock()
            return nil
        }
        inflightBakes.insert(key)
        cacheLock.unlock()

        let texture = bakeAndStore(
            app: app,
            pixelSize: requestedPixelSize,
            quality: quality,
            appearance: activeAppearance,
            expectedRevision: revision
        )
        cacheLock.lock()
        inflightBakes.remove(key)
        cacheLock.broadcast()
        cacheLock.unlock()
        return texture
    }

    private func makeCacheKey(
        for app: AppInfo,
        pixelSize: Int,
        quality: String,
        appearanceName: String,
        iconRevision: UInt64
    ) -> CacheKey {
        CacheKey(
            appID: app.id,
            sourcePath: app.resourceSourcePath,
            pixelSize: pixelSize,
            quality: quality,
            appearanceName: appearanceName,
            iconRevision: iconRevision
        )
    }

    private func rebuildFallbackIndexLocked() {
        fallbackByAppID.removeAll(keepingCapacity: true)
        let currentAppearance = appearanceState.currentAppearanceName
        for (key, entry) in cache {
            if let existing = fallbackByAppID[key.appID] {
                let existingIsCurrent = existing.key.appearanceName == currentAppearance
                let candidateIsCurrent = key.appearanceName == currentAppearance
                if existing.key.iconRevision > key.iconRevision { continue }
                if existing.key.iconRevision == key.iconRevision {
                    if existingIsCurrent && !candidateIsCurrent { continue }
                    if existingIsCurrent == candidateIsCurrent { continue }
                }
            }
            fallbackByAppID[key.appID] = (key, entry)
        }
    }

    private func enqueueBake(
        app: AppInfo,
        pixelSize: Int,
        quality: IconRenderQuality,
        appearance: NSAppearance? = nil,
        generation: UInt64? = nil
    ) {
        let revision = customIconStore.iconRevision(for: app)
        cacheLock.lock()
        let bakeApp = appearance ?? appearanceState.activeBakeAppearance
        let bakeGen = generation ?? appearanceState.generation
        let key = makeCacheKey(
            for: app,
            pixelSize: pixelSize,
            quality: quality.rawValue,
            appearanceName: bakeApp.name.rawValue,
            iconRevision: revision
        )
        if let allowed = allowedAppIDs, !allowed.contains(app.id) {
            cacheLock.unlock()
            return
        }
        if inflightBakes.contains(key) || cache[key] != nil {
            cacheLock.unlock()
            return
        }
        inflightBakes.insert(key)
        cacheLock.unlock()

        dispatchSerialBake(
            app: app,
            key: key,
            pixelSize: pixelSize,
            quality: quality,
            appearance: bakeApp,
            generation: bakeGen,
            invalidateStaleRevisions: false
        )
    }

    private func dispatchSerialBake(
        app: AppInfo,
        key: CacheKey,
        pixelSize: Int,
        quality: IconRenderQuality,
        appearance: NSAppearance,
        generation: UInt64,
        invalidateStaleRevisions: Bool
    ) {
        AppIconSource.rasterQueue.async { [weak self] in
            guard let self else { return }
            let currentRevision = self.customIconStore.iconRevision(for: app)
            self.cacheLock.lock()
            let generationValid = self.appearanceState.generation == generation
            let revisionValid = currentRevision == key.iconRevision
            let stillAllowed = self.allowedAppIDs?.contains(app.id) ?? true
            if !generationValid || !revisionValid || !stillAllowed {
                self.inflightBakes.remove(key)
                self.cacheLock.broadcast()
                self.cacheLock.unlock()
                if stillAllowed, !revisionValid {
                    // The custom icon changed while this bake was queued; bake
                    // the latest revision instead of leaving the stale entry.
                    self.refreshCustomIcon(for: app)
                } else if stillAllowed, !generationValid {
                    self.enqueueBake(app: app, pixelSize: pixelSize, quality: quality)
                } else {
                    self.scheduleBakeNotification()
                }
                return
            }
            self.cacheLock.unlock()

            _ = self.bakeAndStore(
                app: app,
                pixelSize: pixelSize,
                quality: quality,
                generation: generation,
                appearance: appearance,
                expectedRevision: key.iconRevision
            )
            let latestRevision = self.customIconStore.iconRevision(for: app)
            self.cacheLock.lock()
            self.inflightBakes.remove(key)
            self.cacheLock.broadcast()
            self.cacheLock.unlock()
            if invalidateStaleRevisions {
                self.invalidate(for: app.id, keepingRevision: latestRevision)
                if latestRevision != key.iconRevision {
                    self.refreshCustomIcon(for: app)
                }
            } else {
                self.scheduleBakeNotification()
            }
        }
    }

    private func scheduleBakeNotification() {
        bakeNotifyQueue.async { [weak self] in
            guard let self, !self.bakeNotifyScheduled else { return }
            self.bakeNotifyScheduled = true
            // Coalesce many finished bakes into one main-thread redraw.
            self.bakeNotifyQueue.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                self.bakeNotifyScheduled = false
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .qlaunchpadIconTexturesUpdated,
                        object: nil
                    )
                }
            }
        }
    }

    @discardableResult
    private func bakeAndStore(
        app: AppInfo,
        pixelSize requestedPixelSize: Int,
        quality: IconRenderQuality,
        generation: UInt64? = nil,
        appearance: NSAppearance? = nil,
        expectedRevision: UInt64? = nil
    ) -> IconTextureSlice? {
        if let expectedRevision, expectedRevision != customIconStore.iconRevision(for: app) {
            return nil
        }
        let targetAppearance: NSAppearance
        if let appearance {
            targetAppearance = appearance
        } else {
            cacheLock.lock()
            targetAppearance = appearanceState.currentAppearance
            cacheLock.unlock()
        }
        guard let rasterized = rasterizeIcon(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality,
            appearance: targetAppearance
        ) else { return nil }

        let latestRevision = customIconStore.iconRevision(for: app)
        if let expectedRevision, expectedRevision != latestRevision {
            return nil
        }
        let key = makeCacheKey(
            for: app,
            pixelSize: requestedPixelSize,
            quality: quality.rawValue,
            appearanceName: targetAppearance.name.rawValue,
            iconRevision: latestRevision
        )
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if chunksMarkedVolatile {
            _ = restoreNonVolatileChunksLocked()
        }
        if let generation, generation != appearanceState.generation {
            return nil
        }
        if pixelSize != requestedPixelSize || cachedQualityRaw != quality.rawValue {
            return nil
        }
        if let existing = cache[key] { return existing }
        guard let entry = allocateSliceLocked(
            pixelFormat: rasterized.pixelFormat,
            pixelSize: requestedPixelSize,
            capacity: Self.chunkCapacity(for: quality)
        ) else {
            return nil
        }
        let region = MTLRegionMake2D(0, 0, requestedPixelSize, requestedPixelSize)
        switch rasterized {
        case .float16(let context, let data, let bytesPerRow):
            withExtendedLifetime(context) {
                entry.texture.replace(
                    region: region,
                    mipmapLevel: 0,
                    slice: Int(entry.slice),
                    withBytes: data,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerRow * requestedPixelSize
                )
            }
        case .unorm8(let bytes, let bytesPerRow):
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                entry.texture.replace(
                    region: region,
                    mipmapLevel: 0,
                    slice: Int(entry.slice),
                    withBytes: base,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerRow * requestedPixelSize
                )
            }
        }
        cache[key] = entry
        fallbackByAppID[app.id] = (key, entry)
        contentRevisionCounter &+= 1
        return entry
    }

    func invalidate(for appID: String, keepingRevision: UInt64? = nil) {
        cacheLock.lock()
        let staleKeys = cache.keys.filter { key in
            guard key.appID == appID else { return false }
            return CustomIconManifestStore.isStaleCustomIconRevision(
                key.iconRevision,
                keepingRevision: keepingRevision
            )
        }
        for k in staleKeys {
            removeCachedValueLocked(forKey: k)
            inflightBakes.remove(k)
        }
        let fallbackStale: Bool = {
            guard let fallback = fallbackByAppID[appID] else { return false }
            return CustomIconManifestStore.isStaleCustomIconRevision(
                fallback.key.iconRevision,
                keepingRevision: keepingRevision
            )
        }()
        if !staleKeys.isEmpty || fallbackStale {
            fallbackByAppID.removeValue(forKey: appID)
            for (key, entry) in cache where key.appID == appID {
                if let existing = fallbackByAppID[appID],
                   existing.key.appearanceName == appearanceState.currentAppearanceName,
                   existing.key.iconRevision >= key.iconRevision {
                    continue
                }
                fallbackByAppID[appID] = (key, entry)
                if key.appearanceName == appearanceState.currentAppearanceName { break }
            }
            contentRevisionCounter &+= 1
            cacheLock.broadcast()
        }
        cacheLock.unlock()
        scheduleBakeNotification()
    }

    private func rasterizeIcon(
        for app: AppInfo,
        pixelSize px: Int,
        quality: IconRenderQuality,
        appearance: NSAppearance
    ) -> RasterizedPixels? {
        guard let raster = IconPixelHelpers.makeLinearFloat16Context(width: px, height: px) else { return nil }
        drawIcon(app: app, into: raster.context, pixelSize: px, appearance: appearance)
        switch quality {
        case .quality:
            return .float16(context: raster.context, data: raster.data, bytesPerRow: raster.bytesPerRow)
        case .performance, .lowMemory:
            let bytes = encodeSRGBUNorm8(float16: raster.data, pixelSize: px)
            return .unorm8(bytes: bytes, bytesPerRow: px * 4)
        }
    }

    private func drawIcon(app: AppInfo, into context: CGContext, pixelSize px: Int, appearance: NSAppearance) {
        context.clear(CGRect(x: 0, y: 0, width: px, height: px))
        if let cached = AppIconSource.shared.cachedCGImage(
            for: app,
            appearanceName: appearance.name.rawValue,
            minPixelSize: px,
            customIconStore: customIconStore
        ) {
            context.interpolationQuality = .high
            context.draw(cached, in: CGRect(x: 0, y: 0, width: px, height: px))
            return
        }
        let image = AppIconSource.shared.image(
            for: app,
            size: CGFloat(px),
            appearance: appearance,
            customIconStore: customIconStore
        )

        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.current = graphics
        graphics.imageInterpolation = .high
        appearance.performAsCurrentDrawingAppearance {
            image.draw(
                in: NSRect(x: 0, y: 0, width: px, height: px),
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: false,
                hints: [.interpolation: NSImageInterpolation.high]
            )
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

private func encodeSRGBUNorm8(
    float16 data: UnsafeMutableRawPointer,
    pixelSize px: Int
) -> [UInt8] {
    let pixelCount = px * px
    var unorm = [UInt8](repeating: 0, count: pixelCount * 4)
    data.withMemoryRebound(to: Float16.self, capacity: pixelCount * 4) { src in
        var pixel = 0
        while pixel < pixelCount {
            let base = pixel * 4
            unorm[base]     = IconPixelHelpers.linearToSRGB8(Float(src[base]))
            unorm[base + 1] = IconPixelHelpers.linearToSRGB8(Float(src[base + 1]))
            unorm[base + 2] = IconPixelHelpers.linearToSRGB8(Float(src[base + 2]))
            let alpha = min(max(Float(src[base + 3]), 0), 1)
            unorm[base + 3] = UInt8(alpha * 255.0 + 0.5)
            pixel += 1
        }
    }
    return unorm
}
