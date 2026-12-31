import AppKit
import Metal
import QuartzCore
import XCTest
@testable import QLaunchpad
import QLaunchpadCore

/// CPU benchmark for the real folder-morph draw-list builder.
///
/// Run with an isolated home so AppStore never reads or writes user preferences:
///
///   CFFIXED_USER_HOME=/private/tmp/qlaunch-morph HOME=/private/tmp/qlaunch-morph \
///     QL_MORPH_BENCH=1 swift test -c release --filter FolderMorphPerformanceTests
@MainActor
final class FolderMorphPerformanceTests: XCTestCase {
    private struct Summary {
        let median: Double
        let p95: Double

        init(_ samples: [Double]) {
            let sorted = samples.sorted()
            let count = sorted.count
            if count.isMultiple(of: 2) {
                median = (sorted[count / 2 - 1] + sorted[count / 2]) / 2
            } else {
                median = sorted[count / 2]
            }
            let rank = max(0, Int(ceil(Double(count) * 0.95)) - 1)
            p95 = sorted[min(count - 1, rank)]
        }
    }

    func testFolderMorphCPUBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["QL_MORPH_BENCH"] == "1" else {
            throw XCTSkip("Set QL_MORPH_BENCH=1 to run the folder morph CPU benchmark")
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard home.hasPrefix("/private/tmp/") || home.hasPrefix("/tmp/") else {
            XCTFail("Use CFFIXED_USER_HOME and HOME under /private/tmp; got \(home)")
            return
        }
        guard Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.releaseDomain,
              Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.developmentDomain else {
            XCTFail("Refusing to run inside the production preference domain")
            return
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable")
        }

        _ = NSApplication.shared
        let calculatorPath = "/System/Applications/Calculator.app"
        guard FileManager.default.fileExists(atPath: calculatorPath) else {
            throw XCTSkip("Calculator.app is unavailable for synthetic icons")
        }

        let defaults = UserDefaults.standard
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        defaults.set(false, forKey: HalfScreenPreferences.canvasKey)
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadLayoutMode.auto(.nameAscending).storageValue, forKey: LaunchpadPersistence.layoutModeKey)
        let entryCount = 60
        let entries = (0..<entryCount).map { index in
            CachedAppEntry(
                id: String(format: "morph.bench.app.%03d", index),
                name: String(format: "Morph Benchmark App %02d", index),
                path: calculatorPath,
                bundleIdentifier: String(format: "com.qlbench.morph.%03d", index)
            )
        }
        let store = AppStore(cachedEntries: entries)
        XCTAssertEqual(store.apps.count, entryCount)

        let memberApps = Array(store.apps.prefix(30))
        let rootApps = Array(store.apps.dropFirst(30).prefix(30))
        let folder = AppFolder(
            id: "morph.bench.folder",
            name: "Morph Benchmark Folder",
            appIDs: memberApps.map(\.id)
        )
        let folderItems = memberApps.map(LaunchpadItem.app)
        let rootItems: [LaunchpadItem] = [.folder(folder)] + rootApps.map(LaunchpadItem.app)

        let size = CGSize(width: 1440, height: 900)
        let scale: CGFloat = 2
        let view = LaunchpadMetalView(store: store)
        view.frame = CGRect(origin: .zero, size: size)
        view.drawableSize = CGSize(width: size.width * scale, height: size.height * scale)
        view.displayedItems = rootItems
        view.displayedFolderID = nil
        view.contentTransitionPhase = .idle
        view.contentTransitionAlpha = 1
        view.presentationPhase = 1
        view.contentScale = 1
        view.iconEntranceProgress = 1

        view.iconTextures.configure(for: GridLayoutPreset.current)
        let preparedApps = memberApps + rootApps
        let preparedTextures = preparedApps.filter {
            view.iconTextures.texture(for: $0, allowCreate: true) != nil
        }.count
        XCTAssertEqual(preparedTextures, preparedApps.count, "all benchmark icons need textures")

