import AppKit
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

@MainActor
private final class ResizeLifecycleObserverView: NSView, HalfScreenResizeLifecycleObserving {
    private(set) var beginCount = 0
    private(set) var endCount = 0

    func halfScreenResizeDidBegin() {
        beginCount += 1
    }

    func halfScreenResizeDidEnd() {
        endCount += 1
    }
}

final class HalfScreenResizeFolderSyncTests: XCTestCase {
    func testHalfScreenRootPresentationPolicySynchronizesNativePlates() {
        XCTAssertTrue(HalfScreenRootPresentationPolicy.requiresSynchronizedPresentation(
            hasFolder: true, isResizing: false, handoffPending: false))
        XCTAssertTrue(HalfScreenRootPresentationPolicy.requiresSynchronizedPresentation(
            hasFolder: false, isResizing: true, handoffPending: false))
        XCTAssertTrue(HalfScreenRootPresentationPolicy.requiresSynchronizedPresentation(
            hasFolder: false, isResizing: false, handoffPending: true))
        XCTAssertFalse(HalfScreenRootPresentationPolicy.requiresSynchronizedPresentation(
            hasFolder: false, isResizing: false, handoffPending: false))
        XCTAssertFalse(HalfScreenRootPresentationPolicy.allowsSharedRootScheduling(isResizing: true))
        XCTAssertTrue(HalfScreenRootPresentationPolicy.allowsSharedRootScheduling(isResizing: false))
    }

