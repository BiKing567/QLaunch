import AppKit
import QuartzCore
import XCTest
@testable import QLaunchpad
import QLaunchpadCore

@MainActor
final class WindowFolderAnimationBaselineTests: XCTestCase {
    private typealias Fixture = (
        window: NSWindow,
        container: NSView,
        host: FolderGlassHostView,
        plates: [FolderPlateModel]
    )

    private struct VisibleCadenceFixture {
        let window: NSWindow
        let container: NSView
        let depthGroup: FolderDepthGroup
        let host: FolderGlassHostView
        let plates: [FolderPlateModel]
        let panelSize: CGSize
    }

    private struct DefaultsSnapshot {
        private let values: [(key: String, value: Any?)]

        init(keys: [String], defaults: UserDefaults = .standard) {
            values = keys.map { ($0, defaults.object(forKey: $0)) }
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

    private enum CadencePhase: String {
        case opening
        case closing
    }

    private struct CadenceSample {
        let cycle: Int
        let phase: CadencePhase
        let phaseFrame: Int
        let progress: Double
        let intervalMs: Double
        let renderMs: Double
        let linkPeriodMs: Double
    }

    @MainActor
    private final class OpenCloseCadenceDriver: NSObject {
        let totalCycles: Int
        let warmupCycles: Int
        let openDuration: CFTimeInterval
        let closeDuration: CFTimeInterval
        var onFrame: ((CadencePhase, CGFloat) -> Void)?
        private(set) var samples: [CadenceSample] = []
        private(set) var finished = false

        private var phase: CadencePhase = .opening
        private var phaseStart: CFTimeInterval?
        private var previousCallbackTime: CFTimeInterval?
        private var cycle = 0
        private var phaseFrame = 0

        init(
            totalCycles: Int,
            warmupCycles: Int,
            openDuration: CFTimeInterval,
            closeDuration: CFTimeInterval
        ) {
            self.totalCycles = totalCycles
            self.warmupCycles = warmupCycles
            self.openDuration = openDuration
            self.closeDuration = closeDuration
        }

        @objc func displayLinkFired(_ link: CADisplayLink) {
            guard !finished else { return }
            let callbackTime = CACurrentMediaTime()
            let intervalMs = previousCallbackTime.map {
                max(0, (callbackTime - $0) * 1_000)
            }
            previousCallbackTime = callbackTime
            if phaseStart == nil {
                phaseStart = callbackTime
            }

            let start = phaseStart ?? callbackTime
            let duration = phase == .opening ? openDuration : closeDuration
            let raw = min(max((callbackTime - start) / max(duration, 0.001), 0), 1)
            let eased = 1 - pow(1 - raw, 3)
            let progress = phase == .opening ? eased : 1 - eased

            let renderStart = CACurrentMediaTime()
            onFrame?(phase, CGFloat(progress))
            let renderMs = (CACurrentMediaTime() - renderStart) * 1_000

            if cycle >= warmupCycles, let intervalMs {
                samples.append(
                    CadenceSample(
                        cycle: cycle - warmupCycles,
                        phase: phase,
                        phaseFrame: phaseFrame,
                        progress: progress,
                        intervalMs: intervalMs,
                        renderMs: renderMs,
                        linkPeriodMs: link.duration * 1_000
                    )
                )
            }
            phaseFrame += 1

            guard raw >= 1 else { return }
            if phase == .opening {
                phase = .closing
                phaseStart = callbackTime
                phaseFrame = 0
            } else {
                cycle += 1
                if cycle >= totalCycles {
                    finished = true
                    link.invalidate()
                    return
                }
                phase = .opening
                phaseStart = callbackTime
                phaseFrame = 0
            }
        }
    }

    private enum BenchmarkVariant: String, CaseIterable {
        case individualTransform
        case groupComposite
    }

    private enum ExitBenchmarkVariant: String, CaseIterable {
        case individualTransform
        case groupComposite
    }

    private final class Times: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [CFTimeInterval] = []

        func append(_ value: CFTimeInterval) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        func snapshot() -> [CFTimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func sortedValues(_ input: [Double]) -> [Double] {
        input.sorted()
    }

    private func percentile(_ input: [Double], _ fraction: Double) -> Double {
        let values = sortedValues(input)
        guard !values.isEmpty else { return 0 }
        let index = min(values.count - 1, Int((Double(values.count - 1) * fraction).rounded()))
        return values[index]
    }

    private func median(_ input: [Double]) -> Double {
        percentile(input, 0.5)
    }

    private func stats(_ input: [Double]) -> String {
        guard !input.isEmpty else { return "n=0" }
        return String(
            format: "n=%d median=%.3f p95=%.3f max=%.3f",
            input.count,
            percentile(input, 0.5),
            percentile(input, 0.95),
            sortedValues(input).last ?? 0
        )
    }

    private func earlyPlates(
        _ base: [FolderPlateModel],
        bounds: CGRect,
        progress: CGFloat,
        excluding id: String,
        reusable: Bool
    ) -> [FolderPlateModel] {
        let local = min(max(progress, 0), 1)
        let recede = 1 - 0.09 * local
        let scale = 1 - 0.05 * local
        let alpha = Float(max(0, 1 - local / 0.22))
        return base.compactMap { plate in
            guard plate.id != id else { return nil }
            let center = CGPoint(
                x: bounds.midX + (plate.rect.midX - bounds.midX) * recede,
                y: bounds.midY + (plate.rect.midY - bounds.midY) * recede
            )
            let width = plate.rect.width * scale
            let height = plate.rect.height * scale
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
                iconSize: plate.iconSize * scale,
                reusesExistingPresentation: reusable
            )
        }
    }

    private func makeFixture(folderCount: Int) throws -> Fixture {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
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
        window.level = .normal
        let container = NSView(frame: bounds)
        let host = FolderGlassHostView(frame: bounds)
        host.usesNativeGlassBlur = true
        host.usesIndividualDepthBlur = false
        host.usesWholePlateScrollBlur = false
        container.addSubview(host)
        window.contentView = container
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        window.orderFrontRegardless()
        container.layoutSubtreeIfNeeded()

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
        let appearance = host.effectiveAppearance.name.rawValue
        for (index, url) in urls.enumerated() {
            let app = AppInfo(
                id: "warm-\(index)",
                name: "Warm \(index)",
                url: url,
                bundleIdentifier: "bench.warm.\(index)"
            )
            _ = AppIconImageProvider.shared.cgImage(
                for: app,
                appearanceName: appearance,
                allowCreate: true
            )
        }

        var plates: [FolderPlateModel] = []
        for folder in 0..<folderCount {
            let members: [AppInfo] = (0..<FolderPreviewLayout.capacity).map { slot in
                let index = (folder + slot) % urls.count
                return AppInfo(
                    id: "bench.folder.\(folder).app.\(slot)",
                    name: "App \(slot)",
                    url: urls[index],
                    bundleIdentifier: "bench.folder.\(folder).\(slot)"
                )
            }
            let rect = CGRect(
                x: 48 + CGFloat(folder % 8) * 168,
                y: 48 + CGFloat(folder / 8) * 160,
                width: 104,
                height: 104
            )
            plates.append(FolderPlateModel(
                id: "folder-\(folder)",
                rect: rect,
                alpha: 1,
                members: members,
                previewVisible: true,
                iconSize: 128
            ))
        }
        return (window, container, host, plates)
    }

    private func makeVisibleHalfScreenFixture(
        folderCount: Int,
        token: String
    ) throws -> VisibleCadenceFixture {
        _ = NSApplication.shared
        let visibleFrame = NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let panelSize = HalfScreenPanelMetrics.automaticFrame(
            in: visibleFrame,
            minimumHeight: HalfScreenPanelMetrics.minimumHeight
        ).size
        let panelFrame = HalfScreenPanelMetrics.centeredFrame(
            for: panelSize,
            in: visibleFrame
        )
        let windowFrame = HalfScreenPanelMetrics.windowFrame(for: panelFrame)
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
        window.level = .normal

        let root = NSView(frame: CGRect(origin: .zero, size: windowFrame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(
            calibratedRed: 0.06,
            green: 0.08,
            blue: 0.11,
            alpha: 1
        ).cgColor
        let panelBounds = CGRect(origin: .zero, size: panelSize)
        let panelInWindow = CGRect(
            x: (windowFrame.width - panelSize.width) * 0.5,
            y: (windowFrame.height - panelSize.height) * 0.5,
            width: panelSize.width,
            height: panelSize.height
        )
        let depthGroup = FolderDepthGroup(frame: panelInWindow)
        let backdrop = makeSyntheticBackdropView(frame: panelBounds)
        depthGroup.addSubview(backdrop)
        let host = FolderGlassHostView(frame: panelBounds)
        host.usesNativeGlassBlur = false
        host.usesIndividualDepthBlur = false
        host.usesWholePlateScrollBlur = true
        host.depthOverscan = 0
        depthGroup.addSubview(host)
        root.addSubview(depthGroup)
        window.contentView = root
        window.setFrame(windowFrame, display: false)
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()

        let sourcePrefix = "/private/tmp/qlaunch-synthetic-\(token)"
        let urls = (0..<9).map {
            URL(fileURLWithPath: "\(sourcePrefix)-source-\($0).app")
        }
        let appearance = host.effectiveAppearance.name.rawValue
        for (index, url) in urls.enumerated() {
            let app = AppInfo(
                id: "cadence-source-\(index)",
                name: "Synthetic \(index)",
                url: url,
                bundleIdentifier: "bench.qlaunch.synthetic.source.\(index)"
            )
            _ = AppIconImageProvider.shared.cgImage(
                for: app,
                appearanceName: appearance,
                allowCreate: true
            )
        }

        let columns = 6
        let tileSize: CGFloat = 104
        let horizontalInset: CGFloat = 44
        let verticalInset: CGFloat = 44
        let horizontalStep = max(
            tileSize,
            (panelSize.width - horizontalInset * 2 - tileSize) / CGFloat(columns - 1)
        )
        let rows = max(1, Int(ceil(Double(folderCount) / Double(columns))))
        let verticalStep = max(
            tileSize,
            (panelSize.height - verticalInset * 2 - tileSize) / CGFloat(max(rows - 1, 1))
        )

        let plates = (0..<folderCount).map { folder in
            let members = (0..<FolderPreviewLayout.capacity).map { slot in
                let sourceIndex = (folder + slot) % urls.count
                return AppInfo(
                    id: "cadence-\(token)-folder-\(folder)-app-\(slot)",
                    name: "Synthetic \(slot)",
                    url: urls[sourceIndex],
                    bundleIdentifier: "bench.qlaunch.synthetic.\(token).\(folder).\(slot)"
                )
            }
            let column = folder % columns
            let row = folder / columns
            return FolderPlateModel(
                id: "cadence-\(token)-folder-\(folder)",
                rect: CGRect(
                    x: horizontalInset + CGFloat(column) * horizontalStep,
                    y: verticalInset + CGFloat(row) * verticalStep,
                    width: tileSize,
                    height: tileSize
                ),
                alpha: 1,
                members: members,
                previewVisible: true,
                iconSize: 128
            )
        }
        return VisibleCadenceFixture(
            window: window,
            container: root,
            depthGroup: depthGroup,
            host: host,
            plates: plates,
            panelSize: panelSize
        )
    }

    private func makeSyntheticBackdropView(frame: CGRect) -> NSView {
        let backdrop = NSView(frame: frame)
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor(
            calibratedRed: 0.12,
            green: 0.16,
            blue: 0.22,
            alpha: 1
        ).cgColor

        let gradient = CAGradientLayer()
        gradient.frame = backdrop.bounds
        gradient.colors = [
            NSColor(calibratedRed: 0.08, green: 0.28, blue: 0.42, alpha: 1).cgColor,
            NSColor(calibratedRed: 0.42, green: 0.12, blue: 0.28, alpha: 1).cgColor,
            NSColor(calibratedRed: 0.12, green: 0.36, blue: 0.22, alpha: 1).cgColor,
        ]
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
        backdrop.layer?.addSublayer(gradient)

        for index in 0..<18 {
            let diameter = CGFloat(70 + (index % 5) * 28)
            let marker = CALayer()
            marker.frame = CGRect(
                x: CGFloat((index * 137) % 760) + 20,
                y: CGFloat((index * 83) % 500) + 20,
                width: diameter,
                height: diameter
            )
            marker.cornerRadius = diameter * 0.5
            marker.backgroundColor = NSColor(
                calibratedHue: CGFloat(index) / 18,
                saturation: 0.48,
                brightness: 0.78,
                alpha: 0.42
            ).cgColor
            backdrop.layer?.addSublayer(marker)
        }
        return backdrop
    }

    private func closeFixture(_ fixture: Fixture) {
        fixture.host.endMotionComposite()
        fixture.host.resetSinkTransform()
        fixture.host.removeAllPlates()
        fixture.window.orderOut(nil)
        fixture.window.contentView = nil
        fixture.window.close()
    }

    private func closeVisibleCadenceFixture(_ fixture: VisibleCadenceFixture) {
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
        timeout: TimeInterval = 3
    ) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            host.update(plates: plates, removeUnused: true)
            CATransaction.flush()
            if plates.allSatisfy({ host.hasReadyPreviews(for: $0.id) }) {
                return
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        host.update(plates: plates, removeUnused: true)
        CATransaction.flush()
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func plateItemsByID(
        host: FolderGlassHostView,
        plates: [FolderPlateModel]
    ) throws -> [String: FolderGlassPlateItemView] {
        let items = allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }
        var result: [String: FolderGlassPlateItemView] = [:]
        for plate in plates {
            let matches = items.filter { item in
                abs(item.frame.minX - plate.rect.minX) < 0.5
                    && abs(item.frame.minY - plate.rect.minY) < 0.5
                    && abs(item.frame.width - plate.rect.width) < 0.5
                    && abs(item.frame.height - plate.rect.height) < 0.5
            }
            XCTAssertEqual(matches.count, 1, "Expected one view for \(plate.id)")
            if let item = matches.first {
                result[plate.id] = item
            }
        }
        return result
    }

    private func effectiveLayerState(
        of layer: CALayer?,
        upTo root: CALayer?
    ) -> (hidden: Bool, opacity: Float, scaleX: CGFloat, scaleY: CGFloat) {
        guard let layer, let root else {
            return (true, 0, 0, 0)
        }
        var hidden = false
        var opacity: Float = 1
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        var current: CALayer? = layer
        var reachedRoot = false
        while let node = current {
            hidden = hidden || node.isHidden
            opacity *= node.opacity
            scaleX *= node.transform.m11
            scaleY *= node.transform.m22
            if node === root {
                reachedRoot = true
                break
            }
            if let parent = node.superlayer {
                scaleX *= parent.sublayerTransform.m11
                scaleY *= parent.sublayerTransform.m22
            }
            current = node.superlayer
        }
        guard reachedRoot else {
            return (true, 0, 0, 0)
        }
        return (hidden, opacity, scaleX, scaleY)
    }

    private func visualState(
        of view: FolderGlassPlateItemView,
        in host: FolderGlassHostView
    ) -> (hidden: Bool, opacity: Float, scaleX: CGFloat, scaleY: CGFloat) {
        let layerState = effectiveLayerState(of: view.layer, upTo: host.layer)
        var hidden = layerState.hidden
        var current: NSView? = view
        while let node = current {
            hidden = hidden || node.isHidden
            if node === host {
                break
            }
            current = node.superview
        }
        let hasVisibleRenderingChild = view.subviews.contains { child in
            guard !child.isHidden, child.alphaValue > 0.001 else { return false }
            guard let childLayer = child.layer else { return true }
            return !childLayer.isHidden && childLayer.opacity > 0.001
        }
        hidden = hidden || !hasVisibleRenderingChild
        return (hidden, layerState.opacity, layerState.scaleX, layerState.scaleY)
    }

    private func layerStates(
        in root: CALayer
    ) -> [(layer: CALayer, depth: Int, hidden: Bool, opacity: Float, scaleX: CGFloat, scaleY: CGFloat)] {
        var result: [(layer: CALayer, depth: Int, hidden: Bool, opacity: Float, scaleX: CGFloat, scaleY: CGFloat)] = []
        func visit(
            _ layer: CALayer,
            depth: Int,
            inheritedScaleX: CGFloat,
            inheritedScaleY: CGFloat,
            inheritedOpacity: Float,
            inheritedHidden: Bool
        ) {
            let scaleX = inheritedScaleX * layer.transform.m11
            let scaleY = inheritedScaleY * layer.transform.m22
            let opacity = inheritedOpacity * layer.opacity
            let hidden = inheritedHidden || layer.isHidden
            result.append((layer, depth, hidden, opacity, scaleX, scaleY))

            let childScaleX = scaleX * layer.sublayerTransform.m11
            let childScaleY = scaleY * layer.sublayerTransform.m22
            for child in layer.sublayers ?? [] {
                visit(
                    child,
                    depth: depth + 1,
                    inheritedScaleX: childScaleX,
                    inheritedScaleY: childScaleY,
                    inheritedOpacity: opacity,
                    inheritedHidden: hidden
                )
            }
        }
        visit(root, depth: 0, inheritedScaleX: 1, inheritedScaleY: 1, inheritedOpacity: 1, inheritedHidden: false)
        return result
    }

    private func motionGroupLayer(in host: FolderGlassHostView) -> CALayer? {
        guard let root = host.layer else { return nil }
        return layerStates(in: root).first {
            $0.layer.name == "folderMotionGroup"
        }?.layer
    }

    private func assertNormalMotionGroup(
        _ group: CALayer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            CATransform3DIsIdentity(group.transform),
            "The permanent motion group must use an identity transform at rest",
            file: file,
            line: line
        )
        XCTAssertTrue(
            CATransform3DIsIdentity(group.sublayerTransform),
            "The permanent motion group must use an identity sublayer transform at rest",
            file: file,
            line: line
        )
        XCTAssertFalse(group.isHidden, file: file, line: line)
        XCTAssertEqual(group.opacity, 1, accuracy: 0.001, file: file, line: line)
    }

    private func assertMotionGroup(
        _ group: CALayer,
        in host: FolderGlassHostView,
        scale: CGFloat,
        opacity: Float,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let state = effectiveLayerState(of: group, upTo: host.layer)
        XCTAssertFalse(state.hidden, file: file, line: line)
        XCTAssertEqual(state.scaleX, scale, accuracy: 0.003, file: file, line: line)
        XCTAssertEqual(state.scaleY, scale, accuracy: 0.003, file: file, line: line)
        XCTAssertEqual(state.opacity, opacity, accuracy: 0.003, file: file, line: line)
    }

    private func nativeGlassView(in item: FolderGlassPlateItemView) -> NSView? {
        if #available(macOS 26.0, *) {
            if let glass = allSubviews(of: item).first(where: { $0 is NSGlassEffectView }) {
                return glass
            }
        }
        return allSubviews(of: item).first(where: { $0 is NSVisualEffectView })
    }

    private func isEffectivelyVisible(
        _ view: NSView,
        in host: FolderGlassHostView
    ) -> Bool {
        let layerState = effectiveLayerState(of: view.layer, upTo: host.layer)
        guard !layerState.hidden,
              layerState.opacity > 0.001,
              abs(layerState.scaleX) > 0.001,
              abs(layerState.scaleY) > 0.001 else {
            return false
        }
        var current: NSView? = view
        while let node = current {
            if node.isHidden || node.alphaValue <= 0.001 {
                return false
            }
            if node === host {
                return true
            }
            current = node.superview
        }
        return false
    }

    private func visiblePreviewLayers(
        in item: FolderGlassPlateItemView,
        host: FolderGlassHostView
    ) -> [(layer: CALayer, image: CGImage)] {
        guard isEffectivelyVisible(item, in: host),
              let root = previewRootLayer(in: item) else { return [] }
        var result: [(layer: CALayer, image: CGImage)] = []
        func visit(_ layer: CALayer) {
            let state = effectiveLayerState(of: layer, upTo: host.layer)
            if !state.hidden,
               state.opacity > 0.001,
               abs(state.scaleX) > 0.001,
               abs(state.scaleY) > 0.001,
               let contents = layer.contents,
               CFGetTypeID(contents as CFTypeRef) == CGImage.typeID,
               layerDelegatingViewsAreVisible(layer, in: host) {
                let image = unsafeBitCast(contents as CFTypeRef, to: CGImage.self)
                result.append((layer, image))
            }
            for child in layer.sublayers ?? [] {
                visit(child)
            }
        }
        visit(root)
        return result
    }

    private func previewRootLayer(in item: FolderGlassPlateItemView) -> CALayer? {
        return item.layer
    }

    private func layerDelegatingViewsAreVisible(
        _ layer: CALayer,
        in host: FolderGlassHostView
    ) -> Bool {
        var currentLayer: CALayer? = layer
        while let node = currentLayer {
            if let view = node.delegate as? NSView {
                var currentView: NSView? = view
                var isInHostHierarchy = false
                while let candidate = currentView {
                    if candidate === host {
                        isInHostHierarchy = true
                        break
                    }
                    currentView = candidate.superview
                }
                if isInHostHierarchy && !isEffectivelyVisible(view, in: host) {
                    return false
                }
            }
            currentLayer = node.superlayer
        }
        return true
    }

    private func previewImageIdentities(
        _ images: [String: CGImage]
    ) -> [String: ObjectIdentifier] {
        images.mapValues { ObjectIdentifier($0) }
    }

    private func previewLayerContents(
        in item: FolderGlassPlateItemView,
        host: FolderGlassHostView
    ) -> [ObjectIdentifier: ObjectIdentifier] {
        Dictionary(
            uniqueKeysWithValues: visiblePreviewLayers(in: item, host: host).map {
                (ObjectIdentifier($0.layer), ObjectIdentifier($0.image))
            }
        )
    }

    private func contains(_ layer: CALayer, in root: CALayer) -> Bool {
        var current: CALayer? = layer
        while let node = current {
            if node === root { return true }
            current = node.superlayer
        }
        return false
    }

    private func groupedPlateItems(
        in group: CALayer,
        host: FolderGlassHostView
    ) -> [FolderGlassPlateItemView] {
        allSubviews(of: host).compactMap { $0 as? FolderGlassPlateItemView }.filter { item in
            guard let itemLayer = item.layer else { return false }
            return contains(itemLayer, in: group)
        }
    }

    func testMotionCompositeAvailabilityAndReadiness() throws {
        let fixture = try makeFixture(folderCount: 4)
        defer { closeFixture(fixture) }
        let host = fixture.host
        let base = fixture.plates
        let targetID = try XCTUnwrap(base.first?.id)

        host.update(plates: base, removeUnused: true)
        waitForReadyPreviews(host: host, plates: base)
        XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
        let motionGroup = try XCTUnwrap(
            motionGroupLayer(in: host),
            "The permanent folderMotionGroup layer must exist before motion begins"
        )
        assertNormalMotionGroup(motionGroup)

        host.removeAllPlates()
        let three = Array(base.prefix(3))
        host.update(plates: three, removeUnused: true)
        waitForReadyPreviews(host: host, plates: three)
        XCTAssertFalse(host.beginMotionComposite(excluding: targetID))
        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        assertNormalMotionGroup(motionGroup)

        host.update(plates: base, removeUnused: true)
        waitForReadyPreviews(host: host, plates: base)
        host.setPlateHidden(true, for: targetID)
        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        XCTAssertTrue(host.hasMotionComposite)
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        let groupedItems = groupedPlateItems(in: motionGroup, host: host)
        XCTAssertEqual(
            groupedItems.filter { !$0.isHidden }.count,
            base.count - 1
        )
        XCTAssertEqual(groupedItems.count, base.count)
        let hiddenTarget = try XCTUnwrap(
            plateItemsByID(host: host, plates: base)[targetID]
        )
        XCTAssertTrue(hiddenTarget.isHidden)
        let hiddenGlass = try XCTUnwrap(nativeGlassView(in: hiddenTarget))
        XCTAssertFalse(isEffectivelyVisible(hiddenGlass, in: host))
        host.endMotionComposite()
        XCTAssertFalse(host.hasMotionComposite)
        assertNormalMotionGroup(motionGroup)
        XCTAssertEqual(groupedPlateItems(in: motionGroup, host: host).count, base.count)

        host.setPlateHidden(false, for: targetID)
        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        XCTAssertTrue(host.hasMotionComposite)
        host.endMotionComposite()
        XCTAssertFalse(host.hasMotionComposite)
        assertNormalMotionGroup(motionGroup)

        let token = UUID().uuidString
        let missing = AppInfo(
            id: "not-ready-\(token)",
            name: "Not Ready",
            url: URL(fileURLWithPath: "/private/tmp/qlaunch-missing-\(token).app"),
            bundleIdentifier: "test.qlaunch.missing.\(token)"
        )
        var unready = base
        let replaced = base[1]
        unready[1] = FolderPlateModel(
            id: replaced.id,
            rect: replaced.rect,
            alpha: replaced.alpha,
            members: [missing],
            previewVisible: true,
            iconSize: replaced.iconSize
        )
        host.update(plates: unready, removeUnused: true)
        XCTAssertFalse(host.hasReadyPreviews(for: replaced.id))
        XCTAssertFalse(host.beginMotionComposite(excluding: targetID))
        XCTAssertFalse(host.hasMotionComposite)
        assertNormalMotionGroup(motionGroup)

        host.update(plates: base, removeUnused: true)
        waitForReadyPreviews(host: host, plates: base)
        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        host.endMotionComposite()
        assertNormalMotionGroup(motionGroup)
    }

    func testMotionCompositeExcludesTargetTransformsRestoresAndInvalidates() throws {
        let fixture = try makeFixture(folderCount: 6)
        defer { closeFixture(fixture) }
        let host = fixture.host
        let base = fixture.plates
        let targetID = base[0].id

        XCTAssertTrue(host.usesNativeGlassBlur)
        host.update(plates: base, removeUnused: true)
        waitForReadyPreviews(host: host, plates: base)
        XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
        let items = try plateItemsByID(host: host, plates: base)
        let targetItem = try XCTUnwrap(items[targetID])
        let motionGroup = try XCTUnwrap(
            motionGroupLayer(in: host),
            "The permanent folderMotionGroup layer must exist in the resting state"
        )
        assertNormalMotionGroup(motionGroup)

        struct PlateSnapshot {
            let item: FolderGlassPlateItemView
            let glass: NSView
            let previewImages: [String: ObjectIdentifier]
            let previewLayers: [ObjectIdentifier: ObjectIdentifier]
        }
        var snapshots: [String: PlateSnapshot] = [:]
        for plate in base {
            let item = try XCTUnwrap(items[plate.id])
            let glass = try XCTUnwrap(
                nativeGlassView(in: item),
                "\(plate.id) must retain its native glass view"
            )
            if #available(macOS 26.0, *) {
                XCTAssertTrue(glass is NSGlassEffectView)
            } else {
                XCTAssertTrue(glass is NSVisualEffectView)
            }
            XCTAssertTrue(isEffectivelyVisible(glass, in: host))
            let images = item.previewImages()
            XCTAssertFalse(images.isEmpty, "\(plate.id) must render its preview")
            let layers = previewLayerContents(in: item, host: host)
            XCTAssertFalse(layers.isEmpty, "\(plate.id) must have a visible preview layer")
            snapshots[plate.id] = PlateSnapshot(
                item: item,
                glass: glass,
                previewImages: previewImageIdentities(images),
                previewLayers: layers
            )
        }

        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        XCTAssertTrue(host.hasMotionComposite)
        CATransaction.flush()
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        XCTAssertEqual(
            groupedPlateItems(in: motionGroup, host: host).count,
            base.count - 1
        )
        XCTAssertFalse(
            groupedPlateItems(in: motionGroup, host: host).contains(targetItem)
        )

        let testScale: CGFloat = 0.92
        let testOpacity: Float = 0.55
        host.updateMotionComposite(scale: testScale, opacity: testOpacity)
        CATransaction.flush()
        assertMotionGroup(
            motionGroup,
            in: host,
            scale: testScale,
            opacity: testOpacity
        )

        let targetState = visualState(of: targetItem, in: host)
        XCTAssertFalse(targetState.hidden)
        XCTAssertGreaterThan(targetState.opacity, 0.99)
        XCTAssertEqual(targetState.scaleX, 1, accuracy: 0.001)
        XCTAssertEqual(targetState.scaleY, 1, accuracy: 0.001)
        let targetGlass = try XCTUnwrap(snapshots[targetID]?.glass)
        let targetGlassState = effectiveLayerState(of: targetGlass.layer, upTo: host.layer)
        XCTAssertFalse(targetGlassState.hidden)
        XCTAssertGreaterThan(targetGlassState.opacity, 0.99)
        XCTAssertEqual(targetGlassState.scaleX, 1, accuracy: 0.001)
        XCTAssertEqual(targetGlassState.scaleY, 1, accuracy: 0.001)
        XCTAssertTrue(isEffectivelyVisible(targetGlass, in: host))

        for plate in base where plate.id != targetID {
            let snapshot = try XCTUnwrap(snapshots[plate.id])
            XCTAssertTrue(try plateItemsByID(host: host, plates: [plate])[plate.id] === snapshot.item)
            let glass = try XCTUnwrap(nativeGlassView(in: snapshot.item))
            XCTAssertTrue(glass === snapshot.glass)
            XCTAssertTrue(
                contains(try XCTUnwrap(glass.layer), in: motionGroup),
                "\(plate.id) native glass must move with the permanent group"
            )
            XCTAssertTrue(
                isEffectivelyVisible(glass, in: host),
                "\(plate.id) native glass must stay visible during group motion"
            )
            XCTAssertTrue(snapshot.item.hasReadyPreviews)
            XCTAssertEqual(
                previewImageIdentities(snapshot.item.previewImages()),
                snapshot.previewImages,
                "\(plate.id) preview contents must keep their identity"
            )
            XCTAssertEqual(
                previewLayerContents(in: snapshot.item, host: host),
                snapshot.previewLayers,
                "\(plate.id) must keep the same visible preview layers"
            )
            let state = visualState(of: snapshot.item, in: host)
            XCTAssertFalse(state.hidden)
            XCTAssertEqual(state.opacity, testOpacity, accuracy: 0.003)
            XCTAssertEqual(state.scaleX, testScale, accuracy: 0.003)
            XCTAssertEqual(state.scaleY, testScale, accuracy: 0.003)
        }

        host.endMotionComposite()
        CATransaction.flush()
        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        assertNormalMotionGroup(motionGroup)
        XCTAssertEqual(groupedPlateItems(in: motionGroup, host: host).count, base.count)
        for plate in base {
            let item = try XCTUnwrap(items[plate.id])
            let snapshot = try XCTUnwrap(snapshots[plate.id])
            XCTAssertTrue(item === snapshot.item)
            let glass = try XCTUnwrap(nativeGlassView(in: item))
            XCTAssertTrue(glass === snapshot.glass)
            XCTAssertTrue(isEffectivelyVisible(glass, in: host))
            XCTAssertEqual(
                previewImageIdentities(item.previewImages()),
                snapshot.previewImages
            )
            XCTAssertEqual(
                previewLayerContents(in: item, host: host),
                snapshot.previewLayers
            )
            let state = visualState(of: item, in: host)
            XCTAssertFalse(state.hidden, "\(plate.id) was not restored")
            XCTAssertGreaterThan(state.opacity, 0.99)
            XCTAssertEqual(state.scaleX, 1, accuracy: 0.001)
            XCTAssertEqual(state.scaleY, 1, accuracy: 0.001)
        }

        host.updateMotionComposite(scale: 0.8, opacity: 0.25)
        CATransaction.flush()
        XCTAssertFalse(host.hasMotionComposite)
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        assertNormalMotionGroup(motionGroup)

        var moved = base
        let movedPlate = base[1]
        moved[1] = FolderPlateModel(
            id: movedPlate.id,
            rect: movedPlate.rect.offsetBy(dx: 120, dy: 90),
            alpha: movedPlate.alpha,
            members: movedPlate.members,
            previewVisible: movedPlate.previewVisible,
            iconSize: movedPlate.iconSize
        )
        host.update(plates: moved, removeUnused: true)
        let movedItem = try XCTUnwrap(items[movedPlate.id])
        XCTAssertEqual(movedItem.frame.minX, moved[1].rect.minX, accuracy: 0.001)
        XCTAssertEqual(movedItem.frame.minY, moved[1].rect.minY, accuracy: 0.001)
        XCTAssertEqual(movedItem.frame.width, moved[1].rect.width, accuracy: 0.001)
        XCTAssertEqual(movedItem.frame.height, moved[1].rect.height, accuracy: 0.001)
        assertNormalMotionGroup(motionGroup)

        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        XCTAssertTrue(host.hasMotionComposite)
        host.updateMotionComposite(scale: testScale, opacity: testOpacity)
        CATransaction.flush()
        assertMotionGroup(
            motionGroup,
            in: host,
            scale: testScale,
            opacity: testOpacity
        )

        host.update(plates: moved, removeUnused: true)
        CATransaction.flush()
        XCTAssertFalse(
            host.hasMotionComposite,
            "A plate update must invalidate the active group motion"
        )
        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
        assertNormalMotionGroup(motionGroup)

        XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
        host.updateMotionComposite(scale: testScale, opacity: testOpacity)
        host.endMotionComposite()
        CATransaction.flush()
        XCTAssertFalse(host.hasMotionComposite)
        assertNormalMotionGroup(motionGroup)
    }

