import AppKit
import Darwin
import QuartzCore
import XCTest
@testable import QLaunchpad
import QLaunchpadCore

@MainActor
final class HalfScreenNativeGlassGroupTests: XCTestCase {
    private struct Fixture {
        let window: NSWindow
        let root: NSView
        let depthGroup: FolderDepthGroup
        let host: FolderGlassHostView
        let plates: [FolderPlateModel]
    }

    private enum BenchmarkMode: Equatable {
        case individualEdgeRadius
        case wholePlateScrollBlur

        var usesWholePlateScrollBlur: Bool {
            self == .wholePlateScrollBlur
        }
    }

    private enum FolderTransitionDirection: String, CaseIterable {
        case open
        case close

        func progress(at phase: CGFloat) -> CGFloat {
            switch self {
            case .open:
                return phase
            case .close:
                return 1 - phase
            }
        }
    }

    private struct TimingSummary {
        let samples: [Double]
        let medianMilliseconds: Double
        let p95Milliseconds: Double
    }

    private struct DefaultsSnapshot {
        private let values: [(key: String, value: Any?)]

        init(keys: [String], defaults: UserDefaults = .standard) {
            values = keys.map { key in
                (key: key, value: defaults.object(forKey: key))
            }
        }

        func restore(defaults: UserDefaults = .standard) {
            for entry in values {
                if let value = entry.value {
                    defaults.set(value, forKey: entry.key)
                } else {
                    defaults.removeObject(forKey: entry.key)
                }
            }
        }
    }

    private static let managedFilterNames: Set<String> = [
        "hostGlassBlur",
        "plateEdge",
        "scrollEdgeBlur",
        "plateDepthBlur",
        "folderDepth"
    ]

    private static let appURLs = [
        "/System/Applications/Calculator.app",
        "/System/Applications/Calendar.app",
        "/System/Applications/Notes.app",
        "/System/Applications/Reminders.app",
        "/System/Applications/Maps.app",
        "/System/Applications/Preview.app",
        "/System/Applications/Music.app",
        "/System/Applications/TextEdit.app",
        "/System/Applications/Utilities/Terminal.app"
    ].map(URL.init(fileURLWithPath:))

    private func makeFixture(
        visiblePlateCount: Int,
        includeFullyOffscreenPlate: Bool,
        usesWholePlateScrollBlur: Bool,
        previewVisible: Bool
    ) -> Fixture {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 840, height: 600)
        let window = NSWindow(
            contentRect: bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.animationBehavior = .none
        window.setFrameOrigin(CGPoint(x: -5000, y: -5000))

        let root = NSView(frame: bounds)
        let depthGroup = FolderDepthGroup(frame: bounds)
        let host = FolderGlassHostView(frame: bounds)
        host.usesNativeGlassBlur = false
        host.usesWholePlateScrollBlur = usesWholePlateScrollBlur
        host.usesIndividualDepthBlur = false
        depthGroup.addSubview(host)
        root.addSubview(depthGroup)
        window.contentView = root
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()

        var plates: [FolderPlateModel] = []
        for index in 0..<visiblePlateCount {
            plates.append(makePlate(index: index, origin: plateOrigin(index), previewVisible: previewVisible))
        }
        if includeFullyOffscreenPlate {
            plates.append(
                makePlate(
                    index: visiblePlateCount,
                    origin: CGPoint(x: 56, y: 760),
                    previewVisible: previewVisible
                )
            )
        }
        return Fixture(
            window: window,
            root: root,
            depthGroup: depthGroup,
            host: host,
            plates: plates
        )
    }

    private func plateOrigin(_ index: Int) -> CGPoint {
        let column = index % 6
        let row = index / 6
        return CGPoint(x: 56 + CGFloat(column) * 124, y: 36 + CGFloat(row) * 124)
    }

    private func makePlate(
        index: Int,
        origin: CGPoint,
        previewVisible: Bool
    ) -> FolderPlateModel {
        let members = Self.appURLs.enumerated().map { slot, url in
            AppInfo(
                id: "half-glass-\(index)-\(slot)",
                name: "Half Glass \(index) \(slot)",
                url: url,
                bundleIdentifier: "test.qlaunch.half-glass.\(index).\(slot)"
            )
        }
        return FolderPlateModel(
            id: "half-glass-folder-\(index)",
            rect: CGRect(origin: origin, size: CGSize(width: 104, height: 104)),
            alpha: 1,
            members: members,
            previewVisible: previewVisible,
            iconSize: 128
        )
    }