    func testSharedRootDocumentLayoutKeepsInstalledGridHeightAndPixelSnap() {
        let layout = SharedRootDocumentLayout(
            viewportSize: CGSize(width: 840, height: 600),
            documentSize: CGSize(width: 840, height: 1500),
            gridHeight: 300,
            scale: 2
        )
        XCTAssertTrue(layout.isUsable)
        XCTAssertEqual(layout.documentOriginY(for: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(layout.travel(for: 0), 0, accuracy: 0.0001)

        let offset = 0.413
        let origin = layout.documentOriginY(for: offset)
        // Snapped to physical pixels, not rounded to whole points.
        XCTAssertEqual(origin * layout.scale, (origin * layout.scale).rounded(), accuracy: 0.0001)
        XCTAssertEqual(layout.travel(for: offset), -origin, accuracy: 0.0001)
        XCTAssertEqual(layout.travel(for: offset), CGFloat(offset) * 300, accuracy: 0.25)
        XCTAssertGreaterThan(layout.travel(for: offset + 0.1), layout.travel(for: offset))

        // A resized panel computes a new grid height, but the installed
        // document geometry remains the source of truth for its own offset.
        let resized = SharedRootDocumentLayout(
            viewportSize: CGSize(width: 640, height: 460),
            documentSize: CGSize(width: 840, height: 1500),
            gridHeight: 300,
            scale: 2
        )
        XCTAssertEqual(resized.travel(for: offset), layout.travel(for: offset), accuracy: 0.0001)

        let invalid = SharedRootDocumentLayout(
            viewportSize: CGSize(width: 840, height: 600),
            documentSize: CGSize(width: 840, height: 600),
            gridHeight: 0,
            scale: 2
        )
        XCTAssertFalse(invalid.isUsable)
    }

    @MainActor
    func testFolderPlateFramesAndPreviewContainerTrackIconGeometryAcrossResizeAndScroll() throws {
        _ = NSApplication.shared
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let session = try XCTUnwrap(HalfScreenResizeSession(
            edges: .bottomRight,
            initialSize: initial,
            initialPointer: CGPoint(x: visible.midX + initial.width / 2,
                                    y: visible.midY - initial.height / 2),
            visibleFrame: visible
        ))
        let pointerSamples = [
            CGPoint(x: visible.midX + initial.width / 2 + 120,
                    y: visible.midY - initial.height / 2 - 90),
            CGPoint(x: visible.midX + initial.width / 2 - 140,
                    y: visible.midY - initial.height / 2 + 100),
            CGPoint(x: visible.midX + initial.width / 2 + 35,
                    y: visible.midY - initial.height / 2 - 25)
        ]

        let host = FolderGlassHostView(frame: CGRect(origin: .zero, size: initial))
        host.usesNativeGlassBlur = false
        let gridConfig = HalfScreenGridConfiguration.default
        let iconIndex = 7

        for (sampleIndex, pointer) in pointerSamples.enumerated() {
            let size = session.panelSize(for: pointer)
            let grid = HalfScreenGridMetrics(size: size, configuration: gridConfig)
            let pageOffset = sampleIndex == 1 ? 0.25 : 0.0
            let center = grid.iconCenter(localIndex: iconIndex, page: 0, pageOffset: pageOffset)
            let padSize = grid.iconSize * 0.8125
            let rect = CGRect(
                x: center.x - padSize * 0.5,
                y: center.y - padSize * 0.5,
                width: padSize,
                height: padSize
            )
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            host.update(
                plates: [
                    FolderPlateModel(
                        id: "folder",
                        rect: rect,
                        alpha: 1,
                        members: [],
                        previewVisible: false,
                        iconSize: grid.iconSize
                    )
                ],
                removeUnused: true
            )

            let item = try XCTUnwrap(allSubviews(of: host).compactMap {
                $0 as? FolderGlassPlateItemView
            }.first)
            XCTAssertEqual(item.frame, rect)
            XCTAssertEqual(item.bounds.size.width, rect.width, accuracy: 0.0001)
            XCTAssertEqual(item.bounds.size.height, rect.height, accuracy: 0.0001)
            XCTAssertEqual(item.frame.midX, center.x, accuracy: 0.0001)
            XCTAssertEqual(item.frame.midY, center.y, accuracy: 0.0001)
            XCTAssertEqual(item.previewPresentationFrame, item.bounds)

            let glass = item.subviews.compactMap { $0 as? NSGlassEffectView }.first
            XCTAssertNotNil(glass)
            XCTAssertEqual(glass?.frame ?? .zero, item.bounds)
            let content = item.subviews.first { !($0 is NSGlassEffectView) }
            XCTAssertNotNil(content)
            XCTAssertEqual(content?.frame ?? .zero, item.bounds)
        }
    }

    @MainActor
    func testResizeLifecycleNotifiesObserverOnceAndCancelBalances() {
        _ = NSApplication.shared
        let visible = CGRect(x: -2200, y: -340, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let initialPanel = HalfScreenPanelMetrics.centeredFrame(for: initial, in: visible)
        let initialWindowFrame = HalfScreenPanelMetrics.windowFrame(for: initialPanel)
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
        let container = ResizeLifecycleObserverView(frame: .zero)
        let host = LaunchpadHostView(containerView: container)
        host.panelSize = initial
        host.visibleFrameProvider = { visible }
        host.onHalfScreenResize = { [weak host, weak window] size, frame in
            guard let host, let window else { return }
            let constrained = HalfScreenPanelMetrics.constrainedPanelSize(size, in: frame)
            host.panelSize = constrained
            let panel = HalfScreenPanelMetrics.centeredFrame(for: constrained, in: frame)
            window.setFrame(HalfScreenPanelMetrics.windowFrame(for: panel), display: false)
            let origin = window.frame.origin
            host.panelCenterInHost = CGPoint(x: panel.midX - origin.x, y: panel.midY - origin.y)
            host.layoutSubtreeIfNeeded()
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

        let localPanel = host.convert(container.frame, from: nil)
        let panel = window.convertToScreen(host.convert(localPanel, to: nil))
        let start = CGPoint(x: panel.maxX - 2, y: panel.midY)
        let end = CGPoint(x: start.x + 90, y: start.y)

        window.sendEvent(event(.leftMouseDown, at: start))
        XCTAssertEqual(container.beginCount, 1)
        XCTAssertTrue(host.isResizingHalfScreen)
        window.sendEvent(event(.leftMouseDragged, at: end))
        window.sendEvent(event(.leftMouseUp, at: end))
        XCTAssertEqual(container.beginCount, 1)
        XCTAssertEqual(container.endCount, 1)
        XCTAssertFalse(host.isResizingHalfScreen)

        // Starting another gesture and cancelling must close its lifecycle too.
        let resizedPanel = window.convertToScreen(host.convert(host.containerView.frame, to: nil))
        let secondStart = CGPoint(x: resizedPanel.maxX - 2, y: resizedPanel.midY)
        window.sendEvent(event(.leftMouseDown, at: secondStart))
        XCTAssertEqual(container.beginCount, 2)
        host.cancelHalfScreenResize()
        XCTAssertEqual(container.endCount, 2)
        host.cancelHalfScreenResize()
        XCTAssertEqual(container.endCount, 2)
    }

    @MainActor
    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }
}