    func testWindowFolderCloseRestoresBackgroundAfterCompositeHandoff() throws {
        for folderCount in [4, 24] {
            do {
                let fixture = try makeFixture(folderCount: folderCount)
                defer { closeFixture(fixture) }
                let window = fixture.window
                let container = fixture.container
                let host = fixture.host
                let base = fixture.plates
                let targetID = base[0].id

                host.update(plates: base, removeUnused: true)
                waitForReadyPreviews(host: host, plates: base)
                XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
                let motionGroup = try XCTUnwrap(motionGroupLayer(in: host))
                assertNormalMotionGroup(motionGroup)
                host.setPlateHidden(true, for: targetID)

                container.isHidden = true
                window.displayIfNeeded()
                CATransaction.flush()
                XCTAssertTrue(host.beginMotionComposite(excluding: targetID))
                host.updateMotionComposite(scale: 1 - 0.09 * 0.22, opacity: 0)
                container.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
                container.isHidden = false

                for frame in 0..<24 {
                    let progress = 0.22 * CGFloat(23 - frame) / 24
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    host.updateMotionComposite(
                        scale: 1 - 0.09 * progress,
                        opacity: Float(max(0, 1 - progress / 0.22))
                    )
                    container.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    CATransaction.flush()
                    CATransaction.commit()
                }

                XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
                assertMotionGroup(motionGroup, in: host, scale: 1, opacity: 1)
                assertNormalMotionGroup(motionGroup)

                host.endMotionComposite()
                CATransaction.flush()
                XCTAssertFalse(host.hasMotionComposite)
                XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
                assertNormalMotionGroup(motionGroup)

                let items = try plateItemsByID(host: host, plates: base)
                for plate in base where plate.id != targetID {
                    let item = try XCTUnwrap(items[plate.id])
                    let state = visualState(of: item, in: host)
                    XCTAssertFalse(
                        state.hidden,
                        "\(plate.id) was not restored for folder count \(folderCount)"
                    )
                    XCTAssertGreaterThan(state.opacity, 0.99)
                    XCTAssertEqual(state.scaleX, 1, accuracy: 0.001)
                    XCTAssertEqual(state.scaleY, 1, accuracy: 0.001)
                    let glass = try XCTUnwrap(nativeGlassView(in: item))
                    XCTAssertTrue(isEffectivelyVisible(glass, in: host))
                }
                let targetState = visualState(of: try XCTUnwrap(items[targetID]), in: host)
                XCTAssertTrue(
                    targetState.hidden,
                    "The source folder must remain hidden after closing"
                )
            }
        }
    }

