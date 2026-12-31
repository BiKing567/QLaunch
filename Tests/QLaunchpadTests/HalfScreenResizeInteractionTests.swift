import AppKit
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

private final class CursorInvalidationCountingWindow: NSWindow {
    var cursorInvalidationCount = 0

    override func invalidateCursorRects(for view: NSView) {
        cursorInvalidationCount += 1
        super.invalidateCursorRects(for: view)
    }
}

final class HalfScreenResizeInteractionTests: XCTestCase {
    @MainActor
    private func makeWindow(
        visibleFrame: CGRect,
        initialSize: CGSize,
        window providedWindow: NSWindow? = nil
    ) -> (window: NSWindow, host: LaunchpadHostView, container: NSView) {
        _ = NSApplication.shared
        let initialPanel = HalfScreenPanelMetrics.centeredFrame(for: initialSize, in: visibleFrame)
        let initialWindowFrame = HalfScreenPanelMetrics.windowFrame(for: initialPanel)
        let window = providedWindow ?? NSWindow(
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

        let container = NSView(frame: .zero)
        let host = LaunchpadHostView(containerView: container)
        host.panelSize = initialSize
        host.visibleFrameProvider = { visibleFrame }
        window.contentView = host

        host.onHalfScreenResize = { [weak host, weak window] size, frame in
            guard let host, let window else { return }
            let constrained = HalfScreenPanelMetrics.constrainedPanelSize(size, in: frame)
            host.panelSize = constrained
            let panel = HalfScreenPanelMetrics.centeredFrame(for: constrained, in: frame)
            window.setFrame(HalfScreenPanelMetrics.windowFrame(for: panel), display: false)
            let actualOrigin = window.frame.origin
            host.panelCenterInHost = CGPoint(
                x: panel.midX - actualOrigin.x,
                y: panel.midY - actualOrigin.y
            )
            host.layoutSubtreeIfNeeded()
        }
        window.setFrame(initialWindowFrame, display: false)
        let actualOrigin = window.frame.origin
        host.panelCenterInHost = CGPoint(
            x: initialPanel.midX - actualOrigin.x,
            y: initialPanel.midY - actualOrigin.y
        )
        host.layoutSubtreeIfNeeded()
        // Order an offscreen test window so NSWindow dispatches synthesized
        // mouse events through the real hit-test / responder path.
        window.orderFrontRegardless()
        return (window, host, container)
    }

    @MainActor
    private func closeWindow(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    @MainActor
    private func event(
        type: NSEvent.EventType,
        globalPoint: CGPoint,
        window: NSWindow
    ) -> NSEvent {
        let location = window.convertPoint(fromScreen: globalPoint)
        return NSEvent.mouseEvent(
            with: type,
            location: location,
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
    private func drag(
        window: NSWindow,
        host: LaunchpadHostView,
        start: CGPoint,
        points: [CGPoint]
    ) {
        window.sendEvent(event(type: .leftMouseDown, globalPoint: start, window: window))
        for point in points {
            window.sendEvent(event(type: .leftMouseDragged, globalPoint: point, window: window))
        }
        if let last = points.last {
            window.sendEvent(event(type: .leftMouseUp, globalPoint: last, window: window))
        }
    }

    @MainActor
    private func globalPanelFrame(window: NSWindow, host: LaunchpadHostView) -> CGRect {
        let local = host.containerView.frame
        let windowPoint = host.convert(local, to: nil)
        return window.convertToScreen(windowPoint)
    }

    @MainActor
    func testResizeCursorMapsAllEightDirections() {
        let expected: [(HalfScreenResizeEdges, NSCursor.FrameResizePosition)] = [
            (.left, .left),
            (.right, .right),
            (.top, .top),
            (.bottom, .bottom),
            (.topLeft, .topLeft),
            (.topRight, .topRight),
            (.bottomLeft, .bottomLeft),
            (.bottomRight, .bottomRight)
        ]
        for (edges, position) in expected {
            XCTAssertEqual(HalfScreenResizeCursor.framePosition(for: edges), position)
            XCTAssertNotNil(HalfScreenResizeCursor.cursor(for: edges))
        }
        XCTAssertNil(HalfScreenResizeCursor.framePosition(for: []))
        XCTAssertNil(HalfScreenResizeCursor.framePosition(for: [.left, .right]))
    }

    @MainActor
    func testIsolatedWindowDragResizesAllEightDirectionsAndKeepsCenter() {
        let visible = CGRect(x: -2200, y: -340, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let center = CGPoint(x: visible.midX, y: visible.midY)

        for edges in HalfScreenResizeEdges.allDirections {
            let (window, host, _) = makeWindow(visibleFrame: visible, initialSize: initial)
            defer { closeWindow(window) }
            var dismissCount = 0
            host.onTransparentClick = { dismissCount += 1 }

            let panel = globalPanelFrame(window: window, host: host)
            XCTAssertEqual(panel.midX, center.x, accuracy: 0.01)
            XCTAssertEqual(panel.midY, center.y, accuracy: 0.01)

            let start: CGPoint
            if edges.isCorner {
                start = CGPoint(
                    x: panel.midX + edges.horizontalSign * (panel.width / 2 - 3),
                    y: panel.midY + edges.verticalSign * (panel.height / 2 - 3)
                )
            } else if edges.horizontalSign != 0 {
                start = CGPoint(
                    x: panel.midX + edges.horizontalSign * (panel.width / 2 - 3),
                    y: panel.midY
                )
            } else {
                start = CGPoint(
                    x: panel.midX,
                    y: panel.midY + edges.verticalSign * (panel.height / 2 - 3)
                )
            }
            let delta = CGPoint(
                x: edges.horizontalSign * (edges.isCorner ? 105 : 90),
                y: edges.verticalSign * (edges.isCorner ? 75 : 90)
            )
            let end = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
            let midpoint = CGPoint(x: start.x + delta.x / 2, y: start.y + delta.y / 2)

            drag(window: window, host: host, start: start, points: [midpoint, end])

            XCTAssertEqual(dismissCount, 0, "resize must not dismiss for \(edges)")
            XCTAssertFalse(host.isResizingHalfScreen)
            let resized = globalPanelFrame(window: window, host: host)
            XCTAssertGreaterThan(resized.width, initial.width, "\(edges) should grow")
            XCTAssertEqual(resized.width / resized.height, initial.width / initial.height, accuracy: 0.002)
            XCTAssertEqual(resized.midX, center.x, accuracy: 0.05, "\(edges) center X drifted")
            XCTAssertEqual(resized.midY, center.y, accuracy: 0.05, "\(edges) center Y drifted")
            XCTAssertEqual(host.panelSize?.width ?? 0, resized.width, accuracy: 0.05)
            XCTAssertEqual(host.panelSize?.height ?? 0, resized.height, accuracy: 0.05)
        }
    }

    @MainActor
    func testIsolatedWindowDragClampsBoundsAndKeepsCenterAfterFinish() {
        let visible = CGRect(x: -3200, y: -1200, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let center = CGPoint(x: visible.midX, y: visible.midY)

        let (window, host, _) = makeWindow(visibleFrame: visible, initialSize: initial)
        defer { closeWindow(window) }
        var dismissCount = 0
        host.onTransparentClick = { dismissCount += 1 }
        let panel = globalPanelFrame(window: window, host: host)
        let rightStart = CGPoint(x: panel.maxX - 2, y: panel.midY)

        // Drag far inward.
        drag(
            window: window,
            host: host,
            start: rightStart,
            points: [CGPoint(x: rightStart.x - 500, y: rightStart.y),
                     CGPoint(x: rightStart.x - 4000, y: rightStart.y)]
        )
        let minimumFrame = globalPanelFrame(window: window, host: host)
        XCTAssertGreaterThanOrEqual(minimumFrame.width, HalfScreenPanelMetrics.minimumWidth - 0.1)
        XCTAssertGreaterThanOrEqual(minimumFrame.height, HalfScreenPanelMetrics.minimumHeight - 0.1)
        XCTAssertEqual(minimumFrame.width / minimumFrame.height, initial.width / initial.height, accuracy: 0.002)
        XCTAssertEqual(minimumFrame.midX, center.x, accuracy: 0.05)
        XCTAssertEqual(minimumFrame.midY, center.y, accuracy: 0.05)
        XCTAssertEqual(dismissCount, 0)

        // A fresh gesture drags far outward from the new minimum.
        let minPanel = globalPanelFrame(window: window, host: host)
        let cornerStart = CGPoint(x: minPanel.maxX - 3, y: minPanel.maxY - 3)
        drag(
            window: window,
            host: host,
            start: cornerStart,
            points: [CGPoint(x: cornerStart.x + 2000, y: cornerStart.y + 1400),
                     CGPoint(x: cornerStart.x + 8000, y: cornerStart.y + 5600)]
        )
        let maximumFrame = globalPanelFrame(window: window, host: host)
        let maximumWindow = HalfScreenPanelMetrics.windowFrame(for: maximumFrame)
        XCTAssertLessThanOrEqual(maximumWindow.width, visible.width + 0.1)
        XCTAssertLessThanOrEqual(maximumWindow.height, visible.height + 0.1)
        XCTAssertGreaterThanOrEqual(maximumWindow.minX, visible.minX - 0.1)
        XCTAssertGreaterThanOrEqual(maximumWindow.minY, visible.minY - 0.1)
        XCTAssertLessThanOrEqual(maximumWindow.maxX, visible.maxX + 0.1)
        XCTAssertLessThanOrEqual(maximumWindow.maxY, visible.maxY + 0.1)
        XCTAssertGreaterThan(maximumFrame.minX, visible.minX)
        XCTAssertGreaterThan(maximumFrame.minY, visible.minY)
        XCTAssertEqual(maximumFrame.midX, center.x, accuracy: 0.05)
        XCTAssertEqual(maximumFrame.midY, center.y, accuracy: 0.05)
        XCTAssertEqual(maximumFrame.width / maximumFrame.height, initial.width / initial.height, accuracy: 0.002)
        XCTAssertEqual(dismissCount, 0)
    }

    @MainActor
    func testIsolatedWindowTransparentMarginDismissesButEdgeSlopResizes() {
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let (window, host, _) = makeWindow(visibleFrame: visible, initialSize: initial)
        defer { closeWindow(window) }
        var dismissCount = 0
        host.onTransparentClick = { dismissCount += 1 }
        let panel = globalPanelFrame(window: window, host: host)

        // Clicking in the outer transparent margin beyond the 4pt resize slop
        // still dismisses the panel.
        let windowFrame = window.frame
        let outside = CGPoint(x: windowFrame.minX + 3, y: windowFrame.midY)
        XCTAssertFalse(panel.insetBy(dx: -HalfScreenPanelMetrics.resizeOuterSlop,
                                     dy: -HalfScreenPanelMetrics.resizeOuterSlop).contains(outside))
        window.sendEvent(event(type: .leftMouseDown, globalPoint: outside, window: window))
        window.sendEvent(event(type: .leftMouseUp, globalPoint: outside, window: window))
        XCTAssertEqual(dismissCount, 1)

        // Clicking within the slop just outside the panel starts a resize and
        // never dismisses, even on mouse-up.
        let slopStart = CGPoint(x: panel.minX - 2, y: panel.midY)
        drag(
            window: window,
            host: host,
            start: slopStart,
            points: [CGPoint(x: slopStart.x - 80, y: slopStart.y)]
        )
        XCTAssertEqual(dismissCount, 1)
        let resized = globalPanelFrame(window: window, host: host)
        XCTAssertGreaterThan(resized.width, initial.width)

        // Clicking inside the panel body is not a transparent dismiss.
        let inside = CGPoint(x: panel.midX, y: panel.midY)
        window.sendEvent(event(type: .leftMouseDown, globalPoint: inside, window: window))
        window.sendEvent(event(type: .leftMouseUp, globalPoint: inside, window: window))
        XCTAssertEqual(dismissCount, 1)
    }

    @MainActor
    func testResizeHitZonesDoNotOverlapHalfScreenGridIconCenters() {
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let size = CGSize(width: 840, height: 600)
        let (window, host, _) = makeWindow(visibleFrame: visible, initialSize: size)
        defer { closeWindow(window) }
        host.layoutSubtreeIfNeeded()
        let panel = globalPanelFrame(window: window, host: host)
        let hostPanel = host.convert(panel, from: nil)
        let grid = HalfScreenGridMetrics(size: size, configuration: .default)

        for index in 0..<grid.pageCapacity {
            let topLeftCenter = grid.iconCenter(localIndex: index, page: 0, pageOffset: 0)
            let local = CGPoint(
                x: hostPanel.minX + topLeftCenter.x,
                y: hostPanel.maxY - topLeftCenter.y
            )
            XCTAssertNil(host.resizeEdges(atLocalPoint: local),
                         "icon center \(index) must remain draggable")
        }
        // The panel interior (including the search field area below the thin
        // top border strip) is not part of the resize handle.
        XCTAssertNil(host.resizeEdges(atLocalPoint: CGPoint(
            x: hostPanel.midX,
            y: hostPanel.maxY - LaunchpadFieldHitArea.topInset - 10
        )))
    }

    @MainActor
    func testCursorUpdateDoesNotReenterCursorRectInvalidation() {
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let countingWindow = CursorInvalidationCountingWindow(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let (window, host, _) = makeWindow(
            visibleFrame: visible,
            initialSize: initial,
            window: countingWindow
        )
        defer { closeWindow(window) }
        let panel = globalPanelFrame(window: window, host: host)
        let edge = CGPoint(x: panel.maxX - 2, y: panel.midY)
        let inside = CGPoint(x: panel.midX, y: panel.midY)

        host.cursorUpdate(with: event(type: .mouseMoved, globalPoint: edge, window: window))
        XCTAssertTrue(host.isShowingResizeCursor)
        let invalidationsAfterEdge = countingWindow.cursorInvalidationCount

        // cursorUpdate over non-resize regions must clear hover state without
        // calling invalidateCursorRects synchronously from inside cursorUpdate.
        for _ in 0..<5 {
            host.cursorUpdate(with: event(type: .mouseMoved, globalPoint: inside, window: window))
            XCTAssertFalse(host.isShowingResizeCursor)
        }
        XCTAssertEqual(countingWindow.cursorInvalidationCount, invalidationsAfterEdge)

        // Regular pointer movement still refreshes rects once outside the callback.
        host.mouseMoved(with: event(type: .mouseMoved, globalPoint: edge, window: window))
        XCTAssertTrue(host.isShowingResizeCursor)
        let invalidationsAfterHover = countingWindow.cursorInvalidationCount
        host.mouseMoved(with: event(type: .mouseMoved, globalPoint: inside, window: window))
        XCTAssertFalse(host.isShowingResizeCursor)
        XCTAssertEqual(countingWindow.cursorInvalidationCount, invalidationsAfterHover + 1)
    }

    @MainActor
    func testResizeIsDisabledWhenPresentationGateRejects() {
        let visible = CGRect(x: -2400, y: -1000, width: 1440, height: 900)
        let initial = CGSize(width: 840, height: 600)
        let (window, host, _) = makeWindow(visibleFrame: visible, initialSize: initial)
        defer { closeWindow(window) }
        host.allowsHalfScreenResize = { false }
        let panel = globalPanelFrame(window: window, host: host)
        let start = CGPoint(x: panel.maxX - 2, y: panel.midY)

        window.sendEvent(event(type: .leftMouseDown, globalPoint: start, window: window))
        window.sendEvent(event(type: .leftMouseDragged, globalPoint: CGPoint(x: start.x + 200, y: start.y), window: window))
        window.sendEvent(event(type: .leftMouseUp, globalPoint: CGPoint(x: start.x + 200, y: start.y), window: window))

        XCTAssertFalse(host.isResizingHalfScreen)
        XCTAssertEqual(host.panelSize?.width ?? 0, initial.width, accuracy: 0.01)
        XCTAssertEqual(host.panelSize?.height ?? 0, initial.height, accuracy: 0.01)
    }
}
