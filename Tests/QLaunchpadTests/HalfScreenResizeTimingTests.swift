import AppKit
import Metal
import MetalKit
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

@MainActor
private final class ResizeTimingMetalView: MTKView, MTKViewDelegate {
    var drawCount = 0
    var onDraw: (() -> Void)?

    init(device: MTLDevice) {
        super.init(frame: .zero, device: device)
        delegate = self
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = true
        framebufferOnly = false
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        drawCount += 1
        onDraw?()
    }
}

@MainActor
private final class ResizeTimingContainerView: NSView {
    let gridSurface = NSView(frame: .zero)
    let folderHost = FolderGlassHostView(frame: .zero)
    let metalView: ResizeTimingMetalView

    init(metalView: ResizeTimingMetalView) {
        self.metalView = metalView
        super.init(frame: .zero)
        wantsLayer = true
        gridSurface.wantsLayer = true
        addSubview(gridSurface)
        gridSurface.addSubview(folderHost)
        gridSurface.addSubview(metalView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        gridSurface.frame = bounds
        folderHost.frame = bounds
        metalView.frame = bounds
    }
}

final class HalfScreenResizeTimingTests: XCTestCase {
    private func expectedPlate(size: CGSize, iconIndex: Int = 7) -> CGRect {
        let grid = HalfScreenGridMetrics(size: size, configuration: .default)
        let center = grid.iconCenter(localIndex: iconIndex, page: 0, pageOffset: 0)
        let padSize = grid.iconSize * 0.8125
        return CGRect(
            x: center.x - padSize * 0.5,
            y: center.y - padSize * 0.5,
            width: padSize,
            height: padSize
        )
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func assertRect(
        _ lhs: CGRect,
        _ rhs: CGRect,
        accuracy: CGFloat,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.origin.x, rhs.origin.x, accuracy: accuracy, message(), file: file, line: line)
        XCTAssertEqual(lhs.origin.y, rhs.origin.y, accuracy: accuracy, message(), file: file, line: line)
        XCTAssertEqual(lhs.size.width, rhs.size.width, accuracy: accuracy, message(), file: file, line: line)
        XCTAssertEqual(lhs.size.height, rhs.size.height, accuracy: accuracy, message(), file: file, line: line)
    }

