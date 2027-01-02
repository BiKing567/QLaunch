import AppKit
import QuartzCore
import XCTest
@testable import QLaunchpad
import QLaunchpadCore

@MainActor
final class MotionGeometryTests: XCTestCase {
    private typealias Fixture = (
        window: NSWindow,
        root: NSView,
        host: FolderGlassHostView,
        plates: [FolderPlateModel]
    )

    private struct PointGeometry {
        let topLeft: CGPoint
        let topRight: CGPoint
        let bottomLeft: CGPoint
        let bottomRight: CGPoint
        let center: CGPoint
    }

    private struct NativeGlassSnapshot {
        let view: NSGlassEffectView
        let wasVisible: Bool
        let wasHidden: Bool
        let alpha: CGFloat
        let layerWasHidden: Bool
        let layerOpacity: Float
    }

    private struct PreviewLayerSnapshot {
        let layer: CALayer
        let image: CGImage
        let wasVisible: Bool
        let wasHidden: Bool
        let opacity: Float
    }

    private struct PlateVisualSnapshot {
        let item: FolderGlassPlateItemView
        let itemWasHidden: Bool
        let itemAlpha: CGFloat
        let itemLayerWasHidden: Bool
        let itemLayerOpacity: Float
        let glass: NativeGlassSnapshot
        let previews: [PreviewLayerSnapshot]
        let geometry: PointGeometry
    }

    private struct MotionSnapshot {
        let group: NSView
        let groupLayer: CALayer
        let plates: [String: PlateVisualSnapshot]
    }

