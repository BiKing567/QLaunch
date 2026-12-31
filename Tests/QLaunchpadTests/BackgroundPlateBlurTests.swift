import AppKit
import Metal
import QuartzCore
import XCTest

@testable import QLaunchpad

final class BackgroundPlateBlurTests: XCTestCase {
    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func filter(named name: String, on layer: CALayer?) -> CIFilter? {
        layer?.filters?.compactMap { $0 as? CIFilter }.first { $0.name == name }
    }

    private func radius(of filter: CIFilter?) -> CGFloat? {
        guard let value = (filter?.value(forKey: kCIInputRadiusKey) as? NSNumber)?.doubleValue else {
            return nil
        }
        return CGFloat(value)
    }

    private func pixelRadius(_ radius: CGFloat, on layer: CALayer?) -> CGFloat {
        let scale = layer?.contentsScale ?? 1
        return radius * (scale > 0 ? scale : 1)
    }

    @MainActor
    private func assertGlassVisible(
        _ item: FolderGlassPlateItemView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let glass = item.subviews.compactMap { $0 as? NSGlassEffectView }.first
        XCTAssertNotNil(glass, file: file, line: line)
        guard let glass else { return }
        XCTAssertFalse(glass.isHidden, file: file, line: line)
        XCTAssertEqual(glass.alphaValue, 1, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(glass.frame, item.bounds, file: file, line: line)
        XCTAssertNotEqual(glass.layer?.isHidden ?? false, true, file: file, line: line)
        XCTAssertEqual(glass.layer?.opacity ?? 1, 1, accuracy: 0.001, file: file, line: line)
    }

    @MainActor
    private func assertDepthFilter(
        radius expected: CGFloat,
        on item: FolderGlassPlateItemView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let targets = item.depthBlurTargetLayers
        XCTAssertFalse(targets.isEmpty, file: file, line: line)
        for layer in targets {
            let depth = filter(named: "plateDepthBlur", on: layer)
            XCTAssertNotNil(depth, file: file, line: line)
            let scale = layer.contentsScale > 0 ? layer.contentsScale : 1
            XCTAssertEqual(self.radius(of: depth) ?? -1, expected * scale, accuracy: 0.001, file: file, line: line)
        }
    }

    @MainActor
    private func assertNoDepthFilter(
        on item: FolderGlassPlateItemView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for layer in item.depthBlurTargetLayers {
            XCTAssertNil(filter(named: "plateDepthBlur", on: layer), file: file, line: line)
        }
    }

    private func makePlate(
        id: String = "folder",
        rect: CGRect = CGRect(x: 20, y: 20, width: 104, height: 104)
    ) -> FolderPlateModel {
        FolderPlateModel(
            id: id,
            rect: rect,
            alpha: 1,
            members: [],
            previewVisible: false,
            iconSize: 128
        )
    }

    @MainActor
    func testHalfScreenDepthBlurCoversWholeBackgroundPlateAndRestores() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }

        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        assertDepthFilter(radius: 8.5, on: item)
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        XCTAssertNil(item.layer?.filters)
        XCTAssertEqual(item.currentDepthBlurRadius, 8.5, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, 0, accuracy: 0.001)
        assertGlassVisible(item)

