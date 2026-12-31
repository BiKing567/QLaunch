import XCTest
@testable import QLaunchpadCore

final class HalfScreenResizeTests: XCTestCase {
    private let visible = CGRect(x: -1920, y: 120, width: 1440, height: 900)
    private let initialSize = CGSize(width: 840, height: 600)

    func testResizeHitTestingCoversAllEightDirectionsAndRejectsInterior() throws {
        let frame = HalfScreenPanelMetrics.centeredFrame(for: initialSize, in: visible)

        let left = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX + 3, y: frame.midY), in: frame))
        XCTAssertEqual(left, .left)
        XCTAssertEqual(left.horizontalSign, -1)
        XCTAssertEqual(left.verticalSign, 0)

        let right = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.maxX - 3, y: frame.midY), in: frame))
        XCTAssertEqual(right, .right)
        XCTAssertEqual(right.horizontalSign, 1)
        XCTAssertEqual(right.verticalSign, 0)

        let top = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.midX, y: frame.maxY - 3), in: frame))
        XCTAssertEqual(top, .top)
        XCTAssertEqual(top.horizontalSign, 0)
        XCTAssertEqual(top.verticalSign, 1)

        let bottom = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.midX, y: frame.minY + 3), in: frame))
        XCTAssertEqual(bottom, .bottom)
        XCTAssertEqual(bottom.horizontalSign, 0)
        XCTAssertEqual(bottom.verticalSign, -1)

        // The corner zone extends inward past the narrow edge strip so the
        // rounded panel corner remains easy to grab.
        let topLeft = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX + 20, y: frame.maxY - 20), in: frame))
        XCTAssertEqual(topLeft, .topLeft)
        XCTAssertTrue(topLeft.isCorner)

        let topRight = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.maxX - 20, y: frame.maxY - 20), in: frame))
        XCTAssertEqual(topRight, .topRight)

        let bottomLeft = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX + 20, y: frame.minY + 20), in: frame))
        XCTAssertEqual(bottomLeft, .bottomLeft)

        let bottomRight = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.maxX - 20, y: frame.minY + 20), in: frame))
        XCTAssertEqual(bottomRight, .bottomRight)

        // A small outer slop inside the transparent host margin also resizes.
        let outerSlop = try XCTUnwrap(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX - 3, y: frame.midY), in: frame))
        XCTAssertEqual(outerSlop, .left)

        XCTAssertNil(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX - 5, y: frame.midY), in: frame))
        XCTAssertNil(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.midX, y: frame.midY), in: frame))
        XCTAssertNil(HalfScreenPanelMetrics.resizeEdges(
            at: CGPoint(x: frame.minX + 18, y: frame.midY), in: frame))
    }

    func testResizeSessionScalesSymmetricallyFromAllEightDirections() throws {
        let initial = initialSize
        let frame = HalfScreenPanelMetrics.centeredFrame(for: initial, in: visible)
        let edgeMove: CGFloat = 60
        let cornerMoveX: CGFloat = 84
        let cornerMoveY: CGFloat = 60

        for edges in HalfScreenResizeEdges.allDirections {
            let start: CGPoint
            let delta: CGPoint
            if edges.isCorner {
                start = CGPoint(
                    x: frame.midX + edges.horizontalSign * frame.width / 2,
                    y: frame.midY + edges.verticalSign * frame.height / 2
                )
                delta = CGPoint(
                    x: edges.horizontalSign * cornerMoveX,
                    y: edges.verticalSign * cornerMoveY
                )
            } else if edges.horizontalSign != 0 {
                start = CGPoint(
                    x: frame.midX + edges.horizontalSign * frame.width / 2,
                    y: frame.midY
                )
                delta = CGPoint(x: edges.horizontalSign * edgeMove, y: 0)
            } else {
                start = CGPoint(
                    x: frame.midX,
                    y: frame.midY + edges.verticalSign * frame.height / 2
                )
                delta = CGPoint(x: 0, y: edges.verticalSign * edgeMove)
            }

            let session = try XCTUnwrap(HalfScreenResizeSession(
                edges: edges,
                initialSize: initial,
                initialPointer: start,
                visibleFrame: visible
            ))
            let endPointer = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
            let size = session.panelSize(for: endPointer)
            let resizedFrame = session.panelFrame(for: endPointer)
            let expectedScale: CGFloat
            if edges.isCorner {
                expectedScale = 1.2
            } else if edges.horizontalSign != 0 {
                expectedScale = 1 + (2 * edgeMove) / initial.width
            } else {
                expectedScale = 1 + (2 * edgeMove) / initial.height
            }

            XCTAssertEqual(size.width / size.height, initial.width / initial.height, accuracy: 0.0001,
                           "aspect ratio drifted for \(edges)")
            XCTAssertEqual(size.width, initial.width * expectedScale, accuracy: 0.05,
                           "width mismatch for \(edges)")
            XCTAssertEqual(size.height, initial.height * expectedScale, accuracy: 0.05,
                           "height mismatch for \(edges)")
            XCTAssertGreaterThan(size.width, initial.width, "\(edges) should grow outward")
            XCTAssertEqual(resizedFrame.midX, visible.midX, accuracy: 0.0001,
                           "horizontal center drifted for \(edges)")
            XCTAssertEqual(resizedFrame.midY, visible.midY, accuracy: 0.0001,
                           "vertical center drifted for \(edges)")

            // Returning the pointer to the grab point restores the exact
            // starting size, proving the session is absolute, not cumulative.
            let restored = session.panelFrame(for: start)
            XCTAssertEqual(restored.width, frame.width, accuracy: 0.0001)
            XCTAssertEqual(restored.height, frame.height, accuracy: 0.0001)
            XCTAssertEqual(restored.midX, visible.midX, accuracy: 0.0001)
            XCTAssertEqual(restored.midY, visible.midY, accuracy: 0.0001)

            // A detour through intermediate pointer samples must not introduce
            // drift when the gesture ends at the same point.
            _ = session.panelFrame(for: CGPoint(x: start.x - 400, y: start.y + 700))
            _ = session.panelFrame(for: CGPoint(x: start.x + 250, y: start.y - 300))
            let finalFrame = session.panelFrame(for: endPointer)
            XCTAssertEqual(finalFrame.width, resizedFrame.width, accuracy: 0.0001)
            XCTAssertEqual(finalFrame.height, resizedFrame.height, accuracy: 0.0001)
            XCTAssertEqual(finalFrame.midX, visible.midX, accuracy: 0.0001)
            XCTAssertEqual(finalFrame.midY, visible.midY, accuracy: 0.0001)
        }
    }

    func testResizeSessionPreservesNonDefaultAspectRatio() throws {
        let size = CGSize(width: 900, height: 450)
        let frame = HalfScreenPanelMetrics.centeredFrame(for: size, in: visible)
        let start = CGPoint(x: frame.maxX, y: frame.midY)
        let session = try XCTUnwrap(HalfScreenResizeSession(
            edges: .right,
            initialSize: size,
            initialPointer: start,
            visibleFrame: visible
        ))
        let resized = session.panelFrame(for: CGPoint(x: start.x + 90, y: start.y))
        XCTAssertEqual(resized.width, 1080, accuracy: 0.05)
        XCTAssertEqual(resized.height, 540, accuracy: 0.05)
        XCTAssertEqual(resized.width / resized.height, 2, accuracy: 0.0001)
        XCTAssertEqual(resized.midX, visible.midX, accuracy: 0.0001)
        XCTAssertEqual(resized.midY, visible.midY, accuracy: 0.0001)
    }

    func testResizeSessionClampsMinimumAndMaximumWithScreenMargin() throws {
        let frame = HalfScreenPanelMetrics.centeredFrame(for: initialSize, in: visible)
        let rightStart = CGPoint(x: frame.maxX, y: frame.midY)
        let session = try XCTUnwrap(HalfScreenResizeSession(
            edges: .right,
            initialSize: initialSize,
            initialPointer: rightStart,
            visibleFrame: visible
        ))

        let minimum = session.panelSize(for: CGPoint(x: rightStart.x - 10_000, y: rightStart.y))
        XCTAssertEqual(minimum.width, initialSize.width * session.minimumScale, accuracy: 0.001)
        XCTAssertEqual(minimum.height, initialSize.height * session.minimumScale, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(minimum.width, HalfScreenPanelMetrics.minimumWidth - 0.001)
        XCTAssertGreaterThanOrEqual(minimum.height, HalfScreenPanelMetrics.minimumHeight - 0.001)
        XCTAssertEqual(minimum.width / minimum.height, 1.4, accuracy: 0.0001)

        let maximum = session.panelSize(for: CGPoint(x: rightStart.x + 10_000, y: rightStart.y))
        XCTAssertEqual(maximum.width, initialSize.width * session.maximumScale, accuracy: 0.001)
        XCTAssertEqual(maximum.height, initialSize.height * session.maximumScale, accuracy: 0.001)
        let maximumFrame = session.panelFrame(for: CGPoint(x: rightStart.x + 10_000, y: rightStart.y))
        let window = HalfScreenPanelMetrics.windowFrame(for: maximumFrame)
        XCTAssertLessThanOrEqual(window.width, visible.width + 0.01)
        XCTAssertLessThanOrEqual(window.height, visible.height + 0.01)
        XCTAssertGreaterThanOrEqual(window.minX, visible.minX - 0.01)
        XCTAssertGreaterThanOrEqual(window.minY, visible.minY - 0.01)
        XCTAssertLessThanOrEqual(window.maxX, visible.maxX + 0.01)
        XCTAssertLessThanOrEqual(window.maxY, visible.maxY + 0.01)
        XCTAssertGreaterThan(maximumFrame.minX, visible.minX)
        XCTAssertGreaterThan(maximumFrame.minY, visible.minY)
        XCTAssertLessThan(maximum.width, 1200)
        XCTAssertEqual(maximumFrame.midX, visible.midX, accuracy: 0.001)
        XCTAssertEqual(maximumFrame.midY, visible.midY, accuracy: 0.001)
    }

    func testResizeOnNegativeCoordinateScreenKeepsCenterFixed() throws {
        let negativeScreen = CGRect(x: -2880, y: -600, width: 1600, height: 1000)
        let initial = CGSize(width: 840, height: 600)
        let frame = HalfScreenPanelMetrics.centeredFrame(for: initial, in: negativeScreen)
        let center = CGPoint(x: negativeScreen.midX, y: negativeScreen.midY)
        XCTAssertLessThan(center.x, 0)
        XCTAssertLessThan(center.y, 0)

        for edges in HalfScreenResizeEdges.allDirections {
            let start = CGPoint(
                x: center.x + edges.horizontalSign * frame.width / 2,
                y: center.y + edges.verticalSign * frame.height / 2
            )
            // For edge-only directions place the pointer on that edge midpoint.
            let pointerStart: CGPoint
            if edges.horizontalSign != 0 && edges.verticalSign == 0 {
                pointerStart = CGPoint(x: start.x, y: center.y)
            } else if edges.verticalSign != 0 && edges.horizontalSign == 0 {
                pointerStart = CGPoint(x: center.x, y: start.y)
            } else {
                pointerStart = start
            }
            let session = try XCTUnwrap(HalfScreenResizeSession(
                edges: edges,
                initialSize: initial,
                initialPointer: pointerStart,
                visibleFrame: negativeScreen
            ))
            let end = CGPoint(
                x: pointerStart.x + edges.horizontalSign * 72,
                y: pointerStart.y + edges.verticalSign * 52
            )
            let endFrame = session.panelFrame(for: end)
            XCTAssertEqual(endFrame.midX, negativeScreen.midX, accuracy: 0.0001)
            XCTAssertEqual(endFrame.midY, negativeScreen.midY, accuracy: 0.0001)
            let window = HalfScreenPanelMetrics.windowFrame(for: endFrame)
            XCTAssertGreaterThanOrEqual(window.minX, negativeScreen.minX - 0.01)
            XCTAssertGreaterThanOrEqual(window.minY, negativeScreen.minY - 0.01)
            XCTAssertLessThanOrEqual(window.maxX, negativeScreen.maxX + 0.01)
            XCTAssertLessThanOrEqual(window.maxY, negativeScreen.maxY + 0.01)
        }
    }

    func testConstrainedSizeReconstrainsAcrossScreensWithoutChangingAspect() {
        let largeScreen = CGRect(x: -1920, y: -180, width: 1440, height: 900)
        let smallScreen = CGRect(x: 120, y: 40, width: 760, height: 520)
        let requested = CGSize(width: 1100, height: 1100 / 1.4)

        let sameScreen = HalfScreenPanelMetrics.constrainedPanelSize(requested, in: largeScreen)
        XCTAssertEqual(sameScreen.width, requested.width, accuracy: 0.0001)
        XCTAssertEqual(sameScreen.height, requested.height, accuracy: 0.0001)

        let constrained = HalfScreenPanelMetrics.constrainedPanelSize(requested, in: smallScreen)
        XCTAssertLessThan(constrained.width, requested.width)
        XCTAssertEqual(constrained.width / constrained.height, 1.4, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(constrained.width, HalfScreenPanelMetrics.minimumWidth - 0.01)
        XCTAssertGreaterThanOrEqual(constrained.height, HalfScreenPanelMetrics.minimumHeight - 0.01)

        let frame = HalfScreenPanelMetrics.centeredFrame(for: constrained, in: smallScreen)
        let window = HalfScreenPanelMetrics.windowFrame(for: frame)
        XCTAssertEqual(frame.midX, smallScreen.midX, accuracy: 0.0001)
        XCTAssertEqual(frame.midY, smallScreen.midY, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(window.minX, smallScreen.minX - 0.01)
        XCTAssertGreaterThanOrEqual(window.minY, smallScreen.minY - 0.01)
        XCTAssertLessThanOrEqual(window.maxX, smallScreen.maxX + 0.01)
        XCTAssertLessThanOrEqual(window.maxY, smallScreen.maxY + 0.01)
    }

    func testPanelSizeSessionKeepsUserSizeOnReopenAndReconstrainsPerScreen() throws {
        let largeScreen = CGRect(x: -2200, y: -300, width: 1440, height: 900)
        let smallScreen = CGRect(x: 200, y: 100, width: 760, height: 520)
        var session = HalfScreenPanelSizeSession()
        XCTAssertNil(session.panelFrame(in: largeScreen))

        let chosen = CGSize(width: 1000, height: 1000 / 1.4)
        session.record(size: chosen, in: largeScreen)
        let reopened = try XCTUnwrap(session.panelFrame(in: largeScreen))
        XCTAssertEqual(reopened.width, chosen.width, accuracy: 0.001)
        XCTAssertEqual(reopened.height, chosen.height, accuracy: 0.001)
        XCTAssertEqual(reopened.midX, largeScreen.midX, accuracy: 0.001)
        XCTAssertEqual(reopened.midY, largeScreen.midY, accuracy: 0.001)

        // Same requested size is re-constrained on the other screen, but the
        // original user size remains available when reopening on the first.
        let constrainedSmall = try XCTUnwrap(session.panelFrame(in: smallScreen))
        XCTAssertLessThan(constrainedSmall.width, chosen.width)
        XCTAssertEqual(constrainedSmall.width / constrainedSmall.height, 1.4, accuracy: 0.001)
        XCTAssertEqual(constrainedSmall.midX, smallScreen.midX, accuracy: 0.001)
        XCTAssertEqual(constrainedSmall.midY, smallScreen.midY, accuracy: 0.001)
        let smallWindow = HalfScreenPanelMetrics.windowFrame(for: constrainedSmall)
        XCTAssertGreaterThanOrEqual(smallWindow.minX, smallScreen.minX - 0.01)
        XCTAssertGreaterThanOrEqual(smallWindow.minY, smallScreen.minY - 0.01)
        XCTAssertLessThanOrEqual(smallWindow.maxX, smallScreen.maxX + 0.01)
        XCTAssertLessThanOrEqual(smallWindow.maxY, smallScreen.maxY + 0.01)

        let restored = try XCTUnwrap(session.panelFrame(in: largeScreen))
        XCTAssertEqual(restored.width, chosen.width, accuracy: 0.001)
        XCTAssertEqual(restored.height, chosen.height, accuracy: 0.001)

        session.reset()
        XCTAssertNil(session.panelFrame(in: largeScreen))
    }

    func testMaximumPanelSizeLeavesPresentationMarginOnTinyScreen() {
        let tiny = CGRect(x: 0, y: 0, width: 300, height: 200)
        let maximum = HalfScreenPanelMetrics.maximumPanelSize(in: tiny)
        XCTAssertGreaterThan(maximum.width, 0)
        XCTAssertGreaterThan(maximum.height, 0)
        let frame = HalfScreenPanelMetrics.centeredFrame(for: maximum, in: tiny)
        let window = HalfScreenPanelMetrics.windowFrame(for: frame)
        XCTAssertLessThanOrEqual(window.width, tiny.width + 0.01)
        XCTAssertLessThanOrEqual(window.height, tiny.height + 0.01)

        let constrained = HalfScreenPanelMetrics.constrainedPanelSize(
            CGSize(width: 840, height: 600),
            in: tiny
        )
        XCTAssertGreaterThan(constrained.width, 0)
        XCTAssertGreaterThan(constrained.height, 0)
        let constrainedFrame = HalfScreenPanelMetrics.centeredFrame(for: constrained, in: tiny)
        let constrainedWindow = HalfScreenPanelMetrics.windowFrame(for: constrainedFrame)
        XCTAssertLessThanOrEqual(constrainedWindow.width, tiny.width + 0.01)
        XCTAssertLessThanOrEqual(constrainedWindow.height, tiny.height + 0.01)
        XCTAssertEqual(constrainedFrame.midX, tiny.midX, accuracy: 0.0001)
        XCTAssertEqual(constrainedFrame.midY, tiny.midY, accuracy: 0.0001)
    }
}
