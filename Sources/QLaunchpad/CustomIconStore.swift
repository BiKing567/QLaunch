import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import os
import QLaunchpadCore

extension Notification.Name {
    static let qlaunchpadCustomIconsChanged = Notification.Name("com.biking567.qlaunch.customIconsChanged")
}

struct CustomIconStagingResult: Sendable {
    let stagedFileURL: URL
    let targetFileName: String
    let image: NSImage
    let cgImage: CGImage
    let targetKey: String
}

final class CustomIconStore: @unchecked Sendable {
    static let shared = CustomIconStore()

    private let domain: String
    private let lock = NSLock()
    private let globalRevisionLock = OSAllocatedUnfairLock<UInt64>(initialState: 1)
    private var manifest: CustomIconManifest
    private var revisions: [String: UInt64] = [:]
    private var latestRevision: UInt64 = 1

    struct RevisionSnapshot: Sendable {
        let globalRevision: UInt64
        private let revisions: [String: UInt64]

        init(globalRevision: UInt64, revisions: [String: UInt64]) {
            self.globalRevision = globalRevision
            self.revisions = revisions
        }

        func revision(for appID: String, bundleIdentifier: String) -> UInt64 {
            guard !revisions.isEmpty else { return 0 }
            return max(revisions[appID] ?? 0, revisions[bundleIdentifier] ?? 0)
        }
    }
    private let imageCache = NSCache<NSString, NSImage>()
    private let cgImageCache = NSCache<NSString, CGImage>()
    private let renderedCGImageCache = NSCache<NSString, CGImage>()
    private let renderedImageCache = NSCache<NSString, NSImage>()
    private let ioQueue = DispatchQueue(label: "com.biking567.qlaunch.custom-icons.io", qos: .userInitiated)

    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    init(domain: String? = nil) {
        let activeDomain = domain
            ?? Bundle.main.bundleIdentifier
            ?? LaunchpadPreferenceStore.releaseDomain
        self.domain = activeDomain
        let loaded = CustomIconManifestStore.loadManifest(domain: activeDomain)
        self.manifest = loaded
        // Initialize initial revision 1 for existing custom icons
        for key in loaded.icons.keys {
            self.revisions[key] = 1
        }
        imageCache.countLimit = 250
        cgImageCache.countLimit = 250
        renderedCGImageCache.countLimit = 400
        renderedImageCache.countLimit = 400
    }

    // MARK: - Query & Resolution

    var customIconsDirectoryURL: URL {
        let dir = CustomIconManifestStore.imagesDirectoryURL(domain: domain)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func customizedKeys() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(manifest.icons.keys)
    }

