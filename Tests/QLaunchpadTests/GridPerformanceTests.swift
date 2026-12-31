import AppKit
import Metal
import MetalKit
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

/// Production-path performance harness for half-screen continuous resize and
/// scrolling. The timed regions call the same view/renderer entry points the app
/// uses (window mouse events -> LaunchpadHostView -> HalfScreenResizeFrameCommit,
/// LaunchpadMetalView.draw, buildGrid, and the shared-root document scroll path).
///
/// Run the benchmark explicitly under an isolated home so AppCatalogCacheStore
/// writes stay in /private/tmp:
///
///   CFFIXED_USER_HOME=/private/tmp/... HOME=/private/tmp/... QL_PERF_BENCH=1 \
///     swift test -c release --build-system native --scratch-path /private/tmp/... \
///     --filter GridPerformanceTests
@MainActor
final class GridPerformanceTests: XCTestCase {
    private struct DefaultsSnapshot {
        private let values: [(String, Any?)]
        private let defaults = UserDefaults.standard

        init(keys: [String]) {
            let d = UserDefaults.standard
            values = keys.map { key in
                (key, d.object(forKey: key))
            }
        }

        func restore() {
            for (key, value) in values {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
    }

    private struct Stats {
        let count: Int
        let median: Double
        let mean: Double
        let p95: Double
        let max: Double

        init(_ raw: [Double]) {
            let sorted = raw.sorted()
            count = sorted.count
            median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            mean = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
            p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
            max = sorted.last ?? 0
        }

        var dictionary: [String: Double] {
            [
                "count": Double(count),
                "median_ms": median,
                "mean_ms": mean,
                "p95_ms": p95,
                "max_ms": max
            ]
        }
    }

    private static func appURLs(limit: Int) -> [URL] {
        let roots = [
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true)
        ]
        let fm = FileManager.default
        var seen = Set<String>()
        var urls: [URL] = []
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries.sorted(by: { $0.path < $1.path }) {
                guard entry.pathExtension == "app" || entry.pathExtension == "appex" else { continue }
                let resolved = entry.resolvingSymlinksInPath().standardizedFileURL
                guard fm.fileExists(atPath: resolved.path) else { continue }
                guard seen.insert(resolved.path).inserted else { continue }
                urls.append(resolved)
                if urls.count >= limit { return urls }
            }
        }
        return urls
    }

    private static func makeSyntheticEntries(count: Int) -> [CachedAppEntry] {
        let urls = appURLs(limit: 24)
        precondition(!urls.isEmpty, "No system apps available for the benchmark corpus")
        return (0..<count).map { index in
            let url = urls[index % urls.count]
            let name = index < 20
                ? url.deletingPathExtension().lastPathComponent
                : "Benchmark Application \(String(format: "%02d", index))"
            return CachedAppEntry(
                id: "bench.app.\(String(format: "%03d", index))",
                name: name,
                path: url.path,
                bundleIdentifier: "com.qlperf.bench.\(index)"
            )
        }
    }

    private static func now() -> Double {
        CACurrentMediaTime()
    }

