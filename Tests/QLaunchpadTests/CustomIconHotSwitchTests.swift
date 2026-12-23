import AppKit
import CoreGraphics
import Metal
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

private struct CustomIconNotificationInfo: Sendable {
    let appID: String?
    let bundleIdentifier: String?
}

private final class NotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [CustomIconNotificationInfo] = []

    func append(_ note: Notification) {
        let info = CustomIconNotificationInfo(
            appID: note.userInfo?["appID"] as? String,
            bundleIdentifier: note.userInfo?["bundleIdentifier"] as? String
        )
        lock.lock()
        values.append(info)
        lock.unlock()
    }

    var snapshot: [CustomIconNotificationInfo] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

@MainActor
final class CustomIconHotSwitchTests: XCTestCase {
    private struct RGBA: Equatable {
        let r: Int
        let g: Int
        let b: Int
        let a: Int
    }

    private func makeSolidImage(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: 128,
            height: 128,
            bitsPerComponent: 8,
            bytesPerRow: 128 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [r, g, b, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let cg = ctx.makeImage()!
        return NSImage(cgImage: cg, size: NSSize(width: 128, height: 128))
    }

    private func centerPixel(_ img: CGImage?) throws -> RGBA {
        let image = try XCTUnwrap(img)
        let ctx = CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let offset = (8 * 16 + 8) * 4
        return RGBA(
            r: Int(p[offset]),
            g: Int(p[offset + 1]),
            b: Int(p[offset + 2]),
            a: Int(p[offset + 3])
        )
    }

    private func stageCommit(_ image: NSImage, for app: AppInfo, store: CustomIconStore) async throws {
        let staged: CustomIconStagingResult = try await withCheckedThrowingContinuation { cont in
            store.stageCustomIcon(sourceImage: image, for: app) { result in
                switch result {
                case .success(let s): cont.resume(returning: s)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        XCTAssertTrue(store.commitCustomIcon(staged: staged, for: app))
    }

    private func makeProbeApp() -> AppInfo {
        AppInfo(
            id: "com.biking567.hotswitch.probe",
            name: "Probe",
            url: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
            bundleIdentifier: "com.biking567.hotswitch.probe"
        )
    }

    func testStageCommitResetRenderedPixels() async throws {
        let domain = "com.biking567.qlaunch.probe-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CustomIconManifestStore.customIconsDirectoryURL(domain: domain)) }
        let store = CustomIconStore(domain: domain)
        let app = makeProbeApp()

        XCTAssertNil(store.renderedCGImage(for: app, isDark: false, pixelSize: 512))

        try await stageCommit(makeSolidImage(1, 0, 0), for: app, store: store)
        let red = try centerPixel(store.renderedCGImage(for: app, isDark: false, pixelSize: 512))
        XCTAssertEqual(red, RGBA(r: 255, g: 0, b: 0, a: 255))

        try await stageCommit(makeSolidImage(0, 0, 1), for: app, store: store)
        let blue = try centerPixel(store.renderedCGImage(for: app, isDark: false, pixelSize: 512))
        XCTAssertEqual(blue, RGBA(r: 0, g: 0, b: 255, a: 255))

        // A process restart loads the manifest + icon from disk instead of the
        // staged image cache. It must see the same icon.
        let relaunched = CustomIconStore(domain: domain)
        let reloaded = try centerPixel(relaunched.renderedCGImage(for: app, isDark: false, pixelSize: 512))
        XCTAssertEqual(reloaded, RGBA(r: 0, g: 0, b: 255, a: 255))

        XCTAssertTrue(store.resetCustomIcon(for: app))
        XCTAssertNil(store.renderedCGImage(for: app, isDark: false, pixelSize: 512))
    }

    func testIconTextureStoreHotSwitchesGPUPixels() async throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let domain = "com.biking567.qlaunch.probe-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CustomIconManifestStore.customIconsDirectoryURL(domain: domain)) }
        let store = CustomIconStore(domain: domain)
        let app = makeProbeApp()
        let textureStore = IconTextureStore(device: device, customIconStore: store)

        func readCenterPixelFromTexture(_ slice: IconTextureSlice) throws -> RGBA {
            let texture = slice.texture
            let x = texture.width / 2
            let y = texture.height / 2
            let region = MTLRegionMake2D(x, y, 1, 1)
            var bytes = [UInt8](repeating: 0, count: 16)
            let bytesPerRow: Int
            switch texture.pixelFormat {
            case .rgba16Float:
                bytesPerRow = 8
            default:
                bytesPerRow = 4
            }
            texture.getBytes(
                &bytes,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerRow,
                from: region,
                mipmapLevel: 0,
                slice: Int(slice.slice)
            )
            switch texture.pixelFormat {
            case .rgba16Float:
                let values = bytes.withUnsafeBytes { raw -> [Float16] in
                    Array(raw.bindMemory(to: Float16.self).prefix(4))
                }
                func toByte(_ linear: Float16) -> Int {
                    Int(IconPixelHelpers.linearToSRGB8(Float(linear)))
                }
                return RGBA(
                    r: toByte(values[0]),
                    g: toByte(values[1]),
                    b: toByte(values[2]),
                    a: Int(min(max(Float(values[3]), 0), 1) * 255 + 0.5)
                )
            default:
                return RGBA(r: Int(bytes[0]), g: Int(bytes[1]), b: Int(bytes[2]), a: Int(bytes[3]))
            }
        }

        // Baseline system icon (no custom icon yet).
        let baselineSlice = try XCTUnwrap(textureStore.texture(for: app, allowCreate: true))
        let baseline = try readCenterPixelFromTexture(baselineSlice)

        try await stageCommit(makeSolidImage(1, 0, 0), for: app, store: store)
        textureStore.refreshCustomIcon(for: app, forceBake: true)
        let redSlice = try XCTUnwrap(textureStore.ensureTexture(for: app))
        let red = try readCenterPixelFromTexture(redSlice)
        XCTAssertGreaterThan(red.r, 200)
        XCTAssertLessThan(red.g, 60)
        XCTAssertLessThan(red.b, 60)
        XCTAssertEqual(red.a, 255)

        try await stageCommit(makeSolidImage(0, 0, 1), for: app, store: store)
        textureStore.refreshCustomIcon(for: app, forceBake: true)
        let blueSlice = try XCTUnwrap(textureStore.ensureTexture(for: app))
        let blue = try readCenterPixelFromTexture(blueSlice)
        XCTAssertGreaterThan(blue.b, 200)
        XCTAssertLessThan(blue.r, 60)
        XCTAssertLessThan(blue.g, 60)
        XCTAssertEqual(blue.a, 255)

        XCTAssertTrue(store.resetCustomIcon(for: app))
        textureStore.refreshCustomIcon(for: app, forceBake: true)
        let resetSlice = try XCTUnwrap(textureStore.ensureTexture(for: app))
        let reset = try readCenterPixelFromTexture(resetSlice)
        XCTAssertEqual(reset, baseline)
        XCTAssertNotEqual(reset, blue)
    }

    func testFolderPreviewProviderAndCompositeHotSwitch() async throws {
        _ = NSApplication.shared
        let domain = "com.biking567.qlaunch.probe-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CustomIconManifestStore.customIconsDirectoryURL(domain: domain)) }
        let store = CustomIconStore(domain: domain)
        let unique = UUID().uuidString
        let app = AppInfo(
            id: "com.biking567.hotswitch.folder.\(unique)",
            name: "Probe",
            url: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
            bundleIdentifier: "com.biking567.hotswitch.folder.\(unique)"
        )
        let provider = AppIconImageProvider(customIconStore: store)
        let appearance = NSAppearance(named: .aqua)!
        let appearanceName = appearance.name.rawValue
        let cache = FolderPreviewCompositeCache.shared

        func compositeImage(_ cgImage: CGImage) -> CGImage? {
            var imagesByID: [String: CGImage] = [:]
            imagesByID[app.id] = cgImage
            return cache.previewCompositeImage(
                boundsSize: CGSize(width: 104, height: 104),
                iconSize: 128,
                scale: 2,
                displayMembers: Array(repeating: app, count: 9),
                incomingDropAppID: nil,
                appearanceName: appearanceName,
                imagesByID: imagesByID,
                customIconStore: store
            )
        }

        let baselineImage = try XCTUnwrap(provider.cgImage(
            for: app,
            appearanceName: appearanceName,
            allowCreate: true
        ))
        let baselinePixel = try centerPixel(baselineImage)
        let baselineComposite = try centerPixel(
            try XCTUnwrap(compositeImage(baselineImage))
        )
        let baselineKey = cache.makePreviewKey(
            boundsSize: CGSize(width: 104, height: 104),
            iconSize: 128,
            scale: 2,
            displayMembers: Array(repeating: app, count: 9),
            incomingDropAppID: nil,
            appearanceName: appearanceName,
            customIconStore: store
        )

        try await stageCommit(makeSolidImage(1, 0, 0), for: app, store: store)
        provider.invalidate(for: app)
        cache.invalidate(for: app.id)
        XCTAssertNil(cache.cachedPreviewComposite(forKey: baselineKey))
        let redImage = try XCTUnwrap(provider.cachedCGImage(
            for: app,
            appearanceName: appearanceName,
            allowFallback: false
        ))
        XCTAssertEqual(try centerPixel(redImage), RGBA(r: 255, g: 0, b: 0, a: 255))
        XCTAssertEqual(try centerPixel(try XCTUnwrap(compositeImage(redImage))), RGBA(r: 255, g: 0, b: 0, a: 255))

        try await stageCommit(makeSolidImage(0, 0, 1), for: app, store: store)
        provider.invalidate(for: app)
        cache.invalidate(for: app.id)
        let blueImage = try XCTUnwrap(provider.cachedCGImage(
            for: app,
            appearanceName: appearanceName,
            allowFallback: false
        ))
        XCTAssertEqual(try centerPixel(blueImage), RGBA(r: 0, g: 0, b: 255, a: 255))
        XCTAssertEqual(try centerPixel(try XCTUnwrap(compositeImage(blueImage))), RGBA(r: 0, g: 0, b: 255, a: 255))

        XCTAssertTrue(store.resetCustomIcon(for: app))
        provider.invalidate(for: app)
        cache.invalidate(for: app.id)
        XCTAssertNil(provider.cachedCGImage(
            for: app,
            appearanceName: appearanceName,
            allowFallback: false
        ))
        let resetImage = try XCTUnwrap(provider.cgImage(
            for: app,
            appearanceName: appearanceName,
            allowCreate: true
        ))
        XCTAssertEqual(try centerPixel(resetImage), baselinePixel)
        let resetComposite = try centerPixel(try XCTUnwrap(compositeImage(resetImage)))
        XCTAssertEqual(resetComposite, baselineComposite)
    }

    func testCommitAndResetPostCustomIconsChangedWithAppIdentity() async throws {
        let domain = "com.biking567.qlaunch.probe-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CustomIconManifestStore.customIconsDirectoryURL(domain: domain)) }
        let store = CustomIconStore(domain: domain)
        let app = makeProbeApp()

        let recorder = NotificationRecorder()
        let token = NotificationCenter.default.addObserver(
            forName: .qlaunchpadCustomIconsChanged,
            object: nil,
            queue: nil
        ) { note in
            recorder.append(note)
        }
        defer { NotificationCenter.default.removeObserver(token) }

        func waitForNotificationCount(_ target: Int) async throws -> [CustomIconNotificationInfo] {
            for _ in 0..<200 {
                let notes = recorder.snapshot
                if notes.count >= target { return notes }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return recorder.snapshot
        }

        try await stageCommit(makeSolidImage(1, 0, 0), for: app, store: store)
        let first = try await waitForNotificationCount(1)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.last?.appID, app.id)
        XCTAssertEqual(first.last?.bundleIdentifier, app.bundleIdentifier)

        XCTAssertTrue(store.resetCustomIcon(for: app))
        let second = try await waitForNotificationCount(2)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(second.last?.appID, app.id)
    }
}