        let labelApps = view.textAtlasApps(for: rootItems + folderItems)
        let textOptions = view.textAtlasOptions
        view.textAtlas.rebuild(with: labelApps, scale: scale, options: textOptions)
        view.lastTextSignature = TextAtlasSignature(
            apps: labelApps,
            scale: scale,
            options: textOptions
        )
        XCTAssertNotNil(view.textAtlas.layouts[folder.id])

        XCTAssertTrue(view.beginFolderOpenTransition(folderID: folder.id, target: folderItems))
        XCTAssertNotNil(view.folderTransition)
        defer {
            view.folderTransition = nil
            store.setFolderTransitionActive(false)
            _ = view.stopDisplayLinkIfIdle()
        }

        let metrics = GridMetrics(size: size, safeInsets: store.safeInsets)
        var textureDraws: [MTLTexture] = []
        var nextTextureDraws: [MTLTexture] = []
        var iconSprites: [SpriteInstance] = []
        var labelsBySheet = Array(repeating: [SpriteInstance](), count: view.textAtlas.sheets.count)
        var folderPlates: [FolderPlateModel] = []

        func render(progress: CGFloat, now: CFTimeInterval) -> (icons: Int, labels: Int, plates: Int) {
            view.folderTransition?.progress = progress
            textureDraws.removeAll(keepingCapacity: true)
            nextTextureDraws.removeAll(keepingCapacity: true)
            iconSprites.removeAll(keepingCapacity: true)
            for index in labelsBySheet.indices {
                labelsBySheet[index].removeAll(keepingCapacity: true)
            }
            folderPlates.removeAll(keepingCapacity: true)

            view.buildFolderTransition(
                alphaScale: 1,
                now: now,
                metrics: metrics,
                midX: size.width / 2,
                midY: size.height / 2,
                iconDrawTextures: &textureDraws,
                iconDrawNextTextures: &nextTextureDraws,
                iconSprites: &iconSprites,
                labelsBySheet: &labelsBySheet,
                folderPlates: &folderPlates
            )
            return (
                iconSprites.count,
                labelsBySheet.reduce(0) { $0 + $1.count },
                folderPlates.count
            )
        }

        let phases = (0..<50).map { CGFloat($0 + 1) / 50 }
        var drawSink = 0
        var minimumIcons = Int.max
        var minimumPlates = Int.max

        for step in 0..<24 {
            let counts = render(progress: phases[step % phases.count], now: 1_000 + Double(step))
            minimumIcons = min(minimumIcons, counts.icons)
            minimumPlates = min(minimumPlates, counts.plates)
            drawSink += counts.icons + counts.labels + counts.plates
        }

        var samples: [Double] = []
        samples.reserveCapacity(200)
        for step in 0..<200 {
            let opening = (step / phases.count).isMultiple(of: 2)
            view.folderTransition?.direction = opening ? .opening : .closing
            let progress = opening ? phases[step % phases.count] : 1 - phases[step % phases.count]
            let now = 2_000 + Double(step)
            let start = CACurrentMediaTime()
            let counts = render(progress: progress, now: now)
            samples.append((CACurrentMediaTime() - start) * 1_000)
            minimumIcons = min(minimumIcons, counts.icons)
            minimumPlates = min(minimumPlates, counts.plates)
            drawSink += counts.icons + counts.labels + counts.plates
        }

        XCTAssertGreaterThan(drawSink, 0)
        XCTAssertGreaterThan(minimumIcons, 0, "benchmark must draw icons")
        XCTAssertGreaterThan(minimumPlates, 0, "benchmark must draw folder plates")

        let summary = Summary(samples)
        print(String(
            format: "QL_MORPH_BENCH samples=%d median_ms=%.6f p95_ms=%.6f",
            samples.count,
            summary.median,
            summary.p95
        ))
    }
}