    private func makeFixture() throws -> Fixture {
        _ = NSApplication.shared
        let windowFrame = CGRect(x: 0, y: 0, width: 1400, height: 900)
        let window = NSWindow(
            contentRect: windowFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.animationBehavior = .none

        let root = NSView(frame: windowFrame)
        root.wantsLayer = true
        let hostFrame = CGRect(x: 28, y: 37, width: 1320, height: 800)
        let host = FolderGlassHostView(frame: hostFrame)
        host.usesNativeGlassBlur = true
        host.usesIndividualDepthBlur = false
        host.usesWholePlateScrollBlur = false
        root.addSubview(host)
        window.contentView = root
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()

        let urls = [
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
        let appearanceName = host.effectiveAppearance.name.rawValue
        for (index, url) in urls.enumerated() {
            let app = AppInfo(
                id: "motion-cache-\(index)",
                name: "Motion cache \(index)",
                url: url,
                bundleIdentifier: "test.qlaunch.motion.cache.\(index)"
            )
            XCTAssertNotNil(
                AppIconImageProvider.shared.cgImage(
                    for: app,
                    appearanceName: appearanceName,
                    allowCreate: true
                )
            )
        }

        let origins: [CGPoint] = [
            CGPoint(x: 92, y: 70),
            CGPoint(x: 330, y: 88),
            CGPoint(x: 1036, y: 62),
            CGPoint(x: 178, y: 254),
            CGPoint(x: 458, y: 278),
            CGPoint(x: 824, y: 242),
            CGPoint(x: 1112, y: 268),
            CGPoint(x: 356, y: 522),
            CGPoint(x: 754, y: 548)
        ]
        let plates = origins.enumerated().map { folderIndex, origin in
            let members = urls.enumerated().map { slot, url in
                AppInfo(
                    id: "motion-\(folderIndex)-\(slot)",
                    name: "Motion \(folderIndex) \(slot)",
                    url: url,
                    bundleIdentifier: "test.qlaunch.motion.\(folderIndex).\(slot)"
                )
            }
            return FolderPlateModel(
                id: "motion-folder-\(folderIndex)",
                rect: CGRect(origin: origin, size: CGSize(width: 104, height: 104)),
                alpha: 0.92 + Float(folderIndex % 3) * 0.02,
                members: members,
                previewVisible: true,
                iconSize: 128
            )
        }
        return (window, root, host, plates)
    }

    private func closeFixture(_ fixture: Fixture) {
        fixture.host.endMotionComposite()
        fixture.host.resetSinkTransform()
        fixture.host.removeAllPlates()
        fixture.window.orderOut(nil)
        fixture.window.contentView = nil
        fixture.window.close()
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func allLayers(in layer: CALayer) -> [CALayer] {
        [layer] + (layer.sublayers ?? []).flatMap { allLayers(in: $0) }
    }

    private func ancestors(of view: NSView) -> [NSView] {
        var result: [NSView] = []
        var current = view.superview
        while let ancestor = current {
            result.append(ancestor)
            current = ancestor.superview
        }
        return result
    }

    private func waitForReadyPreviews(
        host: FolderGlassHostView,
        plates: [FolderPlateModel],
        timeout: TimeInterval = 3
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
                "Missing live item for \(plate.id)"
            )
            XCTAssertEqual(matches.count, 1, "Expected one live item for \(plate.id)")
        }
        return result
    }

    private func motionGroup(in host: FolderGlassHostView) throws -> NSView {
        let matches = ([host] + allSubviews(of: host)).filter {
            $0.layer?.name == "folderMotionGroup"
        }
        XCTAssertEqual(matches.count, 1, "Expected one permanent folderMotionGroup view")
        let group = try XCTUnwrap(matches.first, "Missing permanent folderMotionGroup view")
        assertFullSizeMotionGroup(group, in: host)
        return group
    }

    private func assertFullSizeMotionGroup(
        _ group: NSView,
        in host: FolderGlassHostView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(group.bounds.origin.x, 0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(group.bounds.origin.y, 0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(
            group.bounds.width,
            host.bounds.width,
            accuracy: 0.01,
            "Motion group bounds width",
            file: file,
            line: line
        )
        XCTAssertEqual(
            group.bounds.height,
            host.bounds.height,
            accuracy: 0.01,
            "Motion group bounds height",
            file: file,
            line: line
        )
        XCTAssertEqual(
            group.frame.width,
            host.bounds.width,
            accuracy: 0.01,
            "Motion group frame width",
            file: file,
            line: line
        )
        XCTAssertEqual(
            group.frame.height,
            host.bounds.height,
            accuracy: 0.01,
            "Motion group frame height",
            file: file,
            line: line
        )
    }

    private func expectedCompactBounds(
        for plates: [FolderPlateModel],
        in bounds: CGRect
    ) -> CGRect {
        var unionRect = CGRect.null
        for plate in plates {
            guard plate.rect.width >= 1,
                  plate.rect.height >= 1,
                  plate.alpha > 0.005,
                  !plate.isIsolated else {
                continue
            }
            unionRect = unionRect.union(plate.rect)
        }
        guard !unionRect.isNull, !unionRect.isEmpty else {
            return bounds
        }
        let padding: CGFloat = 48
        let expanded = CGRect(
            x: unionRect.minX - padding,
            y: unionRect.minY - padding,
            width: unionRect.width + padding * 2,
            height: unionRect.height + padding * 2
        )
        return expanded.intersection(bounds).integral
    }

    private func geometry(
        of layer: CALayer,
        in commonLayer: CALayer
    ) -> PointGeometry {
        let bounds = layer.bounds
        return PointGeometry(
            topLeft: layer.convert(CGPoint(x: bounds.minX, y: bounds.minY), to: commonLayer),
            topRight: layer.convert(CGPoint(x: bounds.maxX, y: bounds.minY), to: commonLayer),
            bottomLeft: layer.convert(CGPoint(x: bounds.minX, y: bounds.maxY), to: commonLayer),
            bottomRight: layer.convert(CGPoint(x: bounds.maxX, y: bounds.maxY), to: commonLayer),
            center: layer.convert(
                CGPoint(x: bounds.midX, y: bounds.midY),
                to: commonLayer
            )
        )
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
        guard let layer = view.layer else { return false }
        return isLayerTreeVisible(layer)
    }

    private func isLayerTreeVisible(_ layer: CALayer) -> Bool {
        var current: CALayer? = layer
        while let candidate = current {
            if candidate.isHidden || candidate.opacity <= 0.001 {
                return false
            }
            current = candidate.superlayer
        }
        return true
    }

    private func isLayerEffectivelyVisible(_ layer: CALayer) -> Bool {
        layer.contents != nil && isLayerTreeVisible(layer)
    }

    private func nativeGlass(in item: FolderGlassPlateItemView) -> NSGlassEffectView? {
        let matches = allSubviews(of: item).compactMap { $0 as? NSGlassEffectView }
        XCTAssertEqual(matches.count, 1, "Expected one live native glass view")
        return matches.first
    }

    private func cgImage(from contents: Any?) -> CGImage? {
        guard let contents,
              CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else {
            return nil
        }
        return unsafeBitCast(contents as CFTypeRef, to: CGImage.self)
    }

    private func previewImageLayers(in item: FolderGlassPlateItemView) -> [CALayer] {
        guard let layer = item.layer else { return [] }
        return allLayers(in: layer).filter { cgImage(from: $0.contents) != nil }
    }

    private func captureSnapshot(
        group: NSView,
        items: [String: FolderGlassPlateItemView],
        commonLayer: CALayer
    ) throws -> MotionSnapshot {
        let groupLayer = try XCTUnwrap(group.layer)
        var plates: [String: PlateVisualSnapshot] = [:]
        for (id, item) in items {
            let itemLayer = try XCTUnwrap(item.layer)
            let glass = try XCTUnwrap(nativeGlass(in: item), "Missing native glass for \(id)")
            let glassLayer = try XCTUnwrap(glass.layer)
            let previewLayers = previewImageLayers(in: item)
            XCTAssertFalse(previewLayers.isEmpty, "Missing live preview content for \(id)")
            let previews = try previewLayers.map { layer in
                PreviewLayerSnapshot(
                    layer: layer,
                    image: try XCTUnwrap(cgImage(from: layer.contents)),
                    wasVisible: isActuallyVisible(item) && isLayerEffectivelyVisible(layer),
                    wasHidden: layer.isHidden,
                    opacity: layer.opacity
                )
            }
            XCTAssertFalse(item.isHidden, "\(id) item must be visible in the resting state")
            XCTAssertTrue(isActuallyVisible(glass), "\(id) native glass must be truly visible at rest")
            XCTAssertTrue(
                previews.contains(where: \.wasVisible),
                "\(id) live preview must be truly visible at rest"
            )
            plates[id] = PlateVisualSnapshot(
                item: item,
                itemWasHidden: item.isHidden,
                itemAlpha: item.alphaValue,
                itemLayerWasHidden: itemLayer.isHidden,
                itemLayerOpacity: itemLayer.opacity,
                glass: NativeGlassSnapshot(
                    view: glass,
                    wasVisible: isActuallyVisible(glass),
                    wasHidden: glass.isHidden,
                    alpha: glass.alphaValue,
                    layerWasHidden: glassLayer.isHidden,
                    layerOpacity: glassLayer.opacity
                ),
                previews: previews,
                geometry: geometry(of: glassLayer, in: commonLayer)
            )
        }
        return MotionSnapshot(group: group, groupLayer: groupLayer, plates: plates)
    }

    private func assertPoint(
        _ actual: CGPoint,
        equals expected: CGPoint,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.x, expected.x, accuracy: 0.05, "\(label) x", file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: 0.05, "\(label) y", file: file, line: line)
    }

    private func assertGeometry(
        _ actual: PointGeometry,
        equals expected: PointGeometry,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertPoint(actual.topLeft, equals: expected.topLeft, "\(label) top-left", file: file, line: line)
        assertPoint(actual.topRight, equals: expected.topRight, "\(label) top-right", file: file, line: line)
        assertPoint(actual.bottomLeft, equals: expected.bottomLeft, "\(label) bottom-left", file: file, line: line)
        assertPoint(actual.bottomRight, equals: expected.bottomRight, "\(label) bottom-right", file: file, line: line)
        assertPoint(actual.center, equals: expected.center, "\(label) center", file: file, line: line)
    }

    private func scaledGeometry(
        _ geometry: PointGeometry,
        around pivot: CGPoint,
        scale: CGFloat
    ) -> PointGeometry {
        func point(_ value: CGPoint) -> CGPoint {
            CGPoint(
                x: pivot.x + (value.x - pivot.x) * scale,
                y: pivot.y + (value.y - pivot.y) * scale
            )
        }
        return PointGeometry(
            topLeft: point(geometry.topLeft),
            topRight: point(geometry.topRight),
            bottomLeft: point(geometry.bottomLeft),
            bottomRight: point(geometry.bottomRight),
            center: point(geometry.center)
        )
    }

    private func assertNoImplicitAnimations(
        snapshot: MotionSnapshot,
        item: FolderGlassPlateItemView,
        through root: NSView,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertTrue(
            (snapshot.groupLayer.animationKeys() ?? []).isEmpty,
            "\(label) motion group received an implicit animation",
            file: file,
            line: line
        )
        if let rootLayer = root.layer {
            XCTAssertFalse(
                allLayers(in: rootLayer).contains { $0.name == "folderMotionComposite" },
                "\(label) created a surrogate folderMotionComposite layer",
                file: file,
                line: line
            )
        }
        var current: NSView? = item
        while let view = current {
            if let layer = view.layer {
                XCTAssertTrue(
                    (layer.animationKeys() ?? []).isEmpty,
                    "\(label) \(type(of: view)) layer received an implicit animation",
                    file: file,
                    line: line
                )
            }
            if view === root {
                break
            }
            current = view.superview
        }
        let itemLayer = try XCTUnwrap(item.layer)
        XCTAssertTrue(
            (itemLayer.animationKeys() ?? []).isEmpty,
            "\(label) item layer received an implicit animation",
            file: file,
            line: line
        )
        for plate in snapshot.plates.values {
            guard let glassLayer = plate.glass.view.layer else { continue }
            XCTAssertTrue(
                (glassLayer.animationKeys() ?? []).isEmpty,
                "\(label) native glass received an implicit animation",
                file: file,
                line: line
            )
            for preview in plate.previews {
                XCTAssertTrue(
                    (preview.layer.animationKeys() ?? []).isEmpty,
                    "\(label) preview received an implicit animation",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertLiveInstances(
        _ snapshot: MotionSnapshot,
        in host: FolderGlassHostView,
        excludedTargetID: String? = nil,
        motionGroup: NSView? = nil,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let allItems = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        for (id, plate) in snapshot.plates {
            XCTAssertTrue(
                allItems.contains { $0 === plate.item },
                "\(label) \(id) was replaced",
                file: file,
                line: line
            )
            let itemLayer = try XCTUnwrap(plate.item.layer, file: file, line: line)
            let glass = try XCTUnwrap(
                nativeGlass(in: plate.item),
                "\(label) \(id) native glass disappeared",
                file: file,
                line: line
            )
            XCTAssertTrue(
                glass === plate.glass.view,
                "\(label) \(id) native glass was replaced",
                file: file,
                line: line
            )
            let glassLayer = try XCTUnwrap(glass.layer, file: file, line: line)

            if let motionGroup, let excludedTargetID {
                XCTAssertEqual(
                    isDescendant(plate.item, of: motionGroup),
                    id != excludedTargetID,
                    "\(label) \(id) membership in the motion group changed",
                    file: file,
                    line: line
                )
                if id == excludedTargetID {
                    XCTAssertTrue(
                        CATransform3DIsIdentity(itemLayer.transform),
                        "\(label) \(id) excluded target item received a transform",
                        file: file,
                        line: line
                    )
                    XCTAssertTrue(
                        CATransform3DIsIdentity(glassLayer.transform),
                        "\(label) \(id) excluded target glass received a transform",
                        file: file,
                        line: line
                    )
                }
            }
            XCTAssertEqual(
                plate.item.alphaValue,
                plate.itemAlpha,
                accuracy: 0.001,
                "\(label) \(id) item alpha changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                itemLayer.opacity,
                plate.itemLayerOpacity,
                accuracy: 0.001,
                "\(label) \(id) item layer opacity changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                plate.item.isHidden,
                plate.itemWasHidden,
                "\(label) \(id) item hidden state changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                itemLayer.isHidden,
                plate.itemLayerWasHidden,
                "\(label) \(id) item layer hidden state changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                glass.isHidden,
                plate.glass.wasHidden,
                "\(label) \(id) native glass hidden state changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                glass.alphaValue,
                plate.glass.alpha,
                accuracy: 0.001,
                "\(label) \(id) native glass alpha changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                glassLayer.isHidden,
                plate.glass.layerWasHidden,
                "\(label) \(id) native glass layer hidden state changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                glassLayer.opacity,
                plate.glass.layerOpacity,
                accuracy: 0.001,
                "\(label) \(id) native glass layer opacity changed",
                file: file,
                line: line
            )
            XCTAssertEqual(
                isActuallyVisible(glass),
                plate.glass.wasVisible,
                "\(label) \(id) native glass effective visibility changed",
                file: file,
                line: line
            )

            let liveLayers = allLayers(in: itemLayer)
            let livePreviewLayers = previewImageLayers(in: plate.item)
            XCTAssertEqual(
                Set(livePreviewLayers.map { ObjectIdentifier($0) }),
                Set(plate.previews.map { ObjectIdentifier($0.layer) }),
                "\(label) \(id) preview layer set changed",
                file: file,
                line: line
            )
            for preview in plate.previews {
                let liveLayer = liveLayers.first { $0 === preview.layer }
                XCTAssertNotNil(
                    liveLayer,
                    "\(label) \(id) preview layer was replaced",
                    file: file,
                    line: line
                )
                guard let liveLayer else { continue }
                let image = try XCTUnwrap(
                    cgImage(from: liveLayer.contents),
                    "\(label) \(id) preview content disappeared",
                    file: file,
                    line: line
                )
                XCTAssertTrue(
                    image === preview.image,
                    "\(label) \(id) preview content changed",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    liveLayer.isHidden,
                    preview.wasHidden,
                    "\(label) \(id) preview hidden state changed",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    liveLayer.opacity,
                    preview.opacity,
                    accuracy: 0.001,
                    "\(label) \(id) preview opacity changed",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    isActuallyVisible(plate.item) && isLayerEffectivelyVisible(liveLayer),
                    preview.wasVisible,
                    "\(label) \(id) preview effective visibility changed",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertMotionGroupState(
        _ snapshot: MotionSnapshot,
        is identity: Bool,
        opacity: Float,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if identity {
            XCTAssertTrue(
                CATransform3DIsIdentity(snapshot.groupLayer.transform),
                "\(label) motion group should have identity transform",
                file: file,
                line: line
            )
        } else {
            XCTAssertFalse(
                CATransform3DIsIdentity(snapshot.groupLayer.transform),
                "\(label) motion group should be transformed",
                file: file,
                line: line
            )
        }
        XCTAssertEqual(
            snapshot.groupLayer.opacity,
            opacity,
            accuracy: 0.001,
            "\(label) motion group opacity",
            file: file,
            line: line
        )
    }

    func testPermanentMotionGroupPreservesLiveGlassAndPreviewsAcrossEntryAndExitFrames() throws {
        let fixture = try makeFixture()
        defer { closeFixture(fixture) }
        let host = fixture.host
        let plates = fixture.plates
        let target = plates[4]

        XCTAssertTrue(waitForReadyPreviews(host: host, plates: plates))
        CATransaction.flush()
        let items = try itemsByPlateID(host: host, plates: plates)
        let group = try motionGroup(in: host)
        let commonLayer = try XCTUnwrap(fixture.window.contentView?.layer)
        let snapshot = try captureSnapshot(
            group: group,
            items: items,
            commonLayer: commonLayer
        )

        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "normal")
        for item in items.values {
            XCTAssertTrue(isDescendant(item, of: group))
            XCTAssertNotNil(try XCTUnwrap(nativeGlass(in: item)).layer)
        }

        let phases: [(String, [(CGFloat, Float)])] = [
            ("entry", [(0.985, 0.88), (0.94, 0.56), (0.89, 0.18)]),
            ("exit", [(0.89, 0.18), (0.955, 0.68), (0.985, 0.91)])
        ]
        for (phase, frames) in phases {
            XCTAssertTrue(host.beginMotionComposite(excluding: target.id))
            fixture.root.layoutSubtreeIfNeeded()
            CATransaction.flush()
            XCTAssertTrue(host.hasMotionComposite)
            XCTAssertTrue(try motionGroup(in: host) === group)
            for plate in plates {
                XCTAssertEqual(isDescendant(items[plate.id]!, of: group), plate.id != target.id)
            }
            try assertLiveInstances(
                snapshot,
                in: host,
                excludedTargetID: target.id,
                motionGroup: group,
                label: "\(phase) begin"
            )
            try assertNoImplicitAnimations(
                snapshot: snapshot,
                item: items[target.id]!,
                through: host,
                label: "\(phase) begin"
            )

            for (frameIndex, frame) in frames.enumerated() {
                let (scale, opacity) = frame
                host.updateMotionComposite(scale: scale, opacity: opacity)
                CATransaction.flush()
                let label = "\(phase) frame \(frameIndex)"
                XCTAssertTrue(try motionGroup(in: host) === group)
                assertMotionGroupState(
                    snapshot,
                    is: false,
                    opacity: opacity,
                    label: label
                )
                XCTAssertEqual(snapshot.groupLayer.transform.m11, scale, accuracy: 0.0001)
                XCTAssertEqual(snapshot.groupLayer.transform.m22, scale, accuracy: 0.0001)
                try assertLiveInstances(
                    snapshot,
                    in: host,
                    excludedTargetID: target.id,
                    motionGroup: group,
                    label: label
                )
                try assertNoImplicitAnimations(
                    snapshot: snapshot,
                    item: items[target.id]!,
                    through: host,
                    label: label
                )
            }

            host.endMotionComposite()
            CATransaction.flush()
            XCTAssertFalse(host.hasMotionComposite)
            XCTAssertTrue(try motionGroup(in: host) === group)
            assertMotionGroupState(snapshot, is: true, opacity: 1, label: "\(phase) end")
            for plate in plates {
                XCTAssertTrue(
                    isDescendant(items[plate.id]!, of: group),
                    "\(phase) end did not return \(plate.id) to the permanent group"
                )
            }
            try assertLiveInstances(
                snapshot,
                in: host,
                label: "\(phase) end"
            )
            try assertNoImplicitAnimations(
                snapshot: snapshot,
                item: items[target.id]!,
                through: host,
                label: "\(phase) end"
            )
            for (id, plate) in snapshot.plates {
                assertGeometry(
                    geometry(
                        of: try XCTUnwrap(nativeGlass(in: plate.item)?.layer),
                        in: commonLayer
                    ),
                    equals: plate.geometry,
                    "\(phase) end \(id)"
                )
            }
        }
    }

    func testMotionGroupScalesAsymmetricGeometryWithCompactSinkAndExcludedTarget() throws {
        let fixture = try makeFixture()
        defer { closeFixture(fixture) }
        let host = fixture.host
        let points = [
            CGPoint(x: 78, y: 54),
            CGPoint(x: 1016, y: 82),
            CGPoint(x: 132, y: 548),
            CGPoint(x: 1044, y: 586),
            CGPoint(x: 588, y: 304)
        ]
        let plates = fixture.plates.enumerated().map { index, plate in
            let rect = points.indices.contains(index)
                ? CGRect(origin: points[index], size: plate.rect.size)
                : plate.rect
            return FolderPlateModel(
                id: plate.id,
                rect: rect,
                alpha: plate.alpha,
                members: plate.members,
                previewVisible: plate.previewVisible,
                iconSize: plate.iconSize
            )
        }
        let target = plates[5]
        let cornerAndCenterIDs = Array(plates.prefix(5).map(\.id))

        XCTAssertTrue(waitForReadyPreviews(host: host, plates: plates))
        CATransaction.flush()
        let items = try itemsByPlateID(host: host, plates: plates)
        let group = try motionGroup(in: host)
        let groupLayer = try XCTUnwrap(group.layer)
        let commonLayer = try XCTUnwrap(fixture.window.contentView?.layer)
        let snapshot = try captureSnapshot(
            group: group,
            items: items,
            commonLayer: commonLayer
        )
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "initial")

        let compact = expectedCompactBounds(for: plates, in: host.bounds)
        let compactContainer = try XCTUnwrap(
            ancestors(of: items[target.id]!).first { view in
                view !== group
                    && abs(view.bounds.width - compact.width) < 0.01
                    && abs(view.bounds.height - compact.height) < 0.01
            },
            "Missing compact render container"
        )
        let compactFrame = compactContainer.frame
        XCTAssertEqual(compactContainer.bounds.width, compact.width, accuracy: 0.01)
        XCTAssertEqual(compactContainer.bounds.height, compact.height, accuracy: 0.01)

        let sink = CATransform3DConcat(
            CATransform3DMakeScale(0.87, 0.87, 1),
            CATransform3DMakeTranslation(19, 31, 0)
        )
        host.applySinkTransform(sink, progress: 0.58)
        CATransaction.flush()
        try assertNoImplicitAnimations(
            snapshot: snapshot,
            item: items[target.id]!,
            through: host,
            label: "sunk"
        )
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "sunk")
        XCTAssertEqual(compactContainer.frame.minX, compactFrame.minX, accuracy: 0.01)
        XCTAssertEqual(compactContainer.frame.minY, compactFrame.minY, accuracy: 0.01)
        XCTAssertEqual(compactContainer.frame.width, compactFrame.width, accuracy: 0.01)
        XCTAssertEqual(compactContainer.frame.height, compactFrame.height, accuracy: 0.01)
        try assertLiveInstances(
            snapshot,
            in: host,
            label: "sunk"
        )

        let pivot = groupLayer.convert(
            CGPoint(x: groupLayer.bounds.midX, y: groupLayer.bounds.midY),
            to: commonLayer
        )
        var sunkGeometry: [String: PointGeometry] = [:]
        for (id, plate) in snapshot.plates {
            sunkGeometry[id] = geometry(
                of: try XCTUnwrap(nativeGlass(in: plate.item)?.layer),
                in: commonLayer
            )
        }

        XCTAssertTrue(host.beginMotionComposite(excluding: target.id))
        CATransaction.flush()
        try assertNoImplicitAnimations(
            snapshot: snapshot,
            item: items[target.id]!,
            through: host,
            label: "sunk begin"
        )
        XCTAssertTrue(host.hasMotionComposite)
        XCTAssertTrue(try motionGroup(in: host) === group)
        assertFullSizeMotionGroup(group, in: host)
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "sunk begin")
        for plate in plates {
            XCTAssertEqual(isDescendant(items[plate.id]!, of: group), plate.id != target.id)
        }
        try assertLiveInstances(
            snapshot,
            in: host,
            excludedTargetID: target.id,
            motionGroup: group,
            label: "sunk begin"
        )

        for (frameIndex, frame) in [(CGFloat(0.84), Float(0.73)), (0.79, 0.34)].enumerated() {
            let (scale, opacity) = frame
            host.updateMotionComposite(scale: scale, opacity: opacity)
            CATransaction.flush()
            let label = "scaled frame \(frameIndex)"
            assertMotionGroupState(
                snapshot,
                is: false,
                opacity: opacity,
                label: label
            )
            XCTAssertEqual(groupLayer.transform.m11, scale, accuracy: 0.0001)
            XCTAssertEqual(groupLayer.transform.m22, scale, accuracy: 0.0001)
            XCTAssertEqual(compactContainer.frame.minX, compactFrame.minX, accuracy: 0.01)
            XCTAssertEqual(compactContainer.frame.minY, compactFrame.minY, accuracy: 0.01)
            XCTAssertEqual(compactContainer.frame.width, compactFrame.width, accuracy: 0.01)
            XCTAssertEqual(compactContainer.frame.height, compactFrame.height, accuracy: 0.01)
            try assertLiveInstances(
                snapshot,
                in: host,
                excludedTargetID: target.id,
                motionGroup: group,
                label: label
            )
            try assertNoImplicitAnimations(
                snapshot: snapshot,
                item: items[target.id]!,
                through: host,
                label: label
            )

            for id in cornerAndCenterIDs {
                let plate = try XCTUnwrap(snapshot.plates[id])
                let actual = geometry(
                    of: try XCTUnwrap(nativeGlass(in: plate.item)?.layer),
                    in: commonLayer
                )
                assertGeometry(
                    actual,
                    equals: scaledGeometry(
                        try XCTUnwrap(sunkGeometry[id]),
                        around: pivot,
                        scale: scale
                    ),
                    "\(label) \(id)"
                )
            }
        }

        host.endMotionComposite()
        CATransaction.flush()
        try assertNoImplicitAnimations(
            snapshot: snapshot,
            item: items[target.id]!,
            through: host,
            label: "motion end"
        )
        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(try motionGroup(in: host) === group)
        assertFullSizeMotionGroup(group, in: host)
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "motion end")
        for plate in plates {
            XCTAssertTrue(isDescendant(items[plate.id]!, of: group))
        }
        try assertLiveInstances(
            snapshot,
            in: host,
            label: "motion end"
        )
        for (id, plate) in snapshot.plates {
            assertGeometry(
                geometry(
                    of: try XCTUnwrap(nativeGlass(in: plate.item)?.layer),
                    in: commonLayer
                ),
                equals: try XCTUnwrap(sunkGeometry[id]),
                "motion end \(id)"
            )
        }

        host.resetSinkTransform()
        CATransaction.flush()
        try assertNoImplicitAnimations(
            snapshot: snapshot,
            item: items[target.id]!,
            through: host,
            label: "reset"
        )
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "reset")
        for (id, plate) in snapshot.plates {
            assertGeometry(
                geometry(
                    of: try XCTUnwrap(nativeGlass(in: plate.item)?.layer),
                    in: commonLayer
                ),
                equals: plate.geometry,
                "reset \(id)"
            )
        }
    }

    func testMotionGroupZeroOpacityHidesViewAndRestoresAfterFramesEndAndCancellation() throws {
        let fixture = try makeFixture()
        defer { closeFixture(fixture) }
        let host = fixture.host
        let plates = fixture.plates
        let target = plates[4]

        XCTAssertTrue(waitForReadyPreviews(host: host, plates: plates))
        CATransaction.flush()
        let items = try itemsByPlateID(host: host, plates: plates)
        let group = try motionGroup(in: host)
        let groupLayer = try XCTUnwrap(group.layer)
        let commonLayer = try XCTUnwrap(fixture.window.contentView?.layer)
        let snapshot = try captureSnapshot(
            group: group,
            items: items,
            commonLayer: commonLayer
        )

        XCTAssertFalse(group.isHidden)
        XCTAssertTrue(host.beginMotionComposite(excluding: target.id))
        host.updateMotionComposite(scale: 0.88, opacity: 0)
        CATransaction.flush()

        XCTAssertEqual(groupLayer.opacity, 0, accuracy: 0.001)
        XCTAssertTrue(
            group.isHidden,
            "A zero-opacity motion group must hide its NSView so it is not rendered"
        )
        XCTAssertFalse(isActuallyVisible(group))

        host.updateMotionComposite(scale: 0.93, opacity: 0.42)
        CATransaction.flush()

        XCTAssertEqual(groupLayer.opacity, 0.42, accuracy: 0.001)
        XCTAssertFalse(
            group.isHidden,
            "A visible middle frame must restore the NSView before rendering"
        )
        XCTAssertTrue(isActuallyVisible(group))
        try assertLiveInstances(
            snapshot,
            in: host,
            excludedTargetID: target.id,
            motionGroup: group,
            label: "zero-opacity recovery"
        )

        host.updateMotionComposite(scale: 0.97, opacity: 0)
        CATransaction.flush()
        XCTAssertTrue(group.isHidden)

        host.endMotionComposite()
        CATransaction.flush()

        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertFalse(group.isHidden, "Ending a hidden motion frame must restore the group")
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "hidden frame end")
        try assertLiveInstances(snapshot, in: host, label: "hidden frame end")

        XCTAssertTrue(host.beginMotionComposite(excluding: target.id))
        host.updateMotionComposite(scale: 0.9, opacity: 0)
        CATransaction.flush()
        XCTAssertTrue(group.isHidden)

        host.update(plates: plates, removeUnused: true)
        CATransaction.flush()

        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(try motionGroup(in: host) === group)
        XCTAssertFalse(group.isHidden, "Cancelling a hidden motion frame must restore the group")
        assertMotionGroupState(snapshot, is: true, opacity: 1, label: "hidden frame cancellation")
        try assertLiveInstances(snapshot, in: host, label: "hidden frame cancellation")
    }

    func testPrehiddenExcludedMotionTargetIsNotReparented() throws {
        let fixture = try makeFixture()
        defer { closeFixture(fixture) }
        let host = fixture.host
        let plates = fixture.plates
        let target = plates[2]

        XCTAssertTrue(waitForReadyPreviews(host: host, plates: plates))
        let items = try itemsByPlateID(host: host, plates: plates)
        let targetItem = try XCTUnwrap(items[target.id])
        host.setPlateHidden(true, for: target.id)
        CATransaction.flush()

        let originalParent = try XCTUnwrap(targetItem.superview)
        let originalFrame = targetItem.frame
        let originalGlass = try XCTUnwrap(nativeGlass(in: targetItem))
        XCTAssertTrue(targetItem.isHidden)
        XCTAssertFalse(isActuallyVisible(originalGlass))

        XCTAssertTrue(host.beginMotionComposite(excluding: target.id))
        CATransaction.flush()

        XCTAssertTrue(targetItem.isHidden)
        XCTAssertTrue(
            targetItem.superview === originalParent,
            "A prehidden excluded target must not be detached and remounted for motion"
        )
        XCTAssertEqual(targetItem.frame.minX, originalFrame.minX, accuracy: 0.01)
        XCTAssertEqual(targetItem.frame.minY, originalFrame.minY, accuracy: 0.01)
        XCTAssertTrue(try XCTUnwrap(nativeGlass(in: targetItem)) === originalGlass)

        host.updateMotionComposite(scale: 0.91, opacity: 0.64)
        CATransaction.flush()
        XCTAssertTrue(targetItem.isHidden)
        XCTAssertTrue(targetItem.superview === originalParent)

        host.endMotionComposite()
        CATransaction.flush()

        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(targetItem.isHidden)
        XCTAssertTrue(targetItem.superview === originalParent)
        XCTAssertEqual(targetItem.frame.minX, originalFrame.minX, accuracy: 0.01)
        XCTAssertEqual(targetItem.frame.minY, originalFrame.minY, accuracy: 0.01)
        XCTAssertTrue(try XCTUnwrap(nativeGlass(in: targetItem)) === originalGlass)
        XCTAssertFalse(isActuallyVisible(originalGlass))
    }

    func testSharedDocumentGlassViewportCullsOffscreenPlatesWithoutOverridingBusinessVisibility() throws {
        let fixture = try makeFixture()
        defer { closeFixture(fixture) }
        let host = fixture.host
        let plates = fixture.plates
        let target = plates[4]

        XCTAssertTrue(waitForReadyPreviews(host: host, plates: plates))
        let items = try itemsByPlateID(host: host, plates: plates)
        let targetItem = try XCTUnwrap(items[target.id])
        let originalGlass = try XCTUnwrap(nativeGlass(in: targetItem))
        XCTAssertFalse(originalGlass.isHidden)
        XCTAssertTrue(isActuallyVisible(originalGlass))

        let offscreen = CGRect(
            x: 0,
            y: host.bounds.maxY + 200,
            width: host.bounds.width,
            height: 128
        )
        host.setGlassViewport(offscreen)
        CATransaction.flush()

        XCTAssertTrue(
            originalGlass.isHidden,
            "Native glass completely outside the viewport must stop rendering"
        )
        XCTAssertFalse(isActuallyVisible(originalGlass))
        XCTAssertTrue(try XCTUnwrap(nativeGlass(in: targetItem)) === originalGlass)

        let partial = CGRect(
            x: target.rect.minX + target.rect.width - 8,
            y: target.rect.minY + 8,
            width: 72,
            height: target.rect.height - 16
        )
        host.setGlassViewport(partial)
        CATransaction.flush()

        XCTAssertFalse(originalGlass.isHidden, "Partially visible native glass must stay rendered")
        XCTAssertTrue(isActuallyVisible(originalGlass))
        XCTAssertTrue(try XCTUnwrap(nativeGlass(in: targetItem)) === originalGlass)

        host.setGlassViewport(offscreen)
        CATransaction.flush()
        XCTAssertTrue(originalGlass.isHidden)

        host.setGlassViewport(partial)
        CATransaction.flush()

        let restoredGlass = try XCTUnwrap(nativeGlass(in: targetItem))
        XCTAssertTrue(
            restoredGlass === originalGlass,
            "Scrolling back must restore the same native glass instance"
        )
        XCTAssertFalse(restoredGlass.isHidden)
        XCTAssertTrue(isActuallyVisible(restoredGlass))

        host.setGlassViewport(offscreen)
        CATransaction.flush()
        XCTAssertTrue(originalGlass.isHidden)

        host.setGlassViewport(nil)
        CATransaction.flush()

        XCTAssertFalse(originalGlass.isHidden, "Clearing the viewport must restore native glass")
        XCTAssertTrue(isActuallyVisible(originalGlass))

        host.setGlassViewport(partial)
        host.setPlateHidden(true, for: target.id)
        CATransaction.flush()
        XCTAssertTrue(targetItem.isHidden)
        XCTAssertFalse(isActuallyVisible(originalGlass))

        host.setGlassViewport(offscreen)
        CATransaction.flush()
        XCTAssertTrue(targetItem.isHidden)

        host.setGlassViewport(partial)
        CATransaction.flush()
        XCTAssertTrue(
            targetItem.isHidden,
            "Viewport culling must not clear business hidden state"
        )
        XCTAssertFalse(isActuallyVisible(originalGlass))

        host.setGlassViewport(nil)
        CATransaction.flush()
        XCTAssertTrue(
            targetItem.isHidden,
            "Clearing the viewport must not clear business hidden state"
        )
        XCTAssertFalse(isActuallyVisible(originalGlass))

        host.setPlateHidden(false, for: target.id)
        CATransaction.flush()
        XCTAssertFalse(targetItem.isHidden)
        XCTAssertFalse(originalGlass.isHidden)
        XCTAssertTrue(isActuallyVisible(originalGlass))

        host.setGlassViewport(offscreen)
        host.setPlateHidden(true, for: target.id)
        host.setPlateHidden(false, for: target.id)
        CATransaction.flush()
        XCTAssertFalse(targetItem.isHidden)
        XCTAssertFalse(isActuallyVisible(originalGlass))
    }
}