    func testWindowFolderCloseAnimationBaseline() throws {
        guard ProcessInfo.processInfo.environment["QL_ANIM_BASELINE"] == "1" else {
            throw XCTSkip("Set QL_ANIM_BASELINE=1")
        }
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.releaseDomain)
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.developmentDomain)

        let outputPath = ProcessInfo.processInfo.environment["QL_ANIM_CLOSE_OUT"]
            ?? "/private/tmp/ql-folder-close-animation-baseline.csv"
        try "folders,variant,phase,frame,wall_ms\n".write(
            toFile: outputPath, atomically: true, encoding: .utf8
        )
        var csvRows: [String] = []

        for folderCount in [4, 24] {
            do {
                let fixture = try makeFixture(folderCount: folderCount)
                defer { closeFixture(fixture) }
                let window = fixture.window
                let container = fixture.container
                let host = fixture.host
                let base = fixture.plates
                let targetID = base[0].id

                host.update(plates: base, removeUnused: true)
                window.displayIfNeeded()
                for _ in 0..<12 {
                    host.update(plates: base, removeUnused: true)
                    CATransaction.flush()
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
                XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
                let motionGroup = try XCTUnwrap(motionGroupLayer(in: host))
                assertNormalMotionGroup(motionGroup)

                var medians: [ExitBenchmarkVariant: Double] = [:]
                var p95s: [ExitBenchmarkVariant: Double] = [:]
                var prepareMedians: [ExitBenchmarkVariant: Double] = [:]
                var handoffMedians: [ExitBenchmarkVariant: Double] = [:]

                for variant in ExitBenchmarkVariant.allCases {
                    var prepareSamples: [Double] = []
                    var visibleSamples: [Double] = []
                    var handoffSamples: [Double] = []
                    var beginResults: [Bool] = []

                    for cycle in 0..<5 {
                        if host.hasMotionComposite {
                            host.endMotionComposite()
                        }
                        host.update(plates: base, removeUnused: true)
                        host.setPlateHidden(true, for: targetID)
                        container.isHidden = true
                        window.displayIfNeeded()
                        CATransaction.flush()

                        let prepareStart = CACurrentMediaTime()
                        switch variant {
                        case .individualTransform:
                            let invisible = earlyPlates(
                                base,
                                bounds: host.bounds,
                                progress: 0.22,
                                excluding: targetID,
                                reusable: true
                            )
                            host.update(plates: invisible, removeUnused: true)
                        case .groupComposite:
                            beginResults.append(
                                host.beginMotionComposite(excluding: targetID)
                            )
                            host.updateMotionComposite(scale: 1 - 0.09 * 0.22, opacity: 0)
                        }
                        container.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        CATransaction.flush()
                        let prepareMs = (CACurrentMediaTime() - prepareStart) * 1_000

                        var cycleWalls: [Double] = []
                        for frame in 0..<24 {
                            let progress = 0.22 * CGFloat(23 - frame) / 24
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            let start = CACurrentMediaTime()
                            autoreleasepool {
                                if frame == 0 {
                                    container.isHidden = false
                                }
                                switch variant {
                                case .individualTransform:
                                    let restored = earlyPlates(
                                        base,
                                        bounds: host.bounds,
                                        progress: progress,
                                        excluding: targetID,
                                        reusable: true
                                    )
                                    host.update(plates: restored, removeUnused: true)
                                case .groupComposite:
                                    host.updateMotionComposite(
                                        scale: 1 - 0.09 * progress,
                                        opacity: Float(max(0, 1 - progress / 0.22))
                                    )
                                }
                                container.layoutSubtreeIfNeeded()
                                window.displayIfNeeded()
                                CATransaction.flush()
                            }
                            CATransaction.commit()
                            cycleWalls.append((CACurrentMediaTime() - start) * 1_000)
                        }

                        var handoffMs = 0.0
                        if variant == .groupComposite {
                            XCTAssertTrue(
                                host.hasMotionComposite,
                                "Group composite did not activate for folder count \(folderCount)"
                            )
                            XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
                            let handoffStart = CACurrentMediaTime()
                            host.endMotionComposite()
                            CATransaction.flush()
                            handoffMs = (CACurrentMediaTime() - handoffStart) * 1_000
                            XCTAssertFalse(host.hasMotionComposite)
                            assertNormalMotionGroup(motionGroup)
                        }

                        if cycle >= 2 {
                            prepareSamples.append(prepareMs)
                            visibleSamples.append(contentsOf: cycleWalls)
                            if variant == .groupComposite {
                                handoffSamples.append(handoffMs)
                            }
                            csvRows.append(
                                String(
                                    format: "%d,%@,prepare,-1,%.6f\n",
                                    folderCount,
                                    variant.rawValue,
                                    prepareMs
                                )
                            )
                            for (frame, wall) in cycleWalls.enumerated() {
                                csvRows.append(
                                    String(
                                        format: "%d,%@,visible,%d,%.6f\n",
                                        folderCount,
                                        variant.rawValue,
                                        frame,
                                        wall
                                    )
                                )
                            }
                            if variant == .groupComposite {
                                csvRows.append(
                                    String(
                                        format: "%d,%@,handoff,23,%.6f\n",
                                        folderCount,
                                        variant.rawValue,
                                        handoffMs
                                    )
                                )
                            }
                        }
                    }

                    if variant == .groupComposite {
                        XCTAssertEqual(beginResults.count, 5)
                        XCTAssertTrue(
                            beginResults.allSatisfy { $0 },
                            "beginMotionComposite must hit on every closing animation"
                        )
                    }

                    medians[variant] = median(visibleSamples)
                    p95s[variant] = percentile(visibleSamples, 0.95)
                    prepareMedians[variant] = median(prepareSamples)
                    if !handoffSamples.isEmpty {
                        handoffMedians[variant] = median(handoffSamples)
                    }
                    print(
                        "QL_CLOSE_BASELINE folders=\(folderCount) variant=\(variant.rawValue) "
                            + "prepare_ms[\(stats(prepareSamples))] "
                            + "visible_ms[\(stats(visibleSamples))] "
                            + "final_handoff_ms[\(stats(handoffSamples))]"
                    )
                }

                if let individualMedian = medians[.individualTransform],
                   let compositeMedian = medians[.groupComposite],
                   let individualP95 = p95s[.individualTransform],
                   let compositeP95 = p95s[.groupComposite],
                   let individualPrepare = prepareMedians[.individualTransform],
                   let compositePrepare = prepareMedians[.groupComposite],
                   let compositeHandoff = handoffMedians[.groupComposite] {
                    let medianSpeedup = individualMedian / max(compositeMedian, 0.000_001)
                    let p95Speedup = individualP95 / max(compositeP95, 0.000_001)
                    print(
                        String(
                            format: "QL_CLOSE_SUMMARY folders=%d visible_median_speedup=%.2fx "
                                + "visible_p95_speedup=%.2fx prepare_delta_ms=%.3f "
                                + "composite_final_handoff_ms=%.3f",
                            folderCount,
                            medianSpeedup,
                            p95Speedup,
                            compositePrepare - individualPrepare,
                            compositeHandoff
                        )
                    )
                }
            }
        }
        try (["folders,variant,phase,frame,wall_ms\n"] + csvRows)
            .joined()
            .write(toFile: outputPath, atomically: true, encoding: .utf8)
    }