    private func makeEvent(
        _ type: NSEvent.EventType,
        at global: CGPoint,
        window: NSWindow
    ) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: window.convertPoint(fromScreen: global),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )!
    }

    @MainActor
    func testHalfScreenContinuousResizeAndScrollBenchmark() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["QL_PERF_BENCH"] == "1" else {
            throw XCTSkip("Set QL_PERF_BENCH=1 to run the production half-screen performance benchmark")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard home.hasPrefix("/private/tmp/") || home.hasPrefix("/tmp/") else {
            XCTFail("Benchmark requires CFFIXED_USER_HOME/HOME under /private/tmp; got \(home)")
            return
        }
        guard Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.releaseDomain,
              Bundle.main.bundleIdentifier != LaunchpadPreferenceStore.developmentDomain else {
            XCTFail("Refusing to run benchmark inside the production app preference domain")
            return
        }
        let qualityRaw = env["QL_PERF_QUALITY"] ?? IconRenderQuality.performance.rawValue
        let quality = IconRenderQuality(rawValue: qualityRaw) ?? .performance
        let appCount = Int(env["QL_PERF_APPS"] ?? "") ?? 60
        let warmupCount = Int(env["QL_PERF_WARMUP"] ?? "") ?? 20
        let sampleCount = Int(env["QL_PERF_SAMPLES"] ?? "") ?? 80

        let defaultsKeys = [
            LaunchpadPanelMode.defaultsKey,
            HalfScreenPreferences.canvasKey,
            HalfScreenPreferences.gridColumnsKey,
            HalfScreenPreferences.gridRowsKey,
            HalfScreenPreferences.gridIconPointSizeKey,
            GridLayoutPreset.defaultsKey,
            IconRenderQuality.defaultsKey,
            AppLabelSize.defaultsKey,
            "showLabels",
            LaunchpadPersistence.layoutModeKey,
            LaunchpadPersistence.pagesKey,
            HalfScreenPagination.pagesKey,
            LaunchpadPersistence.itemOrderKey,
            LaunchpadPersistence.foldersKey,
            LaunchpadPersistence.hiddenAppsKey,
            LaunchpadPersistence.paginationTypeKey
        ]
        let snapshot = DefaultsSnapshot(keys: defaultsKeys)
        defer { snapshot.restore() }

        let defaults = UserDefaults.standard
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        defaults.set(false, forKey: HalfScreenPreferences.canvasKey)
        defaults.set(7, forKey: HalfScreenPreferences.gridColumnsKey)
        defaults.set(3, forKey: HalfScreenPreferences.gridRowsKey)
        defaults.set(80.0, forKey: HalfScreenPreferences.gridIconPointSizeKey)
        defaults.set(GridLayoutPreset.sixByFour.rawValue, forKey: GridLayoutPreset.defaultsKey)
        defaults.set(quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.removeObject(forKey: AppLabelSize.defaultsKey)
        defaults.set(true, forKey: "showLabels")
        defaults.set(LaunchpadLayoutMode.user.storageValue, forKey: LaunchpadPersistence.layoutModeKey)

        let entries = Self.makeSyntheticEntries(count: appCount)
        let cacheURL = AppCatalogCacheStore.cacheFileURL(domain: LaunchpadPreferenceStore.releaseDomain)
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        try encoder.encode(entries).write(to: cacheURL, options: .atomic)

        let store = AppStore()
        XCTAssertEqual(store.apps.count, appCount, "synthetic cached catalog must be loaded")
        XCTAssertTrue(store.isHalfScreenMode)
        store.markVisible()
        store.setLayoutMode(.auto(.nameAscending))
        let deadline = Date().addingTimeInterval(5)
        while store.displayItems.count < appCount && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        let apps = store.apps
        XCTAssertEqual(apps.count, appCount)
        XCTAssertEqual(store.displayItems.count, appCount)

        let folderMembers = Array(apps.prefix(6))
        let folder = AppFolder(
            id: "bench.folder",
            name: "Benchmark Folder",
            appIDs: folderMembers.map(\.id)
        )
        // One root folder + the rest of the root apps mirrors a typical
        // half-screen root: native glass plates plus a full icon grid.
        let displayedItems: [LaunchpadItem] = [.folder(folder)]
            + apps.dropFirst().map(LaunchpadItem.app)
        let rootApps = displayedItems.compactMap { item -> AppInfo? in
            if case .app(let app) = item { return app }
            return nil
        }
        XCTAssertEqual(displayedItems.count, appCount)

        _ = NSApplication.shared
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initialSize = CGSize(width: 840, height: 600)
        let initialPanel = HalfScreenPanelMetrics.centeredFrame(for: initialSize, in: visible)
        let initialWindowFrame = HalfScreenPanelMetrics.windowFrame(for: initialPanel)

        let container = LaunchpadContainerView(store: store)
        let host = LaunchpadHostView(containerView: container)
        let window = NSWindow(
            contentRect: initialWindowFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        host.panelSize = initialSize
        host.visibleFrameProvider = { visible }
        host.onHalfScreenResize = { [weak host, weak window] size, frame in
            guard let host, let window else { return }
            let constrained = HalfScreenPanelMetrics.constrainedPanelSize(size, in: frame)
            let panelFrame = HalfScreenPanelMetrics.centeredFrame(for: constrained, in: frame)
            HalfScreenResizeFrameCommit.apply(
                panelFrame: panelFrame,
                host: host,
                window: window,
                container: container,
                metalView: container.metal
            )
        }
        window.contentView = host
        window.setFrame(initialWindowFrame, display: false)
        let actualOrigin = window.frame.origin
        host.panelCenterInHost = CGPoint(
            x: initialPanel.midX - actualOrigin.x,
            y: initialPanel.midY - actualOrigin.y
        )
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        defer {
            host.cancelHalfScreenResize()
            window.contentView = nil
            window.close()
        }

        let metalView = container.metal
        metalView.displayedItems = displayedItems
        metalView.lastDisplaySignature = AppListSignature(items: store.activeDisplayItems)
        metalView.cachedResidentTextAtlasItems = displayedItems
        metalView.displayedFolderID = nil
        metalView.contentTransitionPhase = .idle
        metalView.contentTransitionAlpha = 1
        metalView.iconEntranceProgress = 1
        metalView.presentationPhase = 1
        metalView.contentAlpha = 1
        metalView.contentScale = 1
        metalView.contentOffsetY = 0

        for app in rootApps {
            _ = metalView.iconTextures.texture(for: app, allowCreate: true)
        }
        AppIconImageProvider.shared.setAppearance(NSApp.effectiveAppearance)
        for app in folderMembers {
            _ = AppIconImageProvider.shared.prepare(app: app)
        }
        let scale = max(1, window.backingScaleFactor)
        let options = metalView.textAtlasOptions
        let labelApps = metalView.textAtlasApps(for: displayedItems)
        metalView.textAtlas.rebuild(with: labelApps, scale: scale, options: options)
        metalView.lastTextSignature = TextAtlasSignature(
            apps: labelApps,
            scale: scale,
            options: options
        )

        // Prime resource prewarming once so steady-state frames do not schedule
        // background catalog work.
        metalView.draw()
        let prewarmDeadline = Date().addingTimeInterval(5)
        while metalView.resourcePrewarmTask != nil && Date() < prewarmDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }

        var metrics: [String: Any] = [
            "quality": quality.rawValue,
            "app_count": appCount,
            "warmup_events": warmupCount,
            "measured_events": sampleCount,
            "display_scale": Double(scale)
        ]

        // MARK: Continuous resize through the real window event/responder path.
        let panel = window.convertToScreen(host.convert(container.frame, to: nil))
        let start = CGPoint(x: panel.maxX - 2, y: panel.midY)
        window.sendEvent(makeEvent(.leftMouseDown, at: start, window: window))
        XCTAssertTrue(host.isResizingHalfScreen)
        defer {
            if host.isResizingHalfScreen {
                let stop = CGPoint(x: start.x + 40, y: start.y)
                window.sendEvent(makeEvent(.leftMouseUp, at: stop, window: window))
            }
        }

        func pointerDelta(_ index: Int) -> CGFloat {
            // Smooth continuous grow/shrink with no skipped/unchanged events.
            90 * sin(CGFloat(index) * 0.17)
        }

        var resizeWarmup: [Double] = []
        var resizeSamples: [Double] = []
        let totalEvents = warmupCount + sampleCount
        for index in 0..<totalEvents {
            let pointer = CGPoint(x: start.x + pointerDelta(index), y: start.y)
            let event = makeEvent(.leftMouseDragged, at: pointer, window: window)
            let t0 = Self.now()
            window.sendEvent(event)
            let elapsed = (Self.now() - t0) * 1000
            if index < warmupCount {
                resizeWarmup.append(elapsed)
            } else {
                resizeSamples.append(elapsed)
            }
        }
        XCTAssertNotEqual(container.bounds.size, initialSize)
        metrics["resize_event_ms"] = Stats(resizeSamples).dictionary
        metrics["resize_warmup_median_ms"] = Stats(resizeWarmup).median

        // MARK: Direct grid build CPU cost (no Metal present / CG layout pass).
        let metricsForGrid = GridMetrics(size: container.bounds.size, safeInsets: store.safeInsets)
        var drawTextures: [MTLTexture] = []
        var drawNextTextures: [MTLTexture] = []
        var iconSprites: [SpriteInstance] = []
        var labelsBySheet: [[SpriteInstance]] = []
        while labelsBySheet.count < metalView.textAtlas.sheets.count {
            labelsBySheet.append([])
        }
        var plates: [FolderPlateModel] = []
        func measureGrid(_ metrics: GridMetrics, offset: Double) -> Double {
            drawTextures.removeAll(keepingCapacity: true)
            drawNextTextures.removeAll(keepingCapacity: true)
            iconSprites.removeAll(keepingCapacity: true)
            plates.removeAll(keepingCapacity: true)
            for index in labelsBySheet.indices {
                labelsBySheet[index].removeAll(keepingCapacity: true)
            }
            let t0 = Self.now()
            _ = metalView.buildGrid(
                items: displayedItems,
                pageOffset: offset,
                alphaScale: 1,
                now: CACurrentMediaTime(),
                metrics: metrics,
                midX: metrics.size.width * 0.5,
                midY: metrics.size.height * 0.5,
                iconDrawTextures: &drawTextures,
                iconDrawNextTextures: &drawNextTextures,
                iconSprites: &iconSprites,
                labelsBySheet: &labelsBySheet,
                folderPlates: &plates
            )
            return (Self.now() - t0) * 1000
        }

        var gridTimes: [Double] = []
        for iteration in 0..<50 {
            let elapsed = measureGrid(metricsForGrid, offset: 0.35)
            if iteration >= 10 { gridTimes.append(elapsed) }
        }
        metrics["grid_build_cpu_ms"] = Stats(gridTimes).dictionary

        // Cross page boundaries in both directions and change the width every draw.
        let maxOffset = min(1.7, store.verticalLimit)
        var movingTimes: [Double] = []
        var centers = Set<SIMD2<Float>>()
        for iteration in 0..<140 {
            let progress = 1 - abs(Double(iteration % 72) / 36 - 1)
            var size = metricsForGrid.size
            size.width += 6 * sin(CGFloat(iteration + 1) * 0.37)
            let moving = GridMetrics(size: size, safeInsets: store.safeInsets)
            let elapsed = measureGrid(moving, offset: maxOffset * progress)
            if iteration >= 20 { movingTimes.append(elapsed) }
            if let first = iconSprites.first {
                centers.insert(SIMD2(first.centerSize.x, first.centerSize.y))
            } else {
                XCTFail("Moving grid has no icon sprites at sample \(iteration)")
            }
        }
        metrics["grid_moving_cpu_ms"] = Stats(movingTimes).dictionary
        metrics["grid_moving_distinct_centers"] = centers.count
        XCTAssertGreaterThan(centers.count, 1)

        // Finish the resize gesture; the renderer wakes the shared-document path.
        let lastPointer = CGPoint(x: start.x + pointerDelta(totalEvents - 1), y: start.y)
        window.sendEvent(makeEvent(.leftMouseUp, at: lastPointer, window: window))
        XCTAssertFalse(host.isResizingHalfScreen)

        // MARK: Shared root document build through the production renderer path.
        var buildTimes: [Double] = []
        var sharedReady = false
        let docHeight = container.bounds.height + CGFloat(store.verticalLimit) * (metricsForGrid.verticalGrid?.gridHeight ?? 0)
        let expectShared = quality != .lowMemory && store.verticalLimit > 0 && SharedRootDocumentBudget.permits(
            widthPixels: Int(ceil(container.bounds.width * scale)), heightPixels: Int(ceil(docHeight * scale)),
            documentHeight: docHeight, viewportHeight: container.bounds.height,
            bytesPerPixel: quality.usesUnorm8Drawable ? 4 : 8
        )
        for round in 0..<(expectShared ? 4 : 0) {
            metalView.invalidateSharedRootDocument()
            let t0 = Self.now()
            metalView.draw()
            let timeout = Date().addingTimeInterval(8)
            while !metalView.isSharedRootDocumentActive && Date() < timeout {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
                metalView.draw()
            }
            let elapsed = (Self.now() - t0) * 1000
            sharedReady = metalView.isSharedRootDocumentActive
            if round > 0 {
                buildTimes.append(elapsed)
            }
            if !sharedReady { break }
        }
        metrics["shared_doc_build_ms"] = Stats(buildTimes).dictionary
        metrics["shared_doc_ready"] = sharedReady
        if expectShared {
            XCTAssertTrue(sharedReady, "Shared root did not activate within the document budget")
        }

        // MARK: Continuous scroll with the shared document active.
        if sharedReady {
            // Start near the middle of the scroll travel.
            store.scrollVertically(by: 0.5)
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            let scrollTravel = max(0.2, store.verticalLimit)
            let step = min(0.04, scrollTravel / 90)
            var offset = 0.5
            var direction = 1.0
            var scrollWarmup: [Double] = []
            var scrollSamples: [Double] = []
            var scrollCPU: [Double] = []
            let scrollTotal = warmupCount + sampleCount
            for index in 0..<scrollTotal {
                let next = offset + direction * step
                if next > 0.95 * scrollTravel {
                    direction = -1
                } else if next < 0.05 * scrollTravel {
                    direction = 1
                }
                let delta = offset + direction * step - store.pageOffset
                offset += direction * step
                let t0 = Self.now()
                store.scrollVertically(by: delta)
                metalView.draw()
                let cpu = (Self.now() - t0) * 1000
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.0002))
                window.displayIfNeeded()
                let elapsed = (Self.now() - t0) * 1000
                if index < warmupCount {
                    scrollWarmup.append(elapsed)
                } else {
                    scrollSamples.append(elapsed)
                    scrollCPU.append(cpu)
                }
                if !metalView.isSharedRootDocumentActive {
                    XCTFail("Shared root exited at scroll frame \(index)")
                    break
                }
            }
            metrics["shared_scroll_frame_ms"] = Stats(scrollSamples).dictionary
            metrics["shared_scroll_warmup_median_ms"] = Stats(scrollWarmup).median
            metrics["shared_scroll_stayed_active"] = metalView.isSharedRootDocumentActive
            metrics["shared_scroll_update_ms"] = Stats(scrollCPU).dictionary
        }

        let payload: [String: Any] = [
            "benchmark": "half-screen-resize-scroll",
            "stats": metrics
        ]
        let data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        )
        let text = String(decoding: data, as: UTF8.self)
        print("QLPERF_RESULT_BEGIN")
        print(text)
        print("QLPERF_RESULT_END")
        if let outPath = env["QL_PERF_OUT"], !outPath.isEmpty {
            try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
        }
    }
}
