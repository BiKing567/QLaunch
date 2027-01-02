import AppKit
import CoreImage
import Metal
import QuartzCore
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class PlatePerformanceTests: XCTestCase {
    private func makePlate(
        id: String,
        rect: CGRect,
        members: [AppInfo] = [],
        previewVisible: Bool = false,
        iconSize: CGFloat = 128,
        alpha: Float = 1,
        isIsolated: Bool = false
    ) -> FolderPlateModel {
        FolderPlateModel(
            id: id,
            rect: rect,
            alpha: alpha,
            members: members,
            previewVisible: previewVisible,
            iconSize: iconSize,
            isIsolated: isIsolated
        )
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func filters(named name: String, on layer: CALayer?) -> [CIFilter] {
        (layer?.filters ?? []).compactMap { $0 as? CIFilter }.filter { $0.name == name }
    }

    private func radius(of filter: CIFilter?) -> CGFloat? {
        (filter?.value(forKey: kCIInputRadiusKey) as? NSNumber).map { CGFloat($0.doubleValue) }
    }

    private func earlyOpenPlates(
        from plates: [FolderPlateModel],
        bounds: CGRect,
        progress: CGFloat,
        excluding excludedID: String,
        reusesExistingPresentation: Bool = false
    ) -> [FolderPlateModel] {
        let local = min(max(progress, 0), 1)
        let recede = 1 - 0.09 * local
        let iconScale = 1 - 0.05 * local
        let alpha = Float(max(0, 1 - local / 0.22))
        return plates.compactMap { plate in
            guard plate.id != excludedID else { return nil }
            let center = CGPoint(
                x: bounds.midX + (plate.rect.midX - bounds.midX) * recede,
                y: bounds.midY + (plate.rect.midY - bounds.midY) * recede
            )
            let width = plate.rect.width * iconScale
            let height = plate.rect.height * iconScale
            return FolderPlateModel(
                id: plate.id,
                rect: CGRect(
                    x: center.x - width * 0.5,
                    y: center.y - height * 0.5,
                    width: width,
                    height: height
                ),
                alpha: plate.alpha * alpha,
                members: plate.members,
                previewVisible: plate.previewVisible,
                iconSize: plate.iconSize * iconScale,
                reusesExistingPresentation: reusesExistingPresentation
            )
        }
    }

    @MainActor
    func testMultiFolderNativeGlassRepeatedFrameKeepsSingleHostFilterAndCleanPlates() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 900, height: 640))
        host.usesNativeGlassBlur = true
        host.usesIndividualDepthBlur = false

        let plates = (0..<16).map { index in
            makePlate(
                id: "folder-\(index)",
                rect: CGRect(
                    x: 32 + CGFloat(index % 6) * 140,
                    y: 32 + CGFloat(index / 6) * 140,
                    width: 104,
                    height: 104
                )
            )
        }
        host.update(plates: plates, removeUnused: true)
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        host.applySinkTransform(CATransform3DIdentity, progress: 0.5)

        let items = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        XCTAssertEqual(items.count, 16)
        for item in items {
            XCTAssertTrue(filters(named: "plateDepthBlur", on: item.layer).isEmpty)
            XCTAssertTrue(filters(named: "plateDepthBlur", on: item.scrollEdgeBlurTargetLayer).isEmpty)
            XCTAssertTrue(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).isEmpty)
            for layer in item.depthBlurTargetLayers {
                XCTAssertTrue(filters(named: "plateDepthBlur", on: layer).isEmpty)
            }
        }

        let hostFilteredLayers = allSubviews(of: host).compactMap { view -> (CALayer, CIFilter)? in
            guard let filter = filters(named: "hostGlassBlur", on: view.layer).first else { return nil }
            return (view.layer!, filter)
        }
        XCTAssertEqual(hostFilteredLayers.count, 1)
        XCTAssertEqual(radius(of: hostFilteredLayers.first?.1) ?? -1, 8.0, accuracy: 0.001)

        // Repeated frames must not stack filters or mutate plate geometry.
        for step in 1...12 {
            host.update(plates: plates, removeUnused: true)
            host.updateScrollEdgeBlur(
                header: 86,
                intensity: CGFloat(step % 2),
                offsetY: CGFloat(step) * 0.25
            )
            host.applySinkTransform(CATransform3DIdentity, progress: CGFloat(step) / 12)
        }

        XCTAssertEqual(
            allSubviews(of: host).filter { !filters(named: "hostGlassBlur", on: $0.layer).isEmpty }.count,
            1
        )
        for item in items {
            for layer in item.depthBlurTargetLayers {
                XCTAssertEqual(filters(named: "plateDepthBlur", on: layer).count, 0)
            }
            XCTAssertEqual(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).count, 0)
        }
        let finalHostRadius = allSubviews(of: host)
            .compactMap { filters(named: "hostGlassBlur", on: $0.layer).first }
            .first
        XCTAssertEqual(radius(of: finalHostRadius) ?? -1, 16.0, accuracy: 0.001)

        host.resetSinkTransform()
        XCTAssertNil(allSubviews(of: host).first { $0.layer?.filters != nil }?.layer?.filters)
    }

    @MainActor
    func testMultiFolderIndividualDepthUpdateAppliesOneFilterPerTargetAndClears() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 900, height: 640))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true

        let plates = (0..<12).map { index in
            makePlate(
                id: "folder-\(index)",
                rect: CGRect(
                    x: 40 + CGFloat(index % 4) * 180,
                    y: 40 + CGFloat(index / 4) * 180,
                    width: 104,
                    height: 104
                )
            )
        }
        host.update(plates: plates, removeUnused: true)
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        host.applySinkTransform(CATransform3DIdentity, progress: 0.5)

        let items = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        XCTAssertEqual(items.count, 12)
        for item in items {
            let glass = try XCTUnwrap(item.subviews.compactMap { $0 as? NSGlassEffectView }.first)
            XCTAssertFalse(glass.isHidden)
            XCTAssertEqual(glass.frame, item.bounds)
            for layer in item.depthBlurTargetLayers {
                let depthFilters = filters(named: "plateDepthBlur", on: layer)
                XCTAssertEqual(depthFilters.count, 1)
                XCTAssertEqual(radius(of: depthFilters.first) ?? -1, 4.25, accuracy: 0.001)
            }
            let expectedEdge = ScrollEdgeBlur.radius(
                at: item.frame.midY,
                header: 86,
                intensity: 1
            ) * 0.5
            let edgeFilter = filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).first
            if expectedEdge > 0.1 {
                XCTAssertEqual(
                    radius(of: edgeFilter) ?? -1,
                    expectedEdge,
                    accuracy: 0.001
                )
            } else {
                XCTAssertNil(edgeFilter)
            }
        }

        // Same frame values repeated must reuse the existing filter instances.
        let before = items.map { item in
            item.depthBlurTargetLayers.map { layer in
                filters(named: "plateDepthBlur", on: layer).first.map { ObjectIdentifier($0) }
            }
        }
        for _ in 0..<8 {
            host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
            host.update(plates: plates, removeUnused: true)
            host.applySinkTransform(CATransform3DIdentity, progress: 0.5)
        }
        for (itemIndex, item) in items.enumerated() {
            for (layerIndex, layer) in item.depthBlurTargetLayers.enumerated() {
                let depthFilters = filters(named: "plateDepthBlur", on: layer)
                XCTAssertEqual(depthFilters.count, 1)
                XCTAssertEqual(
                    depthFilters.first.map { ObjectIdentifier($0) },
                    before[itemIndex][layerIndex]
                )
            }
        }

        host.resetSinkTransform()
        for item in items {
            for layer in item.depthBlurTargetLayers {
                XCTAssertTrue(filters(named: "plateDepthBlur", on: layer).isEmpty)
            }
            let glass = try XCTUnwrap(item.subviews.compactMap { $0 as? NSGlassEffectView }.first)
            XCTAssertFalse(glass.isHidden)
            XCTAssertEqual(glass.frame, item.bounds)
        }
        host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)
        for item in items {
            XCTAssertTrue(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).isEmpty)
        }
    }

    @MainActor
    func testIndexedFilterRadiusUpdatesCorrectlyAfterSiblingRemoval() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 600, height: 420))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true

        let plates = (0..<4).map { index in
            makePlate(
                id: "folder-\(index)",
                rect: CGRect(x: 24 + CGFloat(index) * 132, y: 36, width: 104, height: 104)
            )
        }
        host.update(plates: plates, removeUnused: true)
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        host.applySinkTransform(CATransform3DIdentity, progress: 0.25)

        let items = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        XCTAssertEqual(items.count, 4)

        func assertDepthRadius(_ expectedPointRadius: CGFloat, file: StaticString = #filePath, line: UInt = #line) throws {
            for item in items {
                let layers = item.depthBlurTargetLayers
                XCTAssertEqual(layers.count, 2, file: file, line: line)
                for layer in layers {
                    let matches = filters(named: "plateDepthBlur", on: layer)
                    XCTAssertEqual(matches.count, 1, file: file, line: line)
                    XCTAssertEqual(
                        radius(of: matches.first) ?? -1,
                        expectedPointRadius,
                        accuracy: 0.001,
                        file: file,
                        line: line
                    )
                }
            }
        }

        try assertDepthRadius(8.5 * 0.25)
        let initialContentFilterIDs = items.map { item in
            filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).first.map { ObjectIdentifier($0) }
        }
        for item in items {
            XCTAssertEqual(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).count, 1)
        }

        // Updating the cached index must write through to the attached filter.
        host.applySinkTransform(CATransform3DIdentity, progress: 0.75)
        try assertDepthRadius(8.5 * 0.75)
        for (index, item) in items.enumerated() {
            XCTAssertEqual(
                filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).first.map { ObjectIdentifier($0) },
                initialContentFilterIDs[index]
            )
        }

        // Removing scroll-edge blur shifts plateDepthBlur from index 1 to 0 on
        // the shared content layer. The cached slot must re-resolve and keep
        // updating the correct filter.
        host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)
        for item in items {
            XCTAssertTrue(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).isEmpty)
        }
        host.applySinkTransform(CATransform3DIdentity, progress: 0.5)
        try assertDepthRadius(8.5 * 0.5)

        // Re-adding scroll-edge blur appends at index 1; both filters must update independently.
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        host.applySinkTransform(CATransform3DIdentity, progress: 0.3)
        try assertDepthRadius(8.5 * 0.3)
        for item in items {
            let contentFilters = item.scrollEdgeBlurTargetLayer
            XCTAssertEqual(filters(named: "scrollEdgeBlur", on: contentFilters).count, 1)
            let scrollFilter = try XCTUnwrap(filters(named: "scrollEdgeBlur", on: contentFilters).first)
            XCTAssertEqual(
                radius(of: scrollFilter) ?? -1,
                ScrollEdgeBlur.radius(at: item.frame.midY, header: 86, intensity: 1) * 0.7,
                accuracy: 0.001
            )
        }

        host.resetSinkTransform()
        host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)
        for item in items {
            for layer in item.depthBlurTargetLayers {
                XCTAssertTrue(filters(named: "plateDepthBlur", on: layer).isEmpty)
            }
            XCTAssertTrue(filters(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer).isEmpty)
        }
    }

    // MARK: - Release benchmark

    private struct PerfStats {
        let count: Int
        let medianMs: Double
        let p95Ms: Double
        let p99Ms: Double
        let maxMs: Double
        let meanMs: Double

        init(samples: [Double]) {
            let sorted = samples.sorted()
            count = sorted.count
            func percentile(_ p: Double) -> Double {
                guard !sorted.isEmpty else { return 0 }
                let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
                return sorted[index]
            }
            medianMs = percentile(0.5)
            p95Ms = percentile(0.95)
            p99Ms = percentile(0.99)
            maxMs = sorted.last ?? 0
            meanMs = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
        }
    }

    private func measure(
        scenario: String,
        warmup: Int,
        iterations: Int,
        outputDirectory: String?,
        prepare: (Int) -> Void = { _ in },
        body: (Int) -> Void
    ) {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for index in 0..<max(0, warmup) {
            let sampleIndex = -1 - index
            autoreleasepool {
                prepare(sampleIndex)
                body(sampleIndex)
            }
        }
        for index in 0..<iterations {
            autoreleasepool { prepare(index) }
            let start = DispatchTime.now().uptimeNanoseconds
            autoreleasepool { body(index) }
            let end = DispatchTime.now().uptimeNanoseconds
            samples.append(Double(end &- start) / 1_000_000)
        }
        let stats = PerfStats(samples: samples)
        print(String(
            format: "PLATE_PERF scenario=%@ samples=%d warmup=%d median_ms=%.6f p95_ms=%.6f p99_ms=%.6f max_ms=%.6f mean_ms=%.6f",
            scenario,
            stats.count,
            warmup,
            stats.medianMs,
            stats.p95Ms,
            stats.p99Ms,
            stats.maxMs,
            stats.meanMs
        ))
        if let outputDirectory {
            let url = URL(fileURLWithPath: outputDirectory)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var csv = "iteration,milliseconds\n"
            for (index, sample) in samples.enumerated() {
                csv += "\(index),\(String(format: "%.6f", sample))\n"
            }
            try? csv.write(
                to: url.appendingPathComponent("\(scenario).csv"),
                atomically: true,
                encoding: .utf8
            )
        }
        XCTAssertGreaterThan(stats.count, 0)
        XCTAssertGreaterThan(stats.medianMs, 0)
    }

    @MainActor
    private func makeBenchmarkFixture(
        folderCount: Int,
        folderWidth: CGFloat = 104
    ) throws -> (
        window: NSWindow,
        container: NSView,
        host: FolderGlassHostView,
        plates: [FolderPlateModel],
        appLookup: [String: AppInfo],
        appearanceName: String
    ) {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = NSWindow(
            contentRect: bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))

        let container = NSView(frame: bounds)
        let host = FolderGlassHostView(frame: bounds)
        container.addSubview(host)
        window.contentView = container
        container.layoutSubtreeIfNeeded()

        let appearanceName = host.effectiveAppearance.name.rawValue
        let appURLs = [
            "/System/Applications/Calculator.app",
            "/System/Applications/Calendar.app",
            "/System/Applications/Notes.app",
            "/System/Applications/Reminders.app",
            "/System/Applications/Maps.app",
            "/System/Applications/Preview.app",
            "/System/Applications/Music.app",
            "/System/Applications/TextEdit.app",
            "/System/Applications/Utilities/Terminal.app"
        ].map { URL(fileURLWithPath: $0) }

        // Prime the shared icon cache once, matching steady-state production
        // frames where every folder's 3×3 thumbnails are already available.
        for (slot, url) in appURLs.enumerated() {
            let app = AppInfo(
                id: "perf.icon.\(slot)",
                name: "Perf Icon \(slot)",
                url: url,
                bundleIdentifier: "com.perf.icon.\(slot)"
            )
            _ = AppIconImageProvider.shared.cgImage(
                for: app,
                appearanceName: appearanceName,
                allowCreate: true
            )
        }

        var apps: [AppInfo] = []
        apps.reserveCapacity(folderCount * FolderPreviewLayout.capacity)
        for folder in 0..<folderCount {
            for slot in 0..<FolderPreviewLayout.capacity {
                let url = appURLs[slot % appURLs.count]
                apps.append(AppInfo(
                    id: "perf.folder.\(folder).app.\(slot)",
                    name: "Folder \(folder) App \(slot)",
                    url: url,
                    bundleIdentifier: "com.perf.folder.\(folder).app.\(slot)"
                ))
            }
        }
        var appLookup: [String: AppInfo] = [:]
        appLookup.reserveCapacity(apps.count)
        for app in apps { appLookup[app.id] = app }

        let columns = 8
        let plates = (0..<folderCount).map { index -> FolderPlateModel in
            let base = apps[index * FolderPreviewLayout.capacity..<(index + 1) * FolderPreviewLayout.capacity]
            let rect = CGRect(
                x: 48 + CGFloat(index % columns) * (folderWidth + 112),
                y: 48 + CGFloat(index / columns) * (folderWidth + 92),
                width: folderWidth,
                height: folderWidth
            )
            return FolderPlateModel(
                id: "folder-\(index)",
                rect: rect,
                alpha: 1,
                members: Array(base),
                previewVisible: true,
                iconSize: 128
            )
        }
        return (window, container, host, plates, appLookup, appearanceName)
    }

    @MainActor
    func testMultiFolderPreviewOpenFadeKeepsNonTargetReadyAndRestores() throws {
        let folderCount = 16
        let fixture = try makeBenchmarkFixture(folderCount: folderCount)
        defer { fixture.window.contentView = nil; fixture.window.close() }
        let host = fixture.host
        let basePlates = fixture.plates
        let targetID = try XCTUnwrap(basePlates.first?.id)
        let nonTargetPlates = basePlates.filter { $0.id != targetID }

        host.usesNativeGlassBlur = true
        host.update(plates: basePlates, removeUnused: true)
        for _ in 0..<20 {
            host.update(plates: basePlates, removeUnused: true)
        }
        XCTAssertTrue(
            basePlates.allSatisfy { host.hasReadyPreviews(for: $0.id) },
            "Primed benchmark members must produce ready folder previews"
        )

        let initialItems = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        var itemByID: [String: FolderGlassPlateItemView] = [:]
        for plate in basePlates {
            let matches = initialItems.filter {
                $0.frame == plate.rect
                    && Set($0.previewImages().keys) == Set(plate.members.map(\.id))
            }
            XCTAssertEqual(matches.count, 1, "Each folder must own its real member preview")
            if let item = matches.first {
                itemByID[plate.id] = item
            }
        }
        XCTAssertEqual(itemByID.count, folderCount)
        host.setPlateHidden(true, for: targetID)

        let earlyProgress: CGFloat = 0.10
        let earlyPlates = earlyOpenPlates(
            from: basePlates,
            bounds: host.bounds,
            progress: earlyProgress,
            excluding: targetID,
            reusesExistingPresentation: true
        )
        host.update(plates: earlyPlates, removeUnused: true)

        let baseByID = Dictionary(uniqueKeysWithValues: basePlates.map { ($0.id, $0) })
        XCTAssertEqual(earlyPlates.count, folderCount - 1)
        XCTAssertTrue(try XCTUnwrap(itemByID[targetID]).isHidden)
        for plate in earlyPlates {
            let base = try XCTUnwrap(baseByID[plate.id])
            let item = try XCTUnwrap(itemByID[plate.id])
            let layer = try XCTUnwrap(item.layer)
            let expectedScale = plate.rect.width / base.rect.width
            let expectedTransformDX = plate.rect.minX - base.rect.minX
                + (expectedScale - 1) * layer.anchorPoint.x * base.rect.width
            let expectedTransformDY = plate.rect.minY - base.rect.minY
                + (expectedScale - 1) * layer.anchorPoint.y * base.rect.height

            XCTAssertFalse(item.isHidden, "\(plate.id) must remain visible during the early fade")
            XCTAssertEqual(item.frame, base.rect, "The fast path must reuse the base view frame")
            XCTAssertEqual(layer.transform.m11, expectedScale, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m22, expectedScale, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m12, 0, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m21, 0, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m41, expectedTransformDX, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m42, expectedTransformDY, accuracy: 0.0001)
            XCTAssertGreaterThan(abs(layer.transform.m11 - 1), 0.0001)
            XCTAssertEqual(layer.frame.minX, plate.rect.minX, accuracy: 0.001)
            XCTAssertEqual(layer.frame.minY, plate.rect.minY, accuracy: 0.001)
            XCTAssertEqual(layer.frame.width, plate.rect.width, accuracy: 0.001)
            XCTAssertEqual(layer.frame.height, plate.rect.height, accuracy: 0.001)
            XCTAssertEqual(layer.opacity, plate.alpha, accuracy: 0.001)
            XCTAssertEqual(item.previewPresentationFrame, item.bounds)
            XCTAssertTrue(item.hasReadyPreviews, "\(plate.id) lost its preview during the early fade")
            XCTAssertTrue(host.hasReadyPreviews(for: plate.id))
            XCTAssertEqual(
                Set(item.previewImages().keys),
                Set(plate.members.map(\.id)),
                "\(plate.id) must retain all real member previews"
            )
        }

        host.update(
            plates: earlyOpenPlates(
                from: basePlates,
                bounds: host.bounds,
                progress: 0.22,
                excluding: targetID
            ),
            removeUnused: true
        )
        for plate in basePlates {
            XCTAssertTrue(try XCTUnwrap(itemByID[plate.id]).isHidden)
        }

        host.update(plates: basePlates, removeUnused: true)
        XCTAssertEqual(nonTargetPlates.count, folderCount - 1)
        for plate in basePlates {
            let item = try XCTUnwrap(itemByID[plate.id])
            let layer = try XCTUnwrap(item.layer)
            XCTAssertFalse(item.isHidden, "\(plate.id) did not restore after the opening fade")
            XCTAssertEqual(item.alphaValue, 1, accuracy: 0.001)
            XCTAssertEqual(item.frame, plate.rect)
            XCTAssertEqual(layer.opacity, 1, accuracy: 0.001)
            XCTAssertEqual(layer.transform.m11, 1, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m22, 1, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m41, 0, accuracy: 0.0001)
            XCTAssertEqual(layer.transform.m42, 0, accuracy: 0.0001)
            XCTAssertEqual(item.previewPresentationFrame, item.bounds)
            XCTAssertTrue(item.hasReadyPreviews, "\(plate.id) preview did not restore")
            XCTAssertTrue(host.hasReadyPreviews(for: plate.id))
            XCTAssertEqual(Set(item.previewImages().keys), Set(plate.members.map(\.id)))
        }
    }

    @MainActor
    func testPlatePerformanceBenchmark() throws {
        guard ProcessInfo.processInfo.environment["QL_PERF_RUN"] == "1" else {
            throw XCTSkip("Set QL_PERF_RUN=1 to run the Release benchmark")
        }
        let env = ProcessInfo.processInfo.environment
        let iterations = Int(env["QL_PERF_ITERS"] ?? "") ?? 300
        let warmup = Int(env["QL_PERF_WARMUP"] ?? "") ?? 60
        let outputDirectory = env["QL_PERF_OUT_DIR"]

        let folderCount = 24
        let fixture = try makeBenchmarkFixture(folderCount: folderCount)
        defer { fixture.window.contentView = nil; fixture.window.close() }
        let host = fixture.host
        let basePlates = fixture.plates
        let appLookup = fixture.appLookup
        let bounds = host.bounds

        // Scenario 1: full-screen native glass root scroll with many folders.
        // Each frame updates the background folder plates and the scroll-edge
        // blur band, matching updateFolderPlates in the real renderer.
        host.usesNativeGlassBlur = true
        host.usesIndividualDepthBlur = false
        host.update(plates: basePlates, removeUnused: true)
        // Ensure the 3×3 composites are generated before measuring.
        for _ in 0..<20 {
            host.update(plates: basePlates, removeUnused: true)
        }
        try XCTSkipIf(
            basePlates.contains { !host.hasReadyPreviews(for: $0.id) },
            "Folder preview composites were not ready"
        )

        measure(
            scenario: "nativeGlassRootScroll24",
            warmup: warmup,
            iterations: iterations,
            outputDirectory: outputDirectory
        ) { index in
            let phase = index < 0 ? 0 : Double(index) / 180.0
            let intensity = CGFloat(0.25 + 0.75 * (0.5 - 0.5 * cos(phase * 2 * .pi)))
            let scroll = CGFloat(0.5 - 0.5 * cos(phase * 2 * .pi)) * 24
            host.updateScrollEdgeBlur(header: 86, intensity: intensity, offsetY: scroll)
            host.update(plates: basePlates, removeUnused: true)
        }

        // Scenario 2: full-screen folder open/close morph. Background folder
        // plates recede toward the center while the shared sink transform and
        // native host blur animate every frame.
        measure(
            scenario: "nativeGlassFolderMorph24",
            warmup: warmup,
            iterations: iterations,
            outputDirectory: outputDirectory
        ) { index in
            let frame = index < 0 ? 0 : index
            let progress = CGFloat(0.5 - 0.5 * cos(Double(frame) / 90.0 * 2 * .pi))
            let recede = 1 - 0.09 * progress
            let scale = 1 - 0.05 * progress
            let alpha = Float(max(0, 1 - progress / 0.22))
            let sink = FolderDepthBackdropView.sinkTransform(progress: progress)
            let transformed = basePlates.map { plate -> FolderPlateModel in
                let newCenter = CGPoint(
                    x: bounds.midX + (plate.rect.midX - bounds.midX) * recede,
                    y: bounds.midY + (plate.rect.midY - bounds.midY) * recede
                )
                let width = plate.rect.width * scale
                let height = plate.rect.height * scale
                let members = plate.members.compactMap { appLookup[$0.id] }
                return FolderPlateModel(
                    id: plate.id,
                    rect: CGRect(
                        x: newCenter.x - width * 0.5,
                        y: newCenter.y - height * 0.5,
                        width: width,
                        height: height
                    ),
                    alpha: plate.alpha * alpha,
                    members: members,
                    previewVisible: true,
                    iconSize: plate.iconSize * scale
                )
            }
            host.applySinkTransform(sink.transform, progress: progress)
            host.update(plates: transformed, removeUnused: true)
        }

        // Scenario 3: half-screen individual depth blur over many background
        // folders. The depth and scroll-edge filters both animate per frame.
        host.resetSinkTransform()
        host.usesIndividualDepthBlur = true
        host.usesNativeGlassBlur = false
        host.update(plates: basePlates, removeUnused: true)
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        measure(
            scenario: "halfScreenDepthMorph24",
            warmup: warmup,
            iterations: iterations,
            outputDirectory: outputDirectory
        ) { index in
            let frame = index < 0 ? 0 : index
            let progress = CGFloat(0.5 - 0.5 * cos(Double(frame) / 90.0 * 2 * .pi))
            let intensity = CGFloat(0.4 + 0.6 * (0.5 - 0.5 * cos(Double(frame) / 70.0 * 2 * .pi)))
            let scroll = CGFloat(0.5 - 0.5 * cos(Double(frame) / 70.0 * 2 * .pi)) * 18
            let sink = FolderDepthBackdropView.sinkTransform(progress: progress)
            host.updateScrollEdgeBlur(header: 86, intensity: intensity, offsetY: scroll)
            host.update(plates: basePlates, removeUnused: true)
            host.applySinkTransform(sink.transform, progress: progress)
        }
        host.resetSinkTransform()
    }

    @MainActor
    func testMultiFolderPreviewOpenFadeAndRestoreBenchmark() throws {
        guard ProcessInfo.processInfo.environment["QL_PERF_RUN"] == "1" else {
            throw XCTSkip("Set QL_PERF_RUN=1 to run the Release benchmark")
        }
        let env = ProcessInfo.processInfo.environment
        let iterations = Int(env["QL_PERF_ITERS"] ?? "") ?? 300
        let warmup = Int(env["QL_PERF_WARMUP"] ?? "") ?? 60
        let outputDirectory = env["QL_PERF_OUT_DIR"]

        let folderCount = 24
        let fixture = try makeBenchmarkFixture(folderCount: folderCount)
        defer { fixture.window.contentView = nil; fixture.window.close() }
        let host = fixture.host
        let basePlates = fixture.plates
        let targetID = try XCTUnwrap(basePlates.first?.id)

        host.usesNativeGlassBlur = true
        host.update(plates: basePlates, removeUnused: true)
        for _ in 0..<20 {
            host.update(plates: basePlates, removeUnused: true)
        }
        try XCTSkipIf(
            basePlates.contains { !host.hasReadyPreviews(for: $0.id) },
            "Folder preview composites were not ready"
        )

        let phases = 20
        let progressByPhase = (0..<phases).map { phase in
            0.01 + 0.19 * CGFloat(phase) / CGFloat(phases - 1)
        }
        let fullUpdateFrames = progressByPhase.map { progress in
            earlyOpenPlates(
                from: basePlates,
                bounds: host.bounds,
                progress: progress,
                excluding: targetID,
                reusesExistingPresentation: false
            )
        }
        let reusableFrames = progressByPhase.map { progress in
            earlyOpenPlates(
                from: basePlates,
                bounds: host.bounds,
                progress: progress,
                excluding: targetID,
                reusesExistingPresentation: true
            )
        }
        let prepareBaseline: (Int) -> Void = { _ in
            host.update(plates: basePlates, removeUnused: true)
            host.setPlateHidden(true, for: targetID)
        }
        let phaseIndex: (Int) -> Int = { index in
            (index < 0 ? -index - 1 : index) % phases
        }

        measure(
            scenario: "nativeGlassFolderPreviewOpenFadeFullUpdate24",
            warmup: warmup,
            iterations: iterations,
            outputDirectory: outputDirectory,
            prepare: prepareBaseline
        ) { index in
            host.update(
                plates: fullUpdateFrames[phaseIndex(index)],
                removeUnused: true
            )
        }
        measure(
            scenario: "nativeGlassFolderPreviewOpenFadeReusable24",
            warmup: warmup,
            iterations: iterations,
            outputDirectory: outputDirectory,
            prepare: prepareBaseline
        ) { index in
            host.update(
                plates: reusableFrames[phaseIndex(index)],
                removeUnused: true
            )
        }

        host.update(plates: basePlates, removeUnused: true)
        XCTAssertTrue(basePlates.allSatisfy { host.hasReadyPreviews(for: $0.id) })
    }
}