        host.resetSinkTransform()

        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)
        XCTAssertEqual(item.currentDepthBlurRadius, 0, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, 0, accuracy: 0.001)
        assertGlassVisible(item)
    }

    @MainActor
    func testHalfScreenRootPageScrollEdgeBlurStaysContentOnly() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = false
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }

        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        let expectedEdge = ScrollEdgeBlur.radius(at: item.frame.midY, header: 86, intensity: 1)

        assertNoDepthFilter(on: item)
        XCTAssertNil(item.layer?.filters)
        XCTAssertNotNil(item.scrollEdgeBlurTargetLayer?.filters)
        let edge = filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer)
        XCTAssertNotNil(edge)
        XCTAssertEqual(
            radius(of: edge) ?? -1,
            pixelRadius(expectedEdge, on: item.scrollEdgeBlurTargetLayer),
            accuracy: 0.001
        )
        XCTAssertEqual(item.currentDepthBlurRadius, 0, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, expectedEdge, accuracy: 0.001)
        assertGlassVisible(item)

        host.updateScrollEdgeBlur(header: 0, intensity: 0, offsetY: 0)

        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)
    }

    @MainActor
    func testHalfScreenDepthBlurProgressesTo8_5AndFadesScrollEdge() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(plates: [makePlate()], removeUnused: true)
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }

        let expectedEdge = ScrollEdgeBlur.radius(at: item.frame.midY, header: 86, intensity: 1)
        host.applySinkTransform(CATransform3DIdentity, progress: 0.5)

        XCTAssertEqual(item.currentDepthBlurRadius, 4.25, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, expectedEdge * 0.5, accuracy: 0.001)
        assertDepthFilter(radius: 4.25, on: item)
        XCTAssertEqual(
            radius(of: filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer)) ?? -1,
            pixelRadius(expectedEdge * 0.5, on: item.scrollEdgeBlurTargetLayer),
            accuracy: 0.001
        )
        assertGlassVisible(item)

        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        XCTAssertEqual(item.currentDepthBlurRadius, 8.5, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, 0, accuracy: 0.001)
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        assertDepthFilter(radius: 8.5, on: item)
        assertGlassVisible(item)

        host.applySinkTransform(CATransform3DIdentity, progress: 0)

        XCTAssertEqual(item.currentDepthBlurRadius, 0, accuracy: 0.001)
        XCTAssertEqual(item.currentScrollEdgeBlurRadius, expectedEdge, accuracy: 0.001)
        assertNoDepthFilter(on: item)
        XCTAssertNotNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        assertGlassVisible(item)
    }

    @MainActor
    func testFullScreenNativeGlassBlurLeavesIndividualPlateUnfiltered() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = true
        host.usesIndividualDepthBlur = false
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }

        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)
        assertGlassVisible(item)
        let hostFilter = host.subviews
            .compactMap { $0.layer?.filters?.compactMap { $0 as? CIFilter }.first { $0.name == "hostGlassBlur" } }
            .first
        XCTAssertNotNil(hostFilter)
        XCTAssertEqual(radius(of: hostFilter) ?? -1, 16.0, accuracy: 0.001)

        host.resetSinkTransform()

        XCTAssertNil(host.subviews.first { $0.layer?.filters != nil }?.layer?.filters)
    }

    @MainActor
    func testForegroundAndSharedRootHostsKeepRealGlassWithoutDepthFilter() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = false
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }

        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)
        assertGlassVisible(item)
    }

    @MainActor
    func testPlateDepthAndScrollEdgeFiltersAreIndependentAndClearable() {
        _ = NSApplication.shared
        let item = FolderGlassPlateItemView(frame: CGRect(x: 0, y: 0, width: 104, height: 104))

        item.setDepthBlurRadius(8.5)
        assertDepthFilter(radius: 8.5, on: item)
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        XCTAssertNil(item.layer?.filters)
        assertGlassVisible(item)

        item.setScrollEdgeBlurRadius(4)
        assertDepthFilter(radius: 8.5, on: item)
        XCTAssertNotNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        let glassLayer = item.subviews.compactMap { $0 as? NSGlassEffectView }.first?.layer
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: glassLayer))

        item.setDepthBlurRadius(0)
        assertNoDepthFilter(on: item)
        XCTAssertNotNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))

        item.setScrollEdgeBlurRadius(0)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)

        item.setDepthBlurRadius(8.5)
        item.usesNativeGlassBlur = true
        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        assertGlassVisible(item)
    }

    @MainActor
    func testIsolatedPlateViewRendersWithDepthBlurFilter() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(plates: [makePlate()], removeUnused: true)
        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            XCTFail("Failed to create bitmap representation")
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)
        XCTAssertGreaterThan(rep.pixelsHigh, 0)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        if let item {
            assertDepthFilter(radius: 8.5, on: item)
            assertGlassVisible(item)
        }
        window.orderOut(nil)
    }
}