    func hasCustomIcon(for app: AppInfo) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return CustomIconManifestStore.resolveMatchedKey(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            in: manifest
        ) != nil
    }

    var globalRevision: UInt64 {
        globalRevisionLock.withLock { $0 }
    }

    func revisionSnapshot() -> RevisionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return RevisionSnapshot(globalRevision: latestRevision, revisions: revisions)
    }

    func iconRevision(for app: AppInfo) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        // Changes to either key can change which icon this app uses.
        return max(revisions[app.id] ?? 0, revisions[app.bundleIdentifier] ?? 0)
    }

    func image(for app: AppInfo) -> NSImage? {
        cachedOrLoadIcon(for: app, cache: imageCache) { NSImage(contentsOf: $0) }
    }

    func cgImage(for app: AppInfo) -> CGImage? {
        cachedOrLoadIcon(for: app, cache: cgImageCache) { fileURL in
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: true]
            let imageOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            guard let source = CGImageSourceCreateWithURL(
                fileURL as CFURL,
                sourceOptions as CFDictionary
            ) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, imageOptions as CFDictionary)
        }
    }

    func renderedCGImage(for app: AppInfo, isDark: Bool, pixelSize: Int = 512) -> CGImage? {
        let targetPx = pixelSize > 512 ? 1024 : 512
        lock.lock()
        guard let key = CustomIconManifestStore.resolveMatchedKey(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            in: manifest
        ) else {
            lock.unlock()
            return nil
        }
        let revision = revisions[key] ?? 1
        let cacheKey = "\(key)|\(revision)|\(isDark ? "dark" : "light")|\(targetPx)" as NSString
        if let cached = renderedCGImageCache.object(forKey: cacheKey) {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let raw = cgImage(for: app),
              let rendered = CustomAppIconRenderer.render(raw, pixelSize: targetPx, isDark: isDark) else {
            return nil
        }

        lock.lock()
        if revisions[key] ?? 1 == revision {
            renderedCGImageCache.setObject(rendered, forKey: cacheKey)
        }
        lock.unlock()
        return rendered
    }

    func renderedCGImage(for app: AppInfo, appearanceName: String, pixelSize: Int = 512) -> CGImage? {
        renderedCGImage(
            for: app,
            isDark: CustomAppIconRenderer.isDarkAppearanceName(appearanceName),
            pixelSize: pixelSize
        )
    }

    func renderedImage(for app: AppInfo, isDark: Bool? = nil, size: CGFloat = 512) -> NSImage? {
        let dark = isDark ?? Self.currentSystemIsDark()
        let targetPx = Int(size.rounded()) > 512 ? 1024 : 512
        lock.lock()
        guard let key = CustomIconManifestStore.resolveMatchedKey(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            in: manifest
        ) else {
            lock.unlock()
            return nil
        }
        let revision = revisions[key] ?? 1
        let cacheKey = "\(key)|\(revision)|\(dark ? "dark" : "light")|\(targetPx)" as NSString
        if let cached = renderedImageCache.object(forKey: cacheKey) {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let cg = renderedCGImage(for: app, isDark: dark, pixelSize: targetPx) else {
            return nil
        }
        let nsImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        lock.lock()
        if revisions[key] ?? 1 == revision {
            renderedImageCache.setObject(nsImage, forKey: cacheKey)
        }
        lock.unlock()
        return nsImage
    }

    static func currentSystemIsDark() -> Bool {
        if Thread.isMainThread, let app = NSApp {
            return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    private func cachedOrLoadIcon<Value: AnyObject>(
        for app: AppInfo,
        cache: NSCache<NSString, Value>,
        decode: (URL) -> Value?
    ) -> Value? {
        lock.lock()
        guard let key = CustomIconManifestStore.resolveMatchedKey(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            in: manifest
        ), let record = manifest.icons[key] else {
            lock.unlock()
            return nil
        }
        let revision = revisions[key]
        let nsKey = key as NSString
        if let cached = cache.object(forKey: nsKey) {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let fileURL = CustomIconManifestStore.imagesDirectoryURL(domain: domain)
            .appendingPathComponent(record.fileName)
        guard let value = decode(fileURL) else { return nil }

        lock.lock()
        if revisions[key] == revision, manifest.icons[key] == record {
            cache.setObject(value, forKey: nsKey)
        }
        lock.unlock()
        return value
    }

    // MARK: - Staging & Preparation (Phase 1 of Staging)

    func stageCustomIcon(
        sourceImage: NSImage,
        for app: AppInfo,
        preferAppID: Bool = false,
        completion: @escaping @MainActor @Sendable (Result<CustomIconStagingResult, Error>) -> Void
    ) {
        let targetKey = CustomIconManifestStore.targetKey(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            preferAppID: preferAppID
        )
        let imagesDir = CustomIconManifestStore.imagesDirectoryURL(domain: domain)

        ioQueue.async {
            do {
                guard let cg = Self.extractBestCGImage(from: sourceImage) else {
                    throw NSError(
                        domain: "CustomIconStore",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to decode source image"]
                    )
                }

                guard let normalizedPNG = Self.encodeNormalizedDisplayP3PNG(from: cg, maxDimension: 1024) else {
                    throw NSError(
                        domain: "CustomIconStore",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to rasterize normalized PNG"]
                    )
                }

                // Compute deterministic content hash for file naming
                let hash = SHA256.hash(data: normalizedPNG).compactMap { String(format: "%02x", $0) }.joined()
                let targetFileName = "\(hash).png"

                // Write to staging directory first
                let stagingDir = imagesDir.deletingLastPathComponent().appendingPathComponent("staging", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                let stagedURL = stagingDir.appendingPathComponent("stage_\(UUID().uuidString).png")
                try normalizedPNG.write(to: stagedURL, options: .atomic)

                // Decode staged image for immediate preview/prewarm.
                // Must decode from the in-memory PNG data (and force eager
                // rasterization): the staged file is moved to its final path
                // during commit, so a lazy CGImage tied to stagedURL decodes
                // as blank after the move and the custom icon only appears
                // after a relaunch reloads it from the manifest path.
                let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: true]
                let imageOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
                guard let stagedSource = CGImageSourceCreateWithData(
                    normalizedPNG as CFData,
                    sourceOptions as CFDictionary
                ),
                      let stagedCG = CGImageSourceCreateImageAtIndex(
                          stagedSource,
                          0,
                          imageOptions as CFDictionary
                      ) else {
                    throw NSError(
                        domain: "CustomIconStore",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to reload staged image"]
                    )
                }
                let stagedNSImage = NSImage(cgImage: stagedCG, size: NSSize(width: stagedCG.width, height: stagedCG.height))

                let result = CustomIconStagingResult(
                    stagedFileURL: stagedURL,
                    targetFileName: targetFileName,
                    image: stagedNSImage,
                    cgImage: stagedCG,
                    targetKey: targetKey
                )
                DispatchQueue.main.async {
                    completion(.success(result))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Commit & Reversion (Phase 2 of Staging)

    @discardableResult
    func commitCustomIcon(
        staged: CustomIconStagingResult,
        for app: AppInfo
    ) -> Bool {
        let imagesDir = CustomIconManifestStore.imagesDirectoryURL(domain: domain)
        let destinationURL = imagesDir.appendingPathComponent(staged.targetFileName)

        do {
            try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: staged.stagedFileURL, to: destinationURL)
        } catch {
            return false
        }

        lock.lock()
        _ = CustomIconManifestStore.removeShadowedAppIDOverride(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            committedKey: staged.targetKey,
            in: &manifest
        )
        manifest.icons[staged.targetKey] = CustomIconRecord(
            fileName: staged.targetFileName,
            updatedAt: Date().timeIntervalSince1970
        )
        let affectedKeys = CustomIconManifestStore.affectedKeys(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            targetKey: staged.targetKey
        )
        let newRevision = CustomIconManifestStore.bumpRevisions(
            latestRevision: &latestRevision,
            revisions: &revisions,
            keys: affectedKeys
        )
        globalRevisionLock.withLock { $0 = newRevision }
        for key in affectedKeys {
            let nsKey = key as NSString
            imageCache.removeObject(forKey: nsKey)
            cgImageCache.removeObject(forKey: nsKey)
        }
        renderedCGImageCache.removeAllObjects()
        renderedImageCache.removeAllObjects()
        let nsKey = staged.targetKey as NSString
        imageCache.setObject(staged.image, forKey: nsKey)
        cgImageCache.setObject(staged.cgImage, forKey: nsKey)
        let currentManifest = manifest
        lock.unlock()

        persistAndNotify(
            manifest: currentManifest,
            userInfo: ["appID": app.id, "bundleIdentifier": app.bundleIdentifier, "key": staged.targetKey]
        )
        return true
    }

    @discardableResult
    func resetCustomIcon(for app: AppInfo) -> Bool {
        lock.lock()
        let keysToRemove = CustomIconManifestStore.removalKeys(
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            matching: manifest
        )
        guard !keysToRemove.isEmpty else {
            lock.unlock()
            return false
        }
        for key in keysToRemove {
            manifest.icons.removeValue(forKey: key)
        }
        let affectedKeys = Set(
            CustomIconManifestStore.affectedKeys(
                appID: app.id,
                bundleIdentifier: app.bundleIdentifier
            ) + keysToRemove
        )
        let newRevision = CustomIconManifestStore.bumpRevisions(
            latestRevision: &latestRevision,
            revisions: &revisions,
            keys: Array(affectedKeys)
        )
        globalRevisionLock.withLock { $0 = newRevision }
        for key in affectedKeys {
            let nsKey = key as NSString
            imageCache.removeObject(forKey: nsKey)
            cgImageCache.removeObject(forKey: nsKey)
        }
        renderedCGImageCache.removeAllObjects()
        renderedImageCache.removeAllObjects()
        let currentManifest = manifest
        lock.unlock()

        persistAndNotify(
            manifest: currentManifest,
            userInfo: [
                "appID": app.id,
                "bundleIdentifier": app.bundleIdentifier,
                "key": keysToRemove.joined(separator: ",")
            ]
        )
        return true
    }

    @discardableResult
    func resetAllCustomIcons() -> Bool {
        lock.lock()
        guard !manifest.icons.isEmpty else {
            lock.unlock()
            return false
        }
        let allKeys = Array(manifest.icons.keys)
        manifest.icons.removeAll()
        latestRevision &+= 1
        globalRevisionLock.withLock { $0 = latestRevision }
        for k in allKeys {
            revisions[k] = latestRevision
            let nsKey = k as NSString
            imageCache.removeObject(forKey: nsKey)
            cgImageCache.removeObject(forKey: nsKey)
        }
        renderedCGImageCache.removeAllObjects()
        renderedImageCache.removeAllObjects()
        let currentManifest = manifest
        lock.unlock()

        persistAndNotify(manifest: currentManifest)
        return true
    }

    private func persistAndNotify(
        manifest currentManifest: CustomIconManifest,
        userInfo: [String: String]? = nil
    ) {
        CustomIconManifestStore.saveManifest(currentManifest, domain: domain)

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .qlaunchpadCustomIconsChanged,
                object: nil,
                userInfo: userInfo
            )
        }
        cleanupOrphanedFilesAsync()
    }

    // MARK: - Image Processing & Normalization

    private static func extractBestCGImage(from image: NSImage) -> CGImage? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        guard let tiffData = image.tiffRepresentation,
              let source = CGImageSourceCreateWithData(tiffData as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Normalizes any input image to Display P3 with non-premultiplied PNG alpha (W3C PNG compliant).
    private static func encodeNormalizedDisplayP3PNG(from cgImage: CGImage, maxDimension: CGFloat) -> Data? {
        let origW = CGFloat(cgImage.width)
        let origH = CGFloat(cgImage.height)
        guard origW > 0, origH > 0 else { return nil }

        let scale = min(1.0, maxDimension / max(origW, origH))
        let targetW = max(1, Int((origW * scale).rounded()))
        let targetH = max(1, Int((origH * scale).rounded()))

        let bytesPerRow = targetW * 4
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: displayP3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        guard let premultipliedImage = ctx.makeImage() else { return nil }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, premultipliedImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    private func cleanupOrphanedFilesAsync() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let imagesDir = CustomIconManifestStore.imagesDirectoryURL(domain: self.domain)
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path) else { return }

            self.lock.lock()
            let referencedFiles = Set(self.manifest.icons.values.map(\.fileName))
            self.lock.unlock()

            for file in files {
                guard file.hasSuffix(".png"), !referencedFiles.contains(file) else { continue }
                try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(file))
            }
        }
    }
}