    @MainActor
    func testIsolatedWindowContinuousAndReversedResizeCommitsFolderPlatesSynchronously() throws {
        _ = NSApplication.shared
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal device unavailable")
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let initialPanel = HalfScreenPanelMetrics.centeredFrame(for: initial, in: visible)
        let initialWindowFrame = HalfScreenPanelMetrics.windowFrame(for: initialPanel)

        let metalView = ResizeTimingMetalView(device: device)
        let container = ResizeTimingContainerView(metalView: metalView)
        container.folderHost.usesNativeGlassBlur = false
        let iconIndex = 7
        var drawnRects: [CGRect] = []
        var lastDrawnSize = CGSize.zero
        metalView.onDraw = { [weak container] in
            guard let container else { return }
            let size = container.bounds.size
            lastDrawnSize = size
            let rect = self.expectedPlate(size: size, iconIndex: iconIndex)
            drawnRects.append(rect)
            container.gridSurface.frame = container.bounds
            container.folderHost.frame = container.bounds
            container.folderHost.layoutSubtreeIfNeeded()
            container.folderHost.update(
                plates: [
                    FolderPlateModel(
                        id: "folder",
                        rect: rect,
                        alpha: 1,
                        members: [],
                        previewVisible: false,
                        iconSize: HalfScreenGridMetrics(
                            size: size,
                            configuration: .default
                        ).iconSize
                    )
                ],
                removeUnused: true
            )
        }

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

        let host = LaunchpadHostView(containerView: container)
        host.panelSize = initial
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
                metalView: metalView
            )
        }
        window.contentView = host
        HalfScreenResizeFrameCommit.apply(
            panelFrame: initialPanel,
            host: host,
            window: window,
            container: container,
            metalView: metalView
        )
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
        }

        func event(_ type: NSEvent.EventType, at global: CGPoint) -> NSEvent {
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

        let panel = window.convertToScreen(host.convert(container.frame, to: nil))
        let start = CGPoint(x: panel.maxX - 2, y: panel.midY)
        let session = try XCTUnwrap(HalfScreenResizeSession(
            edges: .right,
            initialSize: initial,
            initialPointer: start,
            visibleFrame: visible
        ))
        // Grow, keep growing, reverse, shrink past the origin, then reverse again.
        // All checks run before any run-loop turn so a deferred MTKView display
        // pass cannot hide a lagging native folder plate.
        let deltas: [CGFloat] = [45, 130, 240, 120, 10, -90, -170, -40, 60, 15]
        window.sendEvent(event(.leftMouseDown, at: start))
        var previousDrawCount = metalView.drawCount

        for delta in deltas {
            let pointer = CGPoint(x: start.x + delta, y: start.y)
            window.sendEvent(event(.leftMouseDragged, at: pointer))
            let expectedSize = session.panelSize(for: pointer)
            let expectedFrame = HalfScreenPanelMetrics.centeredFrame(
                for: expectedSize,
                in: visible
            )
            let drawnFrame = window.convertToScreen(host.convert(container.frame, to: nil))

            XCTAssertEqual(metalView.drawCount, previousDrawCount + 1,
                           "resize event must render synchronously at delta \(delta)")
            previousDrawCount = metalView.drawCount
            XCTAssertEqual(drawnFrame.width, expectedFrame.width, accuracy: 0.05)
            XCTAssertEqual(drawnFrame.height, expectedFrame.height, accuracy: 0.05)
            XCTAssertEqual(drawnFrame.midX, expectedFrame.midX, accuracy: 0.05)
            XCTAssertEqual(drawnFrame.midY, expectedFrame.midY, accuracy: 0.05)
            XCTAssertEqual(container.gridSurface.frame.size.width,
                           container.bounds.width, accuracy: 0.001)
            XCTAssertEqual(container.gridSurface.frame.size.height,
                           container.bounds.height, accuracy: 0.001)
            XCTAssertEqual(lastDrawnSize.width, container.bounds.width, accuracy: 0.001)
            XCTAssertEqual(lastDrawnSize.height, container.bounds.height, accuracy: 0.001)
            assertRect(try XCTUnwrap(drawnRects.last),
                       expectedPlate(size: container.bounds.size), accuracy: 0.001)

            let item = try XCTUnwrap(
                allSubviews(of: container.folderHost)
                    .compactMap { $0 as? FolderGlassPlateItemView }
                    .first
            )
            let expectedRect = expectedPlate(size: container.bounds.size, iconIndex: iconIndex)
            assertRect(item.frame, expectedRect, accuracy: 0.001,
                       "native folder plate trailed Metal at delta \(delta)")
            assertRect(item.previewPresentationFrame, item.bounds, accuracy: 0.001)
            let glass = try XCTUnwrap(
                item.subviews.compactMap { $0 as? NSGlassEffectView }.first
            )
            XCTAssertEqual(glass.frame, item.bounds)
            let content = try XCTUnwrap(item.subviews.first { !($0 is NSGlassEffectView) })
            XCTAssertEqual(content.frame, item.bounds)
        }

        let lastPointer = CGPoint(x: start.x + deltas.last!, y: start.y)
        window.sendEvent(event(.leftMouseUp, at: lastPointer))
        XCTAssertFalse(host.isResizingHalfScreen)
        let finalSize = session.panelSize(for: lastPointer)
        XCTAssertEqual(container.bounds.width, finalSize.width, accuracy: 0.05)
        XCTAssertEqual(container.bounds.height, finalSize.height, accuracy: 0.05)
        let finalItem = try XCTUnwrap(
            allSubviews(of: container.folderHost)
                .compactMap { $0 as? FolderGlassPlateItemView }
                .first
        )
        assertRect(finalItem.frame, expectedPlate(size: finalSize), accuracy: 0.05)
    }
}