extension BackgroundPlateBlurTests {
    @MainActor
    func testDepthBlurKeepsRealGlassVisibleAndRestores() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }
        let glass = item.subviews.compactMap { $0 as? NSGlassEffectView }.first
        XCTAssertNotNil(glass)
        guard let glass else { return }
        let content = item.subviews.first { !($0 is NSGlassEffectView) }
        XCTAssertNotNil(content)
        XCTAssertEqual(item.subviews.compactMap { $0 as? NSGlassEffectView }.count, 1)
        XCTAssertEqual(item.subviews.count, 2)
        assertGlassVisible(item)
        XCTAssertNil(item.layer?.filters)
        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)

        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        assertGlassVisible(item)
        assertDepthFilter(radius: 8.5, on: item)
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
        XCTAssertNil(item.layer?.filters)
        XCTAssertTrue(glass.superview === item)
        XCTAssertTrue(content?.superview === item)
        XCTAssertEqual(glass.frame, item.bounds)
        XCTAssertEqual(content?.frame, item.bounds)

        host.resetSinkTransform()

        assertGlassVisible(item)
        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertNil(item.layer?.filters)
        XCTAssertEqual(glass.frame, item.bounds)

        host.applySinkTransform(CATransform3DIdentity, progress: 1)
        assertDepthFilter(radius: 8.5, on: item)
        item.usesNativeGlassBlur = true
        assertGlassVisible(item)
        assertNoDepthFilter(on: item)
        XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
        XCTAssertEqual(glass.frame, item.bounds)
    }

    @MainActor
    func testHalfScreenOpeningFolderKeepsBackgroundGlassMaterialVisible() {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = false
        host.update(plates: [makePlate()], removeUnused: true)

        let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
        XCTAssertNotNil(item)
        guard let item else { return }
        let glass = item.subviews.compactMap { $0 as? NSGlassEffectView }.first
        XCTAssertNotNil(glass)
        guard let glass else { return }
        assertGlassVisible(item)
        let beforeFrame = glass.frame
        let beforeAlpha = glass.alphaValue
        let beforeLayerHidden = glass.layer?.isHidden
        let beforeLayerOpacity = glass.layer?.opacity

        host.usesIndividualDepthBlur = true
        host.applySinkTransform(CATransform3DIdentity, progress: 1)

        assertGlassVisible(item)
        XCTAssertEqual(glass.frame, beforeFrame)
        XCTAssertEqual(glass.alphaValue, beforeAlpha, accuracy: 0.001)
        XCTAssertEqual(glass.layer?.isHidden, beforeLayerHidden)
        XCTAssertEqual(glass.layer?.opacity, beforeLayerOpacity)
        assertDepthFilter(radius: 8.5, on: item)

        host.resetSinkTransform()

        assertGlassVisible(item)
        assertNoDepthFilter(on: item)
        XCTAssertEqual(glass.frame, beforeFrame)
        XCTAssertEqual(glass.alphaValue, beforeAlpha, accuracy: 0.001)
        XCTAssertEqual(glass.layer?.isHidden, beforeLayerHidden)
        XCTAssertEqual(glass.layer?.opacity, beforeLayerOpacity)
    }

    @MainActor
    func testForegroundAndSharedRootHostsKeepRealGlassVisible() {
        _ = NSApplication.shared
        for usesNativeGlassBlur in [false, true] {
            let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
            host.usesNativeGlassBlur = usesNativeGlassBlur
            host.usesIndividualDepthBlur = false
            host.update(plates: [makePlate()], removeUnused: true)
            host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
            host.applySinkTransform(CATransform3DIdentity, progress: 1)

            let item = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first
            XCTAssertNotNil(item)
            guard let item else { continue }
            assertGlassVisible(item)
            assertNoDepthFilter(on: item)
            XCTAssertNil(item.layer?.filters)
            if usesNativeGlassBlur {
                XCTAssertNil(item.scrollEdgeBlurTargetLayer?.filters)
            } else {
                XCTAssertNotNil(filter(named: "scrollEdgeBlur", on: item.scrollEdgeBlurTargetLayer))
            }
        }
    }

    @MainActor
    func testIsolatedDepthPlateRenderBlursFrameAndContentThenRestoresExactly() throws {
        _ = NSApplication.shared
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal device unavailable")
        let side: CGFloat = 104
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(
            plates: [makePlate(rect: CGRect(x: 0, y: 0, width: side, height: side))],
            removeUnused: true
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: side, height: side),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        CATransaction.flush()

        let item = try XCTUnwrap(allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first)
        let content = try XCTUnwrap(item.subviews.first { !($0 is NSGlassEffectView) })
        let marker = CALayer()
        marker.frame = CGRect(x: 42, y: 42, width: 20, height: 20)
        marker.backgroundColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        content.layer?.addSublayer(marker)
        CATransaction.flush()

        let size = CGSize(width: side, height: side)
        let before = try XCTUnwrap(renderLayerCAR(item.layer!, size: size))
        host.applySinkTransform(CATransform3DIdentity, progress: 1)
        CATransaction.flush()
        let blurred = try XCTUnwrap(renderLayerCAR(item.layer!, size: size))
        host.resetSinkTransform()
        CATransaction.flush()
        let restored = try XCTUnwrap(renderLayerCAR(item.layer!, size: size))

        let width = Int(side)
        let cornerBefore = pixel(before, width: width, x: 2, y: 2)
        let cornerBlurred = pixel(blurred, width: width, x: 2, y: 2)
        XCTAssertGreaterThan(
            cornerBlurred.a,
            cornerBefore.a + 5,
            "blurred outer frame must spread into the transparent plate corner"
        )
        let spreadBefore = pixel(before, width: width, x: 36, y: 52)
        let spreadBlurred = pixel(blurred, width: width, x: 36, y: 52)
        XCTAssertGreaterThan(
            luminance(spreadBlurred),
            luminance(spreadBefore) + 15,
            "blur must spread preview content together with the frame"
        )
        let centerBefore = pixel(before, width: width, x: 52, y: 52)
        let centerBlurred = pixel(blurred, width: width, x: 52, y: 52)
        XCTAssertGreaterThan(
            abs(luminance(centerBefore) - luminance(centerBlurred)),
            10,
            "content must soften under the plate depth filter"
        )
        XCTAssertEqual(restored, before, "reset must restore the full original plate rendering")
    }

    @MainActor
    func testDepthAndScrollEdgeFilterRadiiUseEachLayerBackingScale() throws {
        _ = NSApplication.shared
        let item = FolderGlassPlateItemView(frame: CGRect(x: 0, y: 0, width: 104, height: 104))
        let content = try XCTUnwrap(item.scrollEdgeBlurTargetLayer)
        let glass = try XCTUnwrap(item.subviews.compactMap { $0 as? NSGlassEffectView }.first?.layer)

        content.contentsScale = 2
        glass.contentsScale = 1
        item.setDepthBlurRadius(8.5)
        XCTAssertEqual(radius(of: filter(named: "plateDepthBlur", on: content)) ?? -1, 17, accuracy: 0.001)
        XCTAssertEqual(radius(of: filter(named: "plateDepthBlur", on: glass)) ?? -1, 8.5, accuracy: 0.001)

        item.setScrollEdgeBlurRadius(4)
        XCTAssertEqual(radius(of: filter(named: "scrollEdgeBlur", on: content)) ?? -1, 8, accuracy: 0.001)
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: glass))

        // A backing-scale change must refresh the existing filter radius.
        content.contentsScale = 1
        item.setDepthBlurRadius(8.5)
        item.setScrollEdgeBlurRadius(4)
        XCTAssertEqual(radius(of: filter(named: "plateDepthBlur", on: content)) ?? -1, 8.5, accuracy: 0.001)
        XCTAssertEqual(radius(of: filter(named: "scrollEdgeBlur", on: content)) ?? -1, 4, accuracy: 0.001)

        item.setDepthBlurRadius(0)
        item.setScrollEdgeBlurRadius(0)
        XCTAssertNil(filter(named: "plateDepthBlur", on: content))
        XCTAssertNil(filter(named: "plateDepthBlur", on: glass))
        XCTAssertNil(filter(named: "scrollEdgeBlur", on: content))
    }

    @MainActor
    func testCoreImageFiltersUseInProcessRendering() throws {
        _ = NSApplication.shared
        let host = FolderGlassHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = true
        host.update(plates: [makePlate()], removeUnused: true)
        let item = try XCTUnwrap(allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first)
        let glass = try XCTUnwrap(item.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        let content = try XCTUnwrap(item.subviews.first { !($0 is NSGlassEffectView) })
        XCTAssertTrue(host.layerUsesCoreImageFilters)
        XCTAssertTrue(item.layerUsesCoreImageFilters)
        XCTAssertTrue(glass.layerUsesCoreImageFilters)
        XCTAssertTrue(content.layerUsesCoreImageFilters)

        host.usesNativeGlassBlur = true
        host.applySinkTransform(CATransform3DIdentity, progress: 1)
        let filteredHost = try XCTUnwrap(host.subviews.first { $0.layer?.filters != nil })
        XCTAssertTrue(filteredHost.layerUsesCoreImageFilters)
    }

    @MainActor
    func testDepthBlurPixelRadiusMatchesNormalIconBlurAtRetinaScale() throws {
        _ = NSApplication.shared
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal device unavailable")
        let item = FolderGlassPlateItemView(frame: CGRect(x: 0, y: 0, width: 104, height: 104))
        let content = try XCTUnwrap(item.scrollEdgeBlurTargetLayer)
        let originalScale = content.contentsScale
        let originalTransform = content.transform
        let originalPosition = content.position
        let originalAnchorPoint = content.anchorPoint
        defer {
            content.contentsScale = originalScale
            content.transform = originalTransform
            content.position = originalPosition
            content.anchorPoint = originalAnchorPoint
            item.setDepthBlurRadius(0)
        }

        // Simulate the 2x backing store: the logical radius is 8.5pt, rendered
        // at 2x pixel density with a 2x transform. The resulting 17px blur must
        // match the normal icons' 17px depth blur.
        content.contentsScale = 1
        item.setDepthBlurRadius(8.5)
        XCTAssertEqual(radius(of: filter(named: "plateDepthBlur", on: content)) ?? -1, 8.5, accuracy: 0.001)

        let marker = CALayer()
        marker.frame = CGRect(x: 42, y: 42, width: 20, height: 20)
        marker.backgroundColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        content.addSublayer(marker)
        defer { marker.removeFromSuperlayer() }

        content.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        content.transform = CATransform3DMakeScale(2, 2, 1)
        content.position = CGPoint(x: 104, y: 104)
        let rendered = try XCTUnwrap(renderLayerCAR(content, size: CGSize(width: 208, height: 208)))
        let reference = try XCTUnwrap(renderReferenceBlur(
            size: CGSize(width: 208, height: 208),
            square: CGRect(x: 84, y: 84, width: 40, height: 40),
            radius: 17
        ))

        var maxAlphaDiff = 0
        for x in 0..<208 {
            let renderedAlpha = Int(rendered[(104 * 208 + x) * 4 + 3])
            let referenceAlpha = Int(reference[(104 * 208 + x) * 4 + 3])
            maxAlphaDiff = max(maxAlphaDiff, abs(renderedAlpha - referenceAlpha))
        }
        XCTAssertLessThanOrEqual(
            maxAlphaDiff,
            3,
            "2x plate blur must match the normal icons' 17px depth blur"
        )
    }

    @MainActor
    func testSharedDepthBlursBothBackgroundBranchesAndRestoresSharpEdges() throws {
        _ = NSApplication.shared
        let group = FolderDepthGroup(frame: CGRect(x: 0, y: 0, width: 240, height: 120))
        let layer = try XCTUnwrap(group.layer)
        for x in [40, 160] {
            let branch = CALayer()
            branch.frame = group.bounds
            layer.addSublayer(branch)
            let square = CALayer()
            square.frame = CGRect(x: x, y: 40, width: 40, height: 40)
            square.backgroundColor = NSColor.white.cgColor
            branch.addSublayer(square)
        }
        func render() throws -> [UInt8] {
            try XCTUnwrap(renderLayerCAR(layer, size: group.bounds.size))
        }
        for edge in [CGFloat(0), 1] {
            group.update(progress: 0.1, edge: edge, header: 70, scale: 1)
            group.update(progress: 1, edge: edge, header: 70, scale: 1)
            XCTAssertEqual(layer.filters?.count, 1)
            let pixels = try render()
            let outside = pixel(pixels, width: 240, x: 37, y: 60).a
            XCTAssertGreaterThan(outside, 5)
            XCTAssertGreaterThan(pixel(pixels, width: 240, x: 60, y: 60).a, 100)
            for x in 26...94 {
                XCTAssertEqual(pixel(pixels, width: 240, x: x, y: 60).a,
                               pixel(pixels, width: 240, x: x + 120, y: 60).a, accuracy: 3)
            }
            group.clear()
            XCTAssertNil(layer.filters)
            let restored = try render()
            XCTAssertEqual(pixel(restored, width: 240, x: 37, y: 60).a, 0)
            XCTAssertEqual(pixel(restored, width: 240, x: 60, y: 60).a, 255)
        }
    }

    @MainActor
    func testGroupSoftensNativeGlassAndPreviewDuringOpeningAndRestoresOnClose() throws {
        _ = NSApplication.shared
        let size = CGSize(width: 144, height: 144)
        let group = FolderDepthGroup(frame: CGRect(origin: .zero, size: size))
        let host = FolderGlassHostView(frame: group.bounds)
        group.addSubview(host)
        host.update(plates: [makePlate()], removeUnused: true)
        let window = NSWindow(contentRect: group.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = group
        window.setFrameOrigin(CGPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        group.layoutSubtreeIfNeeded()
        let item = try XCTUnwrap(allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.first)
        let marker = CALayer()
        marker.frame = CGRect(x: 42, y: 42, width: 20, height: 20)
        marker.backgroundColor = NSColor.white.cgColor
        try XCTUnwrap(item.scrollEdgeBlurTargetLayer).addSublayer(marker)
        let layer = try XCTUnwrap(group.layer)
        let original = try XCTUnwrap(renderLayerCAR(layer, size: size))
        for step in 1...30 {
            group.update(progress: CGFloat(step) / 30, edge: 0, header: 86, scale: 1)
        }
        let blurred = try XCTUnwrap(renderLayerCAR(layer, size: size))
        XCTAssertGreaterThan(pixel(blurred, width: 144, x: 16, y: 72).a,
                             pixel(original, width: 144, x: 16, y: 72).a)
        XCTAssertLessThan(luminance(pixel(blurred, width: 144, x: 72, y: 72)),
                          luminance(pixel(original, width: 144, x: 72, y: 72)))
        group.update(progress: 0, edge: 0, header: 86, scale: 1)
        let restored = try XCTUnwrap(renderLayerCAR(layer, size: size))
        XCTAssertTrue(restored == original)

        // The glass outline and the preview must soften together at the top.
        host.usesWholePlateScrollBlur = true
        host.updateScrollEdgeBlur(header: 86, intensity: 1, offsetY: 0)
        let atEdge = try XCTUnwrap(renderLayerCAR(layer, size: size))
        // CARenderer reads back bottom-up. The upper rim should spread
        // further than the lower rim at the same distance from the plate.
        XCTAssertGreaterThan(pixel(atEdge, width: 144, x: 16, y: 96).a,
                             pixel(atEdge, width: 144, x: 16, y: 48).a)
        XCTAssertGreaterThan(pixel(atEdge, width: 144, x: 16, y: 72).a,
                             pixel(original, width: 144, x: 16, y: 72).a)
        let center = luminance(pixel(atEdge, width: 144, x: 72, y: 72))
        XCTAssertGreaterThan(center, 0)
        XCTAssertLessThan(center, luminance(pixel(original, width: 144, x: 72, y: 72)))
        host.updateScrollEdgeBlur(header: 0, intensity: 0)
        let clear = try XCTUnwrap(renderLayerCAR(layer, size: size))
        XCTAssertTrue(clear == original)
    }

    private func renderReferenceBlur(
        size: CGSize,
        square: CGRect,
        radius: CGFloat
    ) -> [UInt8]? {
        let width = Int(size.width)
        let height = Int(size.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.clear(CGRect(origin: .zero, size: size))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(square)
        guard let image = ctx.makeImage() else { return nil }
        let input = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        let ciContext = CIContext(options: [.workingColorSpace: colorSpace])
        guard let blurred = ciContext.createCGImage(output, from: input.extent) else { return nil }
        guard let outCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        outCtx.draw(blurred, in: CGRect(origin: .zero, size: size))
        guard let data = outCtx.data else { return nil }
        let ptr = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        return Array(UnsafeBufferPointer(start: ptr, count: width * height * 4))
    }

    private func renderLayerCAR(_ layer: CALayer, size: CGSize) -> [UInt8]? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let width = Int(size.width)
        let height = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var initial = [UInt8](repeating: 0, count: width * height * 4)
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: &initial,
            bytesPerRow: width * 4
        )
        let renderer = CARenderer(mtlTexture: texture, options: nil)
        renderer.layer = layer
        renderer.bounds = CGRect(origin: .zero, size: size)
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.render()
        renderer.endFrame()
        usleep(50_000)
        var output = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &output,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        return output
    }

    private func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let index = (y * width + x) * 4
        return (Int(bytes[index + 2]), Int(bytes[index + 1]), Int(bytes[index]), Int(bytes[index + 3]))
    }

    private func luminance(_ pixel: (r: Int, g: Int, b: Int, a: Int)) -> Int {
        (pixel.r * 299 + pixel.g * 587 + pixel.b * 114) / 1000
    }
}