    private func closeFixture(_ fixture: Fixture) {
        fixture.depthGroup.clear()
        fixture.host.endMotionComposite()
        fixture.host.resetSinkTransform()
        fixture.host.removeAllPlates()
        fixture.window.orderOut(nil)
        fixture.window.contentView = nil
        fixture.window.close()
    }

    private func waitForReadyPreviews(
        host: FolderGlassHostView,
        plates: [FolderPlateModel],
        timeout: TimeInterval = 4
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            host.update(plates: plates, removeUnused: true)
            CATransaction.flush()
            if plates.allSatisfy({ host.hasReadyPreviews(for: $0.id) }) {
                return true
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        host.update(plates: plates, removeUnused: true)
        CATransaction.flush()
        return plates.allSatisfy { host.hasReadyPreviews(for: $0.id) }
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func allLayers(in layer: CALayer) -> [CALayer] {
        [layer] + (layer.sublayers ?? []).flatMap { allLayers(in: $0) }
    }

    private func itemsByPlateID(
        host: FolderGlassHostView,
        plates: [FolderPlateModel]
    ) throws -> [String: FolderGlassPlateItemView] {
        let items = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        var result: [String: FolderGlassPlateItemView] = [:]
        for plate in plates {
            let matches = items.filter { item in
                abs(item.frame.minX - plate.rect.minX) < 0.01
                    && abs(item.frame.minY - plate.rect.minY) < 0.01
                    && abs(item.frame.width - plate.rect.width) < 0.01
                    && abs(item.frame.height - plate.rect.height) < 0.01
            }
            result[plate.id] = try XCTUnwrap(
                matches.first,
                "Missing plate item for \(plate.id)"
            )
            XCTAssertEqual(matches.count, 1, "Expected one plate item for \(plate.id)")
        }
        return result
    }

    private func nativeGlass(in item: FolderGlassPlateItemView) -> NSGlassEffectView? {
        let matches = allSubviews(of: item).compactMap { $0 as? NSGlassEffectView }
        XCTAssertEqual(matches.count, 1, "Expected one native glass view per folder plate")
        return matches.first
    }

    private func nativeContainers(in host: FolderGlassHostView) -> [NSGlassEffectContainerView] {
        allSubviews(of: host).compactMap { $0 as? NSGlassEffectContainerView }
    }

    private func isDescendant(_ view: NSView, of ancestor: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate === ancestor {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func isActuallyVisible(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alphaValue <= 0.001 {
                return false
            }
            if let layer = candidate.layer,
               layer.isHidden || layer.opacity <= 0.001 {
                return false
            }
            current = candidate.superview
        }
        return true
    }

    private func previewHost(
        for item: FolderGlassPlateItemView
    ) throws -> NSView {
        let previewLayer = try XCTUnwrap(item.scrollEdgeBlurTargetLayer)
        return try XCTUnwrap(
            allSubviews(of: item).first { $0.layer === previewLayer },
            "Missing preview host above the native glass"
        )
    }

    private func assertIndependentGlassAndPreview(
        in item: FolderGlassPlateItemView,
        glass: NSGlassEffectView
    ) throws -> NSView {
        let previewHost = try previewHost(for: item)
        XCTAssertTrue(glass.superview === item)
        XCTAssertTrue(previewHost.superview === item)
        XCTAssertFalse(
            isDescendant(previewHost, of: glass),
            "Preview must not be embedded inside the native glass view"
        )
        let glassIndex = try XCTUnwrap(item.subviews.firstIndex { $0 === glass })
        let previewIndex = try XCTUnwrap(item.subviews.firstIndex { $0 === previewHost })
        XCTAssertLessThan(glassIndex, previewIndex)
        return previewHost
    }

    private func visibleContentImages(
        in layer: CALayer,
        ancestorsVisible: Bool = true
    ) -> [CALayer] {
        let isVisible = ancestorsVisible && !layer.isHidden && layer.opacity > 0.001
        var result: [CALayer] = []
        if isVisible,
           let contents = layer.contents,
           CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
            result.append(layer)
        }
        for child in layer.sublayers ?? [] {
            result.append(contentsOf: visibleContentImages(in: child, ancestorsVisible: isVisible))
        }
        return result
    }

    private func hasVisiblePreviewImage(in previewHost: NSView) -> Bool {
        guard let layer = previewHost.layer else { return false }
        return !visibleContentImages(in: layer).isEmpty
    }

    private func visibleShapeLayers(
        in layer: CALayer,
        ancestorsVisible: Bool = true
    ) -> [CAShapeLayer] {
        let isVisible = ancestorsVisible && !layer.isHidden && layer.opacity > 0.001
        var result: [CAShapeLayer] = []
        if isVisible, let shape = layer as? CAShapeLayer {
            result.append(shape)
        }
        for child in layer.sublayers ?? [] {
            result.append(contentsOf: visibleShapeLayers(in: child, ancestorsVisible: isVisible))
        }
        return result
    }

    private func managedFilters(in host: FolderGlassHostView) -> [(name: String, layer: CALayer)] {
        filters(in: host, names: Self.managedFilterNames)
    }

    private func filters(
        in host: FolderGlassHostView,
        names: Set<String>
    ) -> [(name: String, layer: CALayer)] {
        var result: [(name: String, layer: CALayer)] = []
        for view in [host] + allSubviews(of: host) {
            guard let layer = view.layer else { continue }
            for candidate in allLayers(in: layer) {
                for filter in candidate.filters ?? [] {
                    guard let name = (filter as? CIFilter)?.name,
                          names.contains(name) else {
                        continue
                    }
                    result.append((name, candidate))
                }
            }
        }
        return result
    }

    private func filterNames(on layer: CALayer?) -> [String] {
        (layer?.filters ?? []).compactMap { ($0 as? CIFilter)?.name }
    }

    private func hostOrDepthFilters(in host: FolderGlassHostView) -> [(name: String, layer: CALayer)] {
        filters(in: host, names: ["hostGlassBlur", "folderDepth"])
    }

    private func glassCenter(
        _ glass: NSGlassEffectView,
        in commonView: NSView
    ) -> CGPoint {
        let origin = glass.convert(CGPoint.zero, to: commonView)
        let size = glass.bounds.size
        return CGPoint(x: origin.x + size.width * 0.5, y: origin.y + size.height * 0.5)
    }

    private func renderedGlassCenter(
        _ glass: NSGlassEffectView,
        in commonView: NSView
    ) throws -> CGPoint {
        let glassLayer = try XCTUnwrap(glass.layer)
        let commonLayer = try XCTUnwrap(commonView.layer)
        return glassLayer.convert(
            CGPoint(x: glassLayer.bounds.midX, y: glassLayer.bounds.midY),
            to: commonLayer
        )
    }

    private func snapshotGlassInstances(
        items: [String: FolderGlassPlateItemView]
    ) throws -> [String: NSGlassEffectView] {
        try items.mapValues { item in
            try XCTUnwrap(nativeGlass(in: item), "Missing native glass while snapshotting")
        }
    }

    private func assertGlassInstances(
        _ expected: [String: NSGlassEffectView],
        in items: [String: FolderGlassPlateItemView],
        label: String
    ) throws {
        for (id, expectedGlass) in expected {
            let item = try XCTUnwrap(items[id], "\(label) missing item \(id)")
            let actualGlass = try XCTUnwrap(nativeGlass(in: item), "\(label) missing glass \(id)")
            XCTAssertTrue(actualGlass === expectedGlass, "\(label) replaced native glass for \(id)")
        }
    }

    private func summarize(_ samples: [Double]) -> TimingSummary {
        let sorted = samples.sorted()
        let medianIndex = min(sorted.count - 1, sorted.count / 2)
        let p95Index = min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.95).rounded()))
        return TimingSummary(
            samples: sorted,
            medianMilliseconds: sorted[medianIndex] * 1000,
            p95Milliseconds: sorted[p95Index] * 1000
        )
    }

    private func processCPUTimeSeconds() -> Double {
        var timestamp = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &timestamp)
        return Double(timestamp.tv_sec) + Double(timestamp.tv_nsec) / 1_000_000_000
    }

    func testHalfScreenQualityKeepsGlassIndependentFadesAndCulls() throws {
        let defaults = UserDefaults.standard
        let preferences = DefaultsSnapshot(
            keys: [IconRenderQuality.defaultsKey, LaunchpadPanelMode.defaultsKey],
            defaults: defaults
        )
        defer { preferences.restore(defaults: defaults) }
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        XCTAssertEqual(IconRenderQuality.current, .quality)
        XCTAssertEqual(LaunchpadPanelMode.current, .halfScreen)

        let fixture = makeFixture(
            visiblePlateCount: 4,
            includeFullyOffscreenPlate: true,
            usesWholePlateScrollBlur: true,
            previewVisible: true
        )
        defer { closeFixture(fixture) }
        let host = fixture.host
        XCTAssertFalse(host.usesNativeGlassBlur)
        XCTAssertTrue(host.usesWholePlateScrollBlur)
        XCTAssertTrue(waitForReadyPreviews(host: host, plates: fixture.plates))

        host.setGlassViewport(host.bounds)
        CATransaction.flush()
        XCTAssertTrue(
            nativeContainers(in: host).isEmpty,
            "Half-screen quality must keep every native glass view independent"
        )
        let items = try itemsByPlateID(host: host, plates: fixture.plates)
        let glasses = try snapshotGlassInstances(items: items)
        for plate in fixture.plates.dropLast() {
            let item = try XCTUnwrap(items[plate.id])
            let glass = try XCTUnwrap(glasses[plate.id])
            let preview = try assertIndependentGlassAndPreview(in: item, glass: glass)
            XCTAssertTrue(isActuallyVisible(glass), "In-viewport native glass must remain rendered")
            XCTAssertTrue(
                hasVisiblePreviewImage(in: preview),
                "Ready folder preview must remain visible above the independent glass"
            )
        }
        XCTAssertTrue(managedFilters(in: host).isEmpty)

        let offscreenPlate = try XCTUnwrap(fixture.plates.last)
        let visiblePlate = try XCTUnwrap(fixture.plates.first)
        let offscreenGlass = try XCTUnwrap(glasses[offscreenPlate.id])
        let visibleGlass = try XCTUnwrap(glasses[visiblePlate.id])
        XCTAssertFalse(isActuallyVisible(offscreenGlass))
        XCTAssertTrue(isActuallyVisible(visibleGlass))

        host.setGlassViewport(CGRect(x: 0, y: 1000, width: 840, height: 120))
        CATransaction.flush()
        XCTAssertTrue(glasses.values.allSatisfy { !isActuallyVisible($0) })
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "all culled")

        host.setGlassViewport(host.bounds.insetBy(dx: 0, dy: 24))
        CATransaction.flush()
        XCTAssertTrue(isActuallyVisible(visibleGlass))
        XCTAssertFalse(isActuallyVisible(offscreenGlass))
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "restored viewport")

        host.setGlassViewport(nil)
        CATransaction.flush()
        XCTAssertTrue(isActuallyVisible(offscreenGlass))
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "cleared viewport")

        host.setGlassViewport(host.bounds)
        let beforeScroll = glassCenter(visibleGlass, in: fixture.root)
        let scrollDelta = CGPoint(x: 0, y: -24)
        let scrolledPlates = fixture.plates.map { plate in
            FolderPlateModel(
                id: plate.id,
                rect: plate.rect.offsetBy(dx: scrollDelta.x, dy: scrollDelta.y),
                alpha: plate.alpha,
                members: plate.members,
                previewVisible: plate.previewVisible,
                iconSize: plate.iconSize
            )
        }
        host.update(plates: scrolledPlates, removeUnused: true)
        CATransaction.flush()
        let afterScroll = glassCenter(visibleGlass, in: fixture.root)
        let afterScrollLayerCenter = try renderedGlassCenter(visibleGlass, in: fixture.root)
        XCTAssertEqual(afterScroll.x, beforeScroll.x + scrollDelta.x, accuracy: 0.05)
        XCTAssertEqual(afterScroll.y, beforeScroll.y - scrollDelta.y, accuracy: 0.05)
        XCTAssertTrue(isActuallyVisible(visibleGlass))
        XCTAssertFalse(isActuallyVisible(offscreenGlass))
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "scrolled")
        XCTAssertTrue(hostOrDepthFilters(in: host).isEmpty)

        let swappedPlates = fixture.plates.map { plate in
            FolderPlateModel(
                id: plate.id,
                rect: plate.rect.offsetBy(dx: 0, dy: -740),
                alpha: plate.alpha,
                members: plate.members,
                previewVisible: plate.previewVisible,
                iconSize: plate.iconSize
            )
        }
        host.update(plates: swappedPlates, removeUnused: true)
        CATransaction.flush()
        XCTAssertFalse(isActuallyVisible(visibleGlass))
        XCTAssertTrue(
            isActuallyVisible(offscreenGlass),
            "Scrolling a culled native glass plate back into the viewport must restore it"
        )
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "scroll restored")

        host.update(plates: scrolledPlates, removeUnused: true)
        CATransaction.flush()
        XCTAssertTrue(isActuallyVisible(visibleGlass))
        XCTAssertFalse(isActuallyVisible(offscreenGlass))
        try assertGlassInstances(glasses, in: items, label: "scroll culled again")

        let header: CGFloat = 96
        let strongBlurOffset = scrolledPlates[0].rect.midY
            - ScrollEdgeBlur.startY(header: header) + 1
        host.updateScrollEdgeBlur(
            header: header,
            intensity: 1,
            offsetY: strongBlurOffset
        )
        CATransaction.flush()
        let visibleItem = try XCTUnwrap(items[visiblePlate.id])
        let preview = try assertIndependentGlassAndPreview(in: visibleItem, glass: visibleGlass)
        let previewLayer = try XCTUnwrap(visibleItem.scrollEdgeBlurTargetLayer)
        XCTAssertTrue(
            isActuallyVisible(visibleGlass),
            "Native glass must stay visible in the strongest scroll blur"
        )
        XCTAssertFalse(
            isActuallyVisible(offscreenGlass),
            "Strong scroll blur must keep fully offscreen native glass culled"
        )
        XCTAssertTrue(isActuallyVisible(preview))
        XCTAssertTrue(hasVisiblePreviewImage(in: preview))
        XCTAssertEqual(filterNames(on: previewLayer).filter { $0 == "plateEdge" }.count, 1)
        XCTAssertFalse(filterNames(on: visibleGlass.layer).contains("plateEdge"))
        XCTAssertTrue(
            visibleShapeLayers(in: previewLayer).isEmpty,
            "The sharp glass rim proxy must also fade out completely"
        )
        XCTAssertTrue(nativeContainers(in: host).isEmpty)

        host.updateScrollEdgeBlur(header: 0, intensity: 0)
        CATransaction.flush()
        XCTAssertEqual(visibleGlass.alphaValue, 1, accuracy: 0.001)
        XCTAssertTrue(isActuallyVisible(visibleGlass))
        XCTAssertFalse(isActuallyVisible(offscreenGlass))
        XCTAssertTrue(hasVisiblePreviewImage(in: preview))
        XCTAssertTrue(managedFilters(in: host).isEmpty)
        XCTAssertTrue(nativeContainers(in: host).isEmpty)

        fixture.depthGroup.update(progress: 0.58, edge: 1, header: 96, scale: 2)
        CATransaction.flush()
        XCTAssertTrue(
            managedFilters(in: host).isEmpty,
            "The parent depth edge must own the blur without per-plate host filters"
        )
        let depthFilters = (fixture.depthGroup.layer?.filters ?? []).compactMap {
            ($0 as? CIFilter)?.name
        }
        XCTAssertEqual(depthFilters.filter { $0 == "folderDepth" }.count, 1)
        XCTAssertTrue(nativeContainers(in: host).isEmpty)

        let sink = FolderDepthBackdropView.sinkTransform(progress: 0.58)
        host.applySinkTransform(sink.transform, progress: 0.58)
        fixture.depthGroup.update(progress: 0.58, edge: 1, header: 96, scale: 2)
        CATransaction.flush()
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "sunk")
        XCTAssertTrue(managedFilters(in: host).isEmpty)
        let afterSink = try renderedGlassCenter(visibleGlass, in: fixture.root)
        if !CATransform3DIsIdentity(sink.transform) {
            XCTAssertNotEqual(afterSink.y, afterScrollLayerCenter.y, accuracy: 0.05)
        }

        host.resetSinkTransform()
        CATransaction.flush()
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        try assertGlassInstances(glasses, in: items, label: "sink reset")
        XCTAssertTrue(managedFilters(in: host).isEmpty)
        let afterReset = glassCenter(visibleGlass, in: fixture.root)
        let afterResetLayerCenter = try renderedGlassCenter(visibleGlass, in: fixture.root)
        XCTAssertEqual(afterReset.x, afterScroll.x, accuracy: 0.05)
        XCTAssertEqual(afterReset.y, afterScroll.y, accuracy: 0.05)
        XCTAssertEqual(afterResetLayerCenter.x, afterScrollLayerCenter.x, accuracy: 0.05)
        XCTAssertEqual(afterResetLayerCenter.y, afterScrollLayerCenter.y, accuracy: 0.05)
    }

    func testHalfScreenQualityWholePlateSwitchComparisonBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["QL_NATIVE_GLASS_BENCH"] == "1" else {
            throw XCTSkip(
                "Set QL_NATIVE_GLASS_BENCH=1 to time the 4/24 half-screen whole-plate blur switch"
            )
        }
        let warmup = max(0, Int(environment["QL_NATIVE_GLASS_WARMUP"] ?? "") ?? 24)
        let iterations = max(1, Int(environment["QL_NATIVE_GLASS_ITERS"] ?? "") ?? 120)

        let defaults = UserDefaults.standard
        let preferences = DefaultsSnapshot(
            keys: [IconRenderQuality.defaultsKey, LaunchpadPanelMode.defaultsKey],
            defaults: defaults
        )
        defer { preferences.restore(defaults: defaults) }
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)

        for plateCount in [4, 24] {
            let off = try runBenchmark(
                visiblePlateCount: plateCount - 1,
                mode: .individualEdgeRadius,
                warmup: warmup,
                iterations: iterations
            )
            let on = try runBenchmark(
                visiblePlateCount: plateCount - 1,
                mode: .wholePlateScrollBlur,
                warmup: warmup,
                iterations: iterations
            )
            let offToOnRatio = on.medianMilliseconds > 0
                ? off.medianMilliseconds / on.medianMilliseconds
                : 0
            print(
                String(
                    format: "QL_HALF_SCREEN_BENCH folders=%d visible=%d invisible=1 wholePlateOff median=%.3fms p95=%.3fms wholePlateOn median=%.3fms p95=%.3fms offToOnRatio=%.2fx",
                    plateCount,
                    plateCount - 1,
                    off.medianMilliseconds,
                    off.p95Milliseconds,
                    on.medianMilliseconds,
                    on.p95Milliseconds,
                    offToOnRatio
                )
            )
        }
    }

    func testHalfScreenQualityFixedScrollSwitchComparisonBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["QL_NATIVE_GLASS_BENCH"] == "1" else {
            throw XCTSkip(
                "Set QL_NATIVE_GLASS_BENCH=1 to time the fixed-scroll 4/24 half-screen whole-plate blur switch"
            )
        }
        let warmup = max(0, Int(environment["QL_NATIVE_GLASS_WARMUP"] ?? "") ?? 24)
        let iterations = max(1, Int(environment["QL_NATIVE_GLASS_ITERS"] ?? "") ?? 120)

        let defaults = UserDefaults.standard
        let preferences = DefaultsSnapshot(
            keys: [IconRenderQuality.defaultsKey, LaunchpadPanelMode.defaultsKey],
            defaults: defaults
        )
        defer { preferences.restore(defaults: defaults) }
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)

        for plateCount in [4, 24] {
            let off = try runFixedScrollBenchmark(
                visiblePlateCount: plateCount - 1,
                mode: .individualEdgeRadius,
                warmup: warmup,
                iterations: iterations
            )
            let on = try runFixedScrollBenchmark(
                visiblePlateCount: plateCount - 1,
                mode: .wholePlateScrollBlur,
                warmup: warmup,
                iterations: iterations
            )
            let offToOnRatio = on.medianMilliseconds > 0
                ? off.medianMilliseconds / on.medianMilliseconds
                : 0
            print(
                String(
                    format: "QL_HALF_SCREEN_FIXED_BENCH folders=%d visible=%d invisible=1 wholePlateOff median=%.3fms p95=%.3fms wholePlateOn median=%.3fms p95=%.3fms offToOnRatio=%.2fx",
                    plateCount,
                    plateCount - 1,
                    off.medianMilliseconds,
                    off.p95Milliseconds,
                    on.medianMilliseconds,
                    on.p95Milliseconds,
                    offToOnRatio
                )
            )
        }
    }

    func testHalfScreenQualityFixedFolderTransitionCPUBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["QL_NATIVE_GLASS_BENCH"] == "1" else {
            throw XCTSkip(
                "Set QL_NATIVE_GLASS_BENCH=1 to time fixed-layout open/close folder transitions for 4/24 folders"
            )
        }
        let warmup = max(0, Int(environment["QL_NATIVE_GLASS_WARMUP"] ?? "") ?? 24)
        let iterations = max(1, Int(environment["QL_NATIVE_GLASS_ITERS"] ?? "") ?? 120)

        let defaults = UserDefaults.standard
        let preferences = DefaultsSnapshot(
            keys: [IconRenderQuality.defaultsKey, LaunchpadPanelMode.defaultsKey],
            defaults: defaults
        )
        defer { preferences.restore(defaults: defaults) }
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)

        for plateCount in [4, 24] {
            for direction in FolderTransitionDirection.allCases {
                let off = try runFixedFolderTransitionCPUBenchmark(
                    visiblePlateCount: plateCount - 1,
                    mode: .individualEdgeRadius,
                    direction: direction,
                    warmup: warmup,
                    iterations: iterations
                )
                let on = try runFixedFolderTransitionCPUBenchmark(
                    visiblePlateCount: plateCount - 1,
                    mode: .wholePlateScrollBlur,
                    direction: direction,
                    warmup: warmup,
                    iterations: iterations
                )
                let offToOnRatio = on.medianMilliseconds > 0
                    ? off.medianMilliseconds / on.medianMilliseconds
                    : 0
                print(
                    String(
                        format: "QL_HALF_SCREEN_FIXED_FOLDER_CPU_BENCH folders=%d visible=%d invisible=1 direction=%@ wholePlateOffCpuMedian=%.3fms p95=%.3fms wholePlateOnCpuMedian=%.3fms p95=%.3fms offToOnRatio=%.2fx",
                        plateCount,
                        plateCount - 1,
                        direction.rawValue,
                        off.medianMilliseconds,
                        off.p95Milliseconds,
                        on.medianMilliseconds,
                        on.p95Milliseconds,
                        offToOnRatio
                    )
                )
            }
        }
        print(
            "QL_HALF_SCREEN_FIXED_FOLDER_CPU_LIMIT CPU uses CLOCK_PROCESS_CPUTIME_ID around applySinkTransform, FolderDepthGroup.update, and CATransaction.flush. It excludes GPU, WindowServer, and deferred compositor work."
        )
    }

    private func runBenchmark(
        visiblePlateCount: Int,
        mode: BenchmarkMode,
        warmup: Int,
        iterations: Int
    ) throws -> TimingSummary {
        let fixture = makeFixture(
            visiblePlateCount: visiblePlateCount,
            includeFullyOffscreenPlate: true,
            usesWholePlateScrollBlur: mode.usesWholePlateScrollBlur,
            previewVisible: false
        )
        defer { closeFixture(fixture) }
        let host = fixture.host
        host.setGlassViewport(host.bounds)
        host.update(plates: fixture.plates, removeUnused: true)
        CATransaction.flush()

        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for iteration in -warmup..<iterations {
            let frame = abs(iteration) % 120
            let phase = Double(frame) / 120.0
            let progress = CGFloat(0.08 + 0.68 * (0.5 - 0.5 * cos(phase * 2 * .pi)))
            let intensity = CGFloat(0.35 + 0.65 * (0.5 - 0.5 * cos(phase * 2 * .pi)))
            let scroll = CGFloat(18 * (0.5 - 0.5 * cos(phase * 2 * .pi)))
            let viewportShift = CGFloat(24 * sin(phase * 2 * .pi))
            let sink = FolderDepthBackdropView.sinkTransform(progress: progress)

            let start = CFAbsoluteTimeGetCurrent()
            host.setGlassViewport(host.bounds.offsetBy(dx: 0, dy: viewportShift))
            fixture.depthGroup.update(
                progress: progress,
                edge: intensity,
                header: 96,
                scale: 1
            )
            host.updateScrollEdgeBlur(
                header: 96,
                intensity: intensity,
                offsetY: scroll
            )
            host.applySinkTransform(sink.transform, progress: progress)
            host.update(plates: fixture.plates, removeUnused: true)
            CATransaction.flush()
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            if iteration >= 0 {
                samples.append(elapsed)
            }
        }

        let items = try itemsByPlateID(host: host, plates: fixture.plates)
        let glasses = try snapshotGlassInstances(items: items)
        let offscreenPlate = try XCTUnwrap(fixture.plates.last)
        let offscreenGlass = try XCTUnwrap(glasses[offscreenPlate.id])
        XCTAssertFalse(
            isActuallyVisible(offscreenGlass),
            "Benchmark must include a fully invisible plate that stops rendering"
        )
        XCTAssertTrue(nativeContainers(in: host).isEmpty)
        let parentFilters = (fixture.depthGroup.layer?.filters ?? []).compactMap {
            ($0 as? CIFilter)?.name
        }
        XCTAssertEqual(parentFilters.filter { $0 == "folderDepth" }.count, 1)

        let plateEdgeCount = filters(in: host, names: ["plateEdge"]).count
        let individualEdgeCount = filters(in: host, names: ["scrollEdgeBlur"]).count
        switch mode {
        case .individualEdgeRadius:
            XCTAssertGreaterThan(individualEdgeCount, 0)
            XCTAssertEqual(plateEdgeCount, 0)
        case .wholePlateScrollBlur:
            XCTAssertGreaterThan(plateEdgeCount, 0)
            XCTAssertEqual(individualEdgeCount, 0)
        }
        return summarize(samples)
    }

    private func runFixedScrollBenchmark(
        visiblePlateCount: Int,
        mode: BenchmarkMode,
        warmup: Int,
        iterations: Int
    ) throws -> TimingSummary {
        let fixture = makeFixture(
            visiblePlateCount: visiblePlateCount,
            includeFullyOffscreenPlate: true,
            usesWholePlateScrollBlur: mode.usesWholePlateScrollBlur,
            previewVisible: false
        )
        defer { closeFixture(fixture) }
        let host = fixture.host
        host.setGlassViewport(host.bounds)
        host.update(plates: fixture.plates, removeUnused: true)
        CATransaction.flush()

        let fixedHeader: CGFloat = 96
        let fixedIntensity: CGFloat = 1
        let fixedOffsetY: CGFloat = 0
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for iteration in -warmup..<iterations {
            host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)
            CATransaction.flush()

            let start = CFAbsoluteTimeGetCurrent()
            host.updateScrollEdgeBlur(
                header: fixedHeader,
                intensity: fixedIntensity,
                offsetY: fixedOffsetY
            )
            CATransaction.flush()
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            if iteration >= 0 {
                samples.append(elapsed)
            }
        }

        let items = try itemsByPlateID(host: host, plates: fixture.plates)
        let glasses = try snapshotGlassInstances(items: items)
        let offscreenPlate = try XCTUnwrap(fixture.plates.last)
        let offscreenGlass = try XCTUnwrap(glasses[offscreenPlate.id])
        XCTAssertFalse(
            isActuallyVisible(offscreenGlass),
            "Fixed-scroll benchmark must keep the fully offscreen plate culled"
        )
        XCTAssertTrue(nativeContainers(in: host).isEmpty)

        let plateEdgeCount = filters(in: host, names: ["plateEdge"]).count
        let individualEdgeCount = filters(in: host, names: ["scrollEdgeBlur"]).count
        switch mode {
        case .individualEdgeRadius:
            XCTAssertGreaterThan(individualEdgeCount, 0)
            XCTAssertEqual(plateEdgeCount, 0)
        case .wholePlateScrollBlur:
            XCTAssertGreaterThan(plateEdgeCount, 0)
            XCTAssertEqual(individualEdgeCount, 0)
        }
        return summarize(samples)
    }

    private func runFixedFolderTransitionCPUBenchmark(
        visiblePlateCount: Int,
        mode: BenchmarkMode,
        direction: FolderTransitionDirection,
        warmup: Int,
        iterations: Int
    ) throws -> TimingSummary {
        let fixture = makeFixture(
            visiblePlateCount: visiblePlateCount,
            includeFullyOffscreenPlate: true,
            usesWholePlateScrollBlur: mode.usesWholePlateScrollBlur,
            previewVisible: false
        )
        defer { closeFixture(fixture) }
        let host = fixture.host
        host.setGlassViewport(host.bounds)
        host.update(plates: fixture.plates, removeUnused: true)
        host.updateScrollEdgeBlur(header: 96, intensity: 1, offsetY: 0)
        CATransaction.flush()

        for frame in 0..<warmup {
            let phase = warmup > 1 ? CGFloat(frame) / CGFloat(warmup - 1) : 1
            applyFolderTransition(
                progress: direction.progress(at: phase),
                fixture: fixture
            )
        }

        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for frame in 0..<iterations {
            let phase = iterations > 1 ? CGFloat(frame) / CGFloat(iterations - 1) : 1
            let progress = direction.progress(at: phase)
            let start = processCPUTimeSeconds()
            applyFolderTransition(progress: progress, fixture: fixture)
            let elapsed = processCPUTimeSeconds() - start
            samples.append(elapsed)
        }

        let items = try itemsByPlateID(host: host, plates: fixture.plates)
        let glasses = try snapshotGlassInstances(items: items)
        let offscreenPlate = try XCTUnwrap(fixture.plates.last)
        let offscreenGlass = try XCTUnwrap(glasses[offscreenPlate.id])
        XCTAssertFalse(
            isActuallyVisible(offscreenGlass),
            "Fixed-folder benchmark must keep the fully offscreen plate culled"
        )
        XCTAssertTrue(nativeContainers(in: host).isEmpty)

        let parentFilters = (fixture.depthGroup.layer?.filters ?? []).compactMap {
            ($0 as? CIFilter)?.name
        }
        XCTAssertEqual(
            parentFilters.filter { $0 == "folderDepth" }.count,
            direction == .open ? 1 : 0
        )

        let plateEdgeCount = filters(in: host, names: ["plateEdge"]).count
        let individualEdgeCount = filters(in: host, names: ["scrollEdgeBlur"]).count
        switch mode {
        case .individualEdgeRadius:
            XCTAssertGreaterThan(individualEdgeCount, 0)
            XCTAssertEqual(plateEdgeCount, 0)
        case .wholePlateScrollBlur:
            XCTAssertGreaterThan(plateEdgeCount, 0)
            XCTAssertEqual(individualEdgeCount, 0)
        }
        return summarize(samples)
    }

    private func applyFolderTransition(
        progress: CGFloat,
        fixture: Fixture
    ) {
        let sink = FolderDepthBackdropView.sinkTransform(progress: progress)
        fixture.depthGroup.update(
            progress: progress,
            edge: 0,
            header: 96,
            scale: 2
        )
        fixture.host.applySinkTransform(sink.transform, progress: progress)
        CATransaction.flush()
    }
}