    func testHalfScreenQualityVisibleWindowFolderOpenCloseCadenceBaseline() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["QL_ANIM_BASELINE"] == "1" else {
            throw XCTSkip("Set QL_ANIM_BASELINE=1")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard home.hasPrefix("/private/tmp/") || home.hasPrefix("/tmp/") else {
            XCTFail(
                "Use CFFIXED_USER_HOME and HOME under /private/tmp; got \(home)"
            )
            return
        }
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.releaseDomain)
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.developmentDomain)

        let cycles = max(1, Int(environment["QL_ANIM_CYCLES"] ?? "") ?? 20)
        let warmupCycles = max(0, Int(environment["QL_ANIM_WARMUP"] ?? "") ?? 3)
        let outputPath = environment["QL_ANIM_CADENCE_OUT"]
            ?? "/private/tmp/ql-window-folder-animation-cadence.csv"
        let defaults = UserDefaults.standard
        let preferences = DefaultsSnapshot(
            keys: [
                IconRenderQuality.defaultsKey,
                LaunchpadPanelMode.defaultsKey,
            ],
            defaults: defaults
        )
        defer { preferences.restore(defaults: defaults) }
        defaults.set(IconRenderQuality.quality.rawValue, forKey: IconRenderQuality.defaultsKey)
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        XCTAssertEqual(IconRenderQuality.current, .quality)
        XCTAssertEqual(LaunchpadPanelMode.current, .halfScreen)

        let token = UUID().uuidString
        let fixture = try makeVisibleHalfScreenFixture(
            folderCount: 24,
            token: token
        )
        defer { closeVisibleCadenceFixture(fixture) }
        let host = fixture.host
        let base = fixture.plates
        let header: CGFloat = 86

        XCTAssertTrue(fixture.window.isVisible, "The benchmark window must be on-screen")
        XCTAssertTrue(
            fixture.window.frame.intersects(fixture.window.screen?.visibleFrame ?? .zero),
            "The benchmark window must be visible on a display"
        )
        XCTAssertEqual(base.count, 24)
        XCTAssertFalse(host.usesNativeGlassBlur)
        XCTAssertTrue(host.usesWholePlateScrollBlur)
        XCTAssertFalse(host.usesIndividualDepthBlur)

        host.update(plates: base, removeUnused: true)
        CATransaction.flush()
        let readyDeadline = Date(timeIntervalSinceNow: 5)
        while !base.allSatisfy({ host.hasReadyPreviews(for: $0.id) }) && Date() < readyDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
        host.applySinkTransform(
            FolderDepthBackdropView.sinkTransform(progress: 0).transform,
            progress: 0
        )
        fixture.window.displayIfNeeded()
        CATransaction.flush()

        let screen = fixture.window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            throw XCTSkip("No visible NSScreen for display-link timing")
        }
        let maxFramesPerSecond = max(60, screen.maximumFramesPerSecond)
        let configuredPeriodMs = 1_000 / Double(maxFramesPerSecond)
        let driver = OpenCloseCadenceDriver(
            totalCycles: warmupCycles + cycles,
            warmupCycles: warmupCycles,
            openDuration: 0.46,
            closeDuration: 0.38
        )
        let displayLink = screen.displayLink(
            target: driver,
            selector: #selector(OpenCloseCadenceDriver.displayLinkFired(_:))
        )
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60,
            maximum: Float(maxFramesPerSecond),
            preferred: Float(maxFramesPerSecond)
        )
        driver.onFrame = { [
            weak host,
            weak window = fixture.window,
            weak container = fixture.container,
            weak depthGroup = fixture.depthGroup
        ] _, progress in
            guard let host, let window, let container, let depthGroup else { return }
            let sink = FolderDepthBackdropView.sinkTransform(progress: progress)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            depthGroup.update(
                progress: progress,
                edge: 0,
                header: header,
                scale: window.backingScaleFactor
            )
            host.applySinkTransform(sink.transform, progress: progress)
            container.layoutSubtreeIfNeeded()
            window.contentView?.needsDisplay = true
            window.displayIfNeeded()
            CATransaction.flush()
            CATransaction.commit()
        }
        displayLink.add(to: .main, forMode: .common)

        let expectedSeconds = Double(warmupCycles + cycles) * (0.46 + 0.38)
        let deadline = Date(timeIntervalSinceNow: expectedSeconds + 15)
        while !driver.finished && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        displayLink.invalidate()
        driver.onFrame = nil
        XCTAssertTrue(
            driver.finished,
            "Display-link benchmark timed out before completing \(cycles) cycles"
        )

        let samples = driver.samples
        XCTAssertFalse(samples.isEmpty)
        let intervals = samples.map(\.intervalMs)
        let renderTimes = samples.map(\.renderMs)
        let positiveLinkPeriods = samples.map(\.linkPeriodMs).filter { $0 > 0 }
        let nominalPeriodMs = positiveLinkPeriods.isEmpty
            ? configuredPeriodMs
            : median(positiveLinkPeriods)
        let overBudgetCount = intervals.filter {
            $0 > nominalPeriodMs * 1.5
        }.count
        let droppedFrameEstimate = intervals.reduce(0) { total, interval in
            total + max(0, Int((interval / nominalPeriodMs).rounded()) - 1)
        }

        let headerRow = [
            "cycles",
            "folders",
            "quality",
            "panel_mode",
            "phase",
            "cycle",
            "phase_frame",
            "progress",
            "callback_interval_ms",
            "render_ms",
            "nominal_period_ms",
            "over_budget",
        ].joined(separator: ",")
        let outputRows = samples.map { sample in
            let overBudget = sample.intervalMs > nominalPeriodMs * 1.5 ? 1 : 0
            return String(
                format: "%d,24,%@,%@,%@,%d,%d,%.6f,%.6f,%.6f,%.6f,%d\n",
                cycles,
                IconRenderQuality.quality.rawValue,
                LaunchpadPanelMode.halfScreen.rawValue,
                sample.phase.rawValue,
                sample.cycle,
                sample.phaseFrame,
                sample.progress,
                sample.intervalMs,
                sample.renderMs,
                nominalPeriodMs,
                overBudget
            )
        }
        try ([headerRow + "\n"] + outputRows)
            .joined()
            .write(toFile: outputPath, atomically: true, encoding: .utf8)

        let overBudgetFraction = Double(overBudgetCount) / Double(max(intervals.count, 1))
        print(
            String(
                format: "QL_HALFSCREEN_CADENCE folders=24 quality=%@ panel=%@ cycles=%d "
                    + "samples=%d window=%.0fx%.0f@%.0f screen_hz=%d nominal_ms=%.3f "
                    + "callback_interval_ms[%@] render_ms[%@] "
                    + "over_budget=%d(%.2f%%) dropped_estimate=%d output=%@",
                IconRenderQuality.quality.rawValue,
                LaunchpadPanelMode.halfScreen.rawValue,
                cycles,
                samples.count,
                fixture.panelSize.width,
                fixture.panelSize.height,
                fixture.window.backingScaleFactor,
                maxFramesPerSecond,
                nominalPeriodMs,
                stats(intervals),
                stats(renderTimes),
                overBudgetCount,
                overBudgetFraction * 100,
                droppedFrameEstimate,
                outputPath
            )
        )
        for phase in [CadencePhase.opening, .closing] {
            let phaseSamples = samples.filter { $0.phase == phase }
            let phaseIntervals = phaseSamples.map(\.intervalMs)
            let phaseRender = phaseSamples.map(\.renderMs)
            let phaseOverBudget = phaseIntervals.filter {
                $0 > nominalPeriodMs * 1.5
            }.count
            let phaseDropped = phaseIntervals.reduce(0) { total, interval in
                total + max(0, Int((interval / nominalPeriodMs).rounded()) - 1)
            }
            print(
                String(
                    format: "QL_HALFSCREEN_CADENCE_PHASE phase=%@ "
                        + "callback_interval_ms[%@] render_ms[%@] "
                        + "over_budget=%d dropped_estimate=%d",
                    phase.rawValue,
                    stats(phaseIntervals),
                    stats(phaseRender),
                    phaseOverBudget,
                    phaseDropped
                )
            )
        }
    }

    func testWindowFolderAnimationBaseline() throws {
        guard ProcessInfo.processInfo.environment["QL_ANIM_BASELINE"] == "1" else {
            throw XCTSkip("Set QL_ANIM_BASELINE=1")
        }
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.releaseDomain)
        XCTAssertFalse(Bundle.main.bundleIdentifier == LaunchpadPreferenceStore.developmentDomain)

        let outputPath = ProcessInfo.processInfo.environment["QL_ANIM_OUT"]
            ?? "/private/tmp/ql-folder-animation-baseline.csv"
        try "folders,variant,frame,wall_ms,completion_ms\n".write(
            toFile: outputPath, atomically: true, encoding: .utf8
        )
        var csvRows: [String] = []

        for folderCount in [4, 24] {
            let fixture = try makeFixture(folderCount: folderCount)
            defer { closeFixture(fixture) }
            let window = fixture.window
            let container = fixture.container
            let host = fixture.host
            let base = fixture.plates
            let targetID = base[0].id

            host.update(plates: base, removeUnused: true)
            window.displayIfNeeded()
            for _ in 0..<12 {
                host.update(plates: base, removeUnused: true)
                CATransaction.flush()
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            XCTAssertTrue(base.allSatisfy { host.hasReadyPreviews(for: $0.id) })
            let motionGroup = try XCTUnwrap(motionGroupLayer(in: host))
            assertNormalMotionGroup(motionGroup)

            var medians: [BenchmarkVariant: Double] = [:]
            var firstWalls: [BenchmarkVariant: Double] = [:]

            for variant in BenchmarkVariant.allCases {
                var wallSamples: [Double] = []
                var completionSamples: [Double] = []
                var firstWall = 0.0
                var firstCompletion = 0.0
                var beginResults: [Bool] = []

                for cycle in 0..<5 {
                    if variant == .groupComposite {
                        host.endMotionComposite()
                    }
                    host.update(plates: base, removeUnused: true)
                    host.setPlateHidden(true, for: targetID)
                    window.displayIfNeeded()
                    CATransaction.flush()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.004))
                    let times = Times()
                    var cycleWalls: [Double] = []
                    var starts: [CFTimeInterval] = []
                    for frame in 0..<24 {
                        let progress = 0.01 + 0.21 * CGFloat(frame) / 23.0
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        CATransaction.setCompletionBlock {
                            times.append(CACurrentMediaTime())
                        }
                        let start = CACurrentMediaTime()
                        starts.append(start)
                        autoreleasepool {
                            switch variant {
                            case .individualTransform:
                                let transformed = earlyPlates(
                                    base,
                                    bounds: host.bounds,
                                    progress: progress,
                                    excluding: targetID,
                                    reusable: true
                                )
                                host.update(plates: transformed, removeUnused: true)
                            case .groupComposite:
                                if frame == 0 {
                                    beginResults.append(
                                        host.beginMotionComposite(excluding: targetID)
                                    )
                                }
                                let scale = 1 - 0.09 * progress
                                let opacity = Float(max(0, 1 - progress / 0.22))
                                host.updateMotionComposite(scale: scale, opacity: opacity)
                            }
                            container.layoutSubtreeIfNeeded()
                            window.displayIfNeeded()
                            CATransaction.flush()
                        }
                        CATransaction.commit()
                        let end = CACurrentMediaTime()
                        let wall = (end - start) * 1_000
                        cycleWalls.append(wall)
                        if cycle == 0 && frame == 0 {
                            firstWall = wall
                        }
                        if cycle >= 2 {
                            wallSamples.append(wall)
                        }
                    }
                    let deadline = Date(timeIntervalSinceNow: 0.2)
                    while times.snapshot().count < 24 && Date() < deadline {
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                    }
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
                    let completionTimes = times.snapshot()
                    if cycle == 0, let first = completionTimes.first {
                        firstCompletion = max(0, (first - starts[0]) * 1_000)
                    }
                    if cycle >= 2 {
                        for (index, time) in completionTimes.enumerated() where index < starts.count {
                            completionSamples.append(max(0, (time - starts[index]) * 1_000))
                        }
                        for (frame, wall) in cycleWalls.enumerated() where frame < starts.count {
                            let completion = completionTimes.indices.contains(frame)
                                ? completionTimes[frame] - starts[frame]
                                : 0
                            csvRows.append(
                                String(
                                    format: "%d,%@,%d,%.6f,%.6f\n",
                                    folderCount,
                                    variant.rawValue,
                                    frame,
                                    wall,
                                    max(0, completion * 1_000)
                                )
                            )
                        }
                    }
                    if variant == .groupComposite {
                        XCTAssertTrue(
                            host.hasMotionComposite,
                            "Group composite did not activate for folder count \(folderCount)"
                        )
                        XCTAssertTrue(motionGroupLayer(in: host) === motionGroup)
                        if cycle == 0 {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            host.updateMotionComposite(scale: 0.92, opacity: 0.55)
                            CATransaction.flush()
                            CATransaction.commit()
                            assertMotionGroup(
                                motionGroup,
                                in: host,
                                scale: 0.92,
                                opacity: 0.55
                            )
                        }
                        host.endMotionComposite()
                        assertNormalMotionGroup(motionGroup)
                    }
                }

                if variant == .groupComposite {
                    XCTAssertEqual(beginResults.count, 5)
                    XCTAssertTrue(
                        beginResults.allSatisfy { $0 },
                        "beginMotionComposite must truly hit on every animation"
                    )
                }

                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                medians[variant] = median(wallSamples)
                firstWalls[variant] = firstWall
                print(
                    "QL_ANIM_BASELINE folders=\(folderCount) variant=\(variant.rawValue) "
                    + "wall_ms[\(stats(wallSamples))] "
                    + "commit_to_completion_ms[\(stats(completionSamples))] "
                    + String(format: "first_wall_ms=%.3f first_completion_ms=%.3f", firstWall, firstCompletion)
                )
            }

            if let individual = medians[.individualTransform],
               let composite = medians[.groupComposite],
               let individualFirst = firstWalls[.individualTransform],
               let compositeFirst = firstWalls[.groupComposite] {
                let medianSpeedup = individual / max(composite, 0.000_001)
                let firstFrameSpeedup = individualFirst / max(compositeFirst, 0.000_001)
                print(
                    String(
                        format: "QL_ANIM_BASELINE_SUMMARY folders=%d median_speedup=%.2fx first_frame_speedup=%.2fx",
                        folderCount,
                        medianSpeedup,
                        firstFrameSpeedup
                    )
                )
            }
        }
        try (["folders,variant,frame,wall_ms,completion_ms\n"] + csvRows)
            .joined()
            .write(toFile: outputPath, atomically: true, encoding: .utf8)
    }
}
