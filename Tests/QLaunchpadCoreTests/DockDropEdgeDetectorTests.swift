import CoreGraphics
import XCTest
@testable import QLaunchpadCore

final class DockDropEdgeDetectorTests: XCTestCase {
    func testResolveEdgeFromPersistentInsets() {
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(
                orientationPreference: "bottom",
                screenSafeInsets: LaunchpadSafeInsets(top: 32, bottom: 70)
            ),
            .bottom
        )
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(
                orientationPreference: "bottom",
                screenSafeInsets: LaunchpadSafeInsets(top: 32, left: 80)
            ),
            .left
        )
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(
                orientationPreference: "bottom",
                screenSafeInsets: LaunchpadSafeInsets(top: 32, right: 80)
            ),
            .right
        )
    }

    func testResolveEdgeFallsBackToOrientationWhenAutoHiding() {
        let noInset = LaunchpadSafeInsets(top: 32)
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(orientationPreference: "left", screenSafeInsets: noInset),
            .left
        )
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(orientationPreference: "RIGHT", screenSafeInsets: noInset),
            .right
        )
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(orientationPreference: "bottom", screenSafeInsets: noInset),
            .bottom
        )
        XCTAssertEqual(
            DockDropEdgeDetector.resolveEdge(orientationPreference: nil, screenSafeInsets: .zero),
            .bottom
        )
    }

    func testTriggerDepthPersistentAndAutoHide() {
        let bottomPersistent = LaunchpadSafeInsets(top: 32, bottom: 70)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .bottom, screenSafeInsets: bottomPersistent),
            78,
            accuracy: 0.001
        )
        let smallBottomPersistent = LaunchpadSafeInsets(bottom: 20)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .bottom, screenSafeInsets: smallBottomPersistent),
            48,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .bottom, screenSafeInsets: .zero),
            32,
            accuracy: 0.001
        )
        let leftPersistent = LaunchpadSafeInsets(left: 64)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .left, screenSafeInsets: leftPersistent),
            64,
            accuracy: 0.001
        )
        let smallLeftPersistent = LaunchpadSafeInsets(left: 10)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .left, screenSafeInsets: smallLeftPersistent),
            24,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .left, screenSafeInsets: .zero),
            20,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .right, screenSafeInsets: .zero),
            20,
            accuracy: 0.001
        )
        // Auto-hide and minimal persistent left/right zones stay inside the
        // 48pt horizontal edge-paging strip.
        XCTAssertLessThan(
            DockDropEdgeDetector.triggerDepth(for: .left, screenSafeInsets: .zero),
            48
        )
        XCTAssertLessThan(
            DockDropEdgeDetector.triggerDepth(for: .right, screenSafeInsets: LaunchpadSafeInsets(right: 10)),
            48
        )
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(for: .right, screenSafeInsets: LaunchpadSafeInsets(right: 80)),
            80,
            accuracy: 0.001
        )
    }

    func testDeepEdgeDepth() {
        XCTAssertEqual(
            DockDropEdgeDetector.deepEdgeDepth(for: .bottom, screenSafeInsets: .zero),
            18,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.deepEdgeDepth(for: .left, screenSafeInsets: .zero),
            14,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.deepEdgeDepth(for: .right, screenSafeInsets: LaunchpadSafeInsets(right: 80)),
            14,
            accuracy: 0.001
        )
    }

    func testPersistentSideDockPreserveSideEdgePagingKeepsTriggerTight() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let insets = LaunchpadSafeInsets(left: 60, right: 80)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(
                for: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            ),
            21,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(
                for: .right,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            ),
            24,
            accuracy: 0.001
        )
        XCTAssertLessThanOrEqual(
            DockDropEdgeDetector.triggerDepth(
                for: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            ),
            24
        )
        // 35pt from the edge lies inside the 48pt edge-paging strip, so it must
        // not trigger a Dock drag even while moving toward the Dock.
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 35, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 35, y: 400),
                recentDeltaAppKit: CGVector(dx: -15, dy: 0),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 1405, y: 400),
                in: bounds,
                edge: .right,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        // Within <=24pt toward the Dock still triggers.
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 20, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        XCTAssertTrue(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 20, y: 400),
                recentDeltaAppKit: CGVector(dx: -10, dy: 0),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        XCTAssertTrue(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 1420, y: 400),
                recentDeltaAppKit: CGVector(dx: 10, dy: 0),
                in: bounds,
                edge: .right,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true
            )
        )
        // Bottom Dock behavior is unchanged by the side-paging flag.
        let bottom = LaunchpadSafeInsets(bottom: 70)
        XCTAssertEqual(
            DockDropEdgeDetector.triggerDepth(
                for: .bottom,
                screenSafeInsets: bottom,
                preserveSideEdgePaging: true
            ),
            78,
            accuracy: 0.001
        )
    }

    func testPointInDockTriggerZoneBottom() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let persistent = LaunchpadSafeInsets(top: 32, bottom: 70)
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: 77),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: persistent
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: 79),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: persistent
            )
        )
        // Auto-hiding Dock uses the 32pt depth.
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: 32),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: .zero
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: 33),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: .zero
            )
        )
    }

    func testPointInDockTriggerZoneLeftAndRight() {
        let bounds = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let insets = LaunchpadSafeInsets(left: 60, right: 100)
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 160, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 161, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets
            )
        )
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 1200, y: 400),
                in: bounds,
                edge: .right,
                screenSafeInsets: insets
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 1199, y: 400),
                in: bounds,
                edge: .right,
                screenSafeInsets: insets
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 500, y: 400),
                in: CGRect(x: 0, y: 0, width: 0, height: 800),
                edge: .left,
                screenSafeInsets: insets
            )
        )
    }

    func testPointInDockTriggerZoneRejectsPointsOutsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: -5),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: LaunchpadSafeInsets(bottom: 70)
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: -5, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: LaunchpadSafeInsets(left: 60)
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 1445, y: 400),
                in: bounds,
                edge: .right,
                screenSafeInsets: LaunchpadSafeInsets(right: 60)
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 720, y: 905),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: LaunchpadSafeInsets(bottom: 70)
            )
        )
    }

    func testEditableDockDragDirectionGating() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let bottomInsets = LaunchpadSafeInsets(bottom: 70)
        // Lateral drag along the bottom row in the outer band must not trigger.
        XCTAssertFalse(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 700, y: 50),
                recentDeltaAppKit: CGVector(dx: 30, dy: -2),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: bottomInsets
            )
        )
        // Downward pull into the bottom band triggers.
        XCTAssertTrue(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 700, y: 50),
                recentDeltaAppKit: CGVector(dx: 2, dy: -20),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: bottomInsets
            )
        )
        // Deep against the physical edge triggers even on lateral motion.
        XCTAssertTrue(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 700, y: 10),
                recentDeltaAppKit: CGVector(dx: 40, dy: 0),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: bottomInsets
            )
        )
        // Deep edge still rejects an active pull away from the Dock.
        XCTAssertFalse(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 700, y: 10),
                recentDeltaAppKit: CGVector(dx: 0, dy: 12),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: bottomInsets
            )
        )
        // Left/right Dock zones are tighter so a 48pt paging strip remains.
        let sideInsets = LaunchpadSafeInsets(left: 60, right: 60)
        XCTAssertTrue(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 60, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: sideInsets
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isPointInDockTriggerZone(
                CGPoint(x: 61, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: sideInsets
            )
        )
        XCTAssertLessThan(
            DockDropEdgeDetector.triggerDepth(for: .left, screenSafeInsets: .zero),
            48
        )
        XCTAssertTrue(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 8, y: 400),
                recentDeltaAppKit: CGVector(dx: 0, dy: 20),
                in: bounds,
                edge: .left,
                screenSafeInsets: sideInsets
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: CGPoint(x: 40, y: 400),
                recentDeltaAppKit: CGVector(dx: 0, dy: 20),
                in: bounds,
                edge: .left,
                screenSafeInsets: sideInsets
            )
        )
    }

    func testApproachRampSpanPreferredValuesAndEdgeSpecificRange() {
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128
            ),
            128 * 1.15,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 60
            ),
            100,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 300
            ),
            160,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .left,
                launchIconSize: 128
            ),
            96,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .right,
                launchIconSize: 40
            ),
            64,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .left,
                launchIconSize: 200
            ),
            100,
            accuracy: 0.001
        )
    }

    func testApproachRampSpanClampsToClearance() {
        let preferredBottom = min(max(128 * 1.15, 100), 160)
        // Compact screen: clearance is below the preferred span but above 48.
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: 60
            ),
            60,
            accuracy: 0.001
        )
        // Clearance below 48 still gets the compact 48pt floor.
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: 20
            ),
            48,
            accuracy: 0.001
        )
        // Large screen: clearance larger than preferred does not stretch past preferred.
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: 500
            ),
            preferredBottom,
            accuracy: 0.001
        )
        // Invalid clearance falls back to preferred.
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: 0
            ),
            preferredBottom,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: .nan
            ),
            preferredBottom,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.approachRampSpan(
                for: .bottom,
                launchIconSize: 128,
                availableClearance: .infinity
            ),
            preferredBottom,
            accuracy: 0.001
        )
    }

    func testDockApproachProgressSmoothstepInsideRamp() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let insets = LaunchpadSafeInsets(bottom: 70)
        let depth = DockDropEdgeDetector.triggerDepth(for: .bottom, screenSafeInsets: insets)
        XCTAssertEqual(depth, 78, accuracy: 0.001)
        let rampSpan: CGFloat = 100
        let midpointY = depth + rampSpan * 0.5

        // Exact midpoint of the ramp.
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: midpointY),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            ),
            0.5,
            accuracy: 0.001
        )
        // Exact trigger depth reaches 1.0.
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: depth),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            ),
            1.0,
            accuracy: 0.0001
        )
        // Inside the trigger zone stays clamped at 1.0.
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: 10),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            ),
            1.0,
            accuracy: 0.0001
        )
        // At and beyond the outer ramp boundary is 0.
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: depth + rampSpan),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            ),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: depth + rampSpan + 40),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            ),
            0.0,
            accuracy: 0.0001
        )

        // Monotonic smoothstep as the pointer descends through the ramp.
        var previous: CGFloat = -1
        for offset in stride(from: CGFloat(96), through: 0, by: -8) {
            let y = depth + offset
            let progress = DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: y),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: rampSpan
            )
            XCTAssertGreaterThanOrEqual(progress, previous)
            previous = progress
        }
    }

    func testDockApproachProgressRejectsPointsOutsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let insets = LaunchpadSafeInsets(bottom: 70)
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: -5),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: 100
            ),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: -5, y: 10),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: 100
            ),
            0.0,
            accuracy: 0.0001
        )
        // Multi-monitor window bounds: a point on another display is out of bounds.
        let secondaryBounds = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: 20),
                in: secondaryBounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: 100
            ),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 720, y: 20),
                in: bounds,
                edge: .bottom,
                screenSafeInsets: insets,
                rampSpan: 0
            ),
            0.0,
            accuracy: 0.0001
        )
    }

    func testDockApproachProgressLeftRightAndPreserveSideEdgePaging() {
        let bounds = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let insets = LaunchpadSafeInsets(left: 60, right: 80)
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 210, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                rampSpan: 100
            ),
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: 1170, y: 400),
                in: bounds,
                edge: .right,
                screenSafeInsets: insets,
                rampSpan: 100
            ),
            0.5,
            accuracy: 0.001
        )
        // preserveSideEdgePaging tightens the trigger depth; midpoint tracks it.
        let tightDepth = DockDropEdgeDetector.triggerDepth(
            for: .left,
            screenSafeInsets: insets,
            preserveSideEdgePaging: true
        )
        XCTAssertEqual(
            DockDropEdgeDetector.dockApproachProgress(
                appKitPoint: CGPoint(x: bounds.minX + tightDepth + 50, y: 400),
                in: bounds,
                edge: .left,
                screenSafeInsets: insets,
                preserveSideEdgePaging: true,
                rampSpan: 100
            ),
            0.5,
            accuracy: 0.001
        )
    }

    func testDockDragPreviewSizeUsesUserPreferredTileSize() {
        let size = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: 38,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(size, 38, accuracy: 0.001)
    }

    func testDockDragPreviewSizeClampsDockTileRange() {
        let large = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: 96,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(large, 64, accuracy: 0.001)

        let tiny = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: 16,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(tiny, 32, accuracy: 0.001)
    }

    func testDockDragPreviewSizeFallsBackToScreenInsetsOrDefault() {
        let fromBottomInset = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: nil,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(fromBottomInset, 58, accuracy: 0.001)

        let fromLeftInset = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: nil,
            screenSafeInsets: LaunchpadSafeInsets(left: 60),
            edge: .left
        )
        XCTAssertEqual(fromLeftInset, 48, accuracy: 0.001)

        let fromSmallInset = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: nil,
            screenSafeInsets: LaunchpadSafeInsets(right: 20),
            edge: .right
        )
        XCTAssertEqual(fromSmallInset, 48, accuracy: 0.001)

        let fromZeroInset = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 128,
            dockTileSizePreference: nil,
            screenSafeInsets: .zero,
            edge: .bottom
        )
        XCTAssertEqual(fromZeroInset, 48, accuracy: 0.001)
    }

    func testDockDragPreviewSizeCapsToLaunchIconFractionAndTinyIcons() {
        let capped = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 40,
            dockTileSizePreference: 64,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(capped, 28.8, accuracy: 0.001)

        let minimumCap = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 32,
            dockTileSizePreference: 64,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(minimumCap, 24, accuracy: 0.001)

        let tinyLaunchIcon = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 20,
            dockTileSizePreference: 38,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(tinyLaunchIcon, 20, accuracy: 0.001)

        let nonPositiveLaunchIcon = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: 0,
            dockTileSizePreference: 38,
            screenSafeInsets: LaunchpadSafeInsets(bottom: 70),
            edge: .bottom
        )
        XCTAssertEqual(nonPositiveLaunchIcon, 1, accuracy: 0.001)
    }

    func testStableDockDropURLMapsCryptexSafariFrontDoor() {
        let cryptex = URL(
            fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
        )
        let resolved = cryptex.standardizedFileURL.path
        let mapped = DockDropEdgeDetector.stableDockDropURL(
            for: cryptex,
            fileExists: { $0 == "/Applications/Safari.app" },
            resolveSymlink: { path in
                path == "/Applications/Safari.app"
                    ? resolved
                    : URL(fileURLWithPath: path).standardizedFileURL.path
            }
        )
        XCTAssertEqual(mapped.path, "/Applications/Safari.app")

        let normal = URL(fileURLWithPath: "/Applications/Notes.app")
        XCTAssertEqual(
            DockDropEdgeDetector.stableDockDropURL(
                for: normal,
                fileExists: { _ in true },
                resolveSymlink: { $0 }
            ).path,
            "/Applications/Notes.app"
        )
        // Missing front door returns the original URL.
        XCTAssertEqual(
            DockDropEdgeDetector.stableDockDropURL(
                for: cryptex,
                fileExists: { _ in false },
                resolveSymlink: { $0 }
            ),
            cryptex
        )
    }

    func testStableDockDropURLResolvesCryptexSidePrefixSymlink() {
        let cryptex = URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications/Safari.app")
        let resolved = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
        let mapped = DockDropEdgeDetector.stableDockDropURL(
            for: cryptex,
            fileExists: { $0 == "/Applications/Safari.app" },
            resolveSymlink: { path in
                if path == cryptex.path || path == "/Applications/Safari.app" {
                    return resolved
                }
                return URL(fileURLWithPath: path).standardizedFileURL.path
            }
        )
        XCTAssertEqual(mapped.path, "/Applications/Safari.app")
    }

    func testDragMovingTowardDock() {
        XCTAssertTrue(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: 2, dy: -20),
                edge: .bottom
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: 0, dy: 20),
                edge: .bottom
            )
        )
        // Horizontal page pan is not a Dock pull.
        XCTAssertFalse(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: -40, dy: -4),
                edge: .bottom
            )
        )
        XCTAssertTrue(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: -25, dy: 2),
                edge: .left
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: 25, dy: 2),
                edge: .left
            )
        )
        XCTAssertTrue(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: 25, dy: -2),
                edge: .right
            )
        )
        XCTAssertFalse(
            DockDropEdgeDetector.isDragMovingTowardDock(
                deltaAppKit: CGVector(dx: -25, dy: -2),
                edge: .right
            )
        )
    }
}
