import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class DockDragStateTests: XCTestCase {
    func testCanvasEdgePanIsBlockedWhileExternalDockDragIsActive() {
        XCTAssertFalse(
            DockDragStateRules.blocksCanvasEdgePan(isExternalDockDragActive: false)
        )
        XCTAssertTrue(
            DockDragStateRules.blocksCanvasEdgePan(isExternalDockDragActive: true)
        )
    }

    func testCancelActiveDragCoversExternalDockDragAlone() {
        XCTAssertFalse(
            DockDragStateRules.shouldCancelActiveDrag(
                didDrag: false,
                draggedAppID: nil,
                isDragSessionActive: false,
                isExternalDockDragActive: false
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldCancelActiveDrag(
                didDrag: false,
                draggedAppID: nil,
                isDragSessionActive: false,
                isExternalDockDragActive: true
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldCancelActiveDrag(
                didDrag: true,
                draggedAppID: nil,
                isDragSessionActive: false,
                isExternalDockDragActive: false
            )
        )
    }

    func testExternalDragSessionEndDeduplicatesDelegateNotification() {
        XCTAssertFalse(
            DockDragStateRules.shouldNotifyDelegateOnSessionEnd(
                wasExternalDockDragActive: false
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldNotifyDelegateOnSessionEnd(
                wasExternalDockDragActive: true
            )
        )
    }

    func testHiddenResetClearsOnlyActiveExternalDragState() {
        XCTAssertFalse(
            DockDragStateRules.shouldClearExternalStateForHidden(
                isExternalDockDragActive: false
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldClearExternalStateForHidden(
                isExternalDockDragActive: true
            )
        )
    }

    func testReturnToGridAnimationOnlyRunsForCancelledActiveExternalDrag() {
        XCTAssertTrue(
            DockDragStateRules.shouldAnimateReturnToGrid(
                wasExternalDockDragActive: true,
                didAcceptDrop: false
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldAnimateReturnToGrid(
                wasExternalDockDragActive: true,
                didAcceptDrop: true
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldAnimateReturnToGrid(
                wasExternalDockDragActive: false,
                didAcceptDrop: false
            )
        )
    }

    func testReleaseScaleFromDockPreviewToGridIcon() {
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: 38, gridIconSize: 128),
            0.296875,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: 0, gridIconSize: 128),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: 38, gridIconSize: 0),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: -10, gridIconSize: 128),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: 10, gridIconSize: 128),
            0.2,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DockDragStateRules.releaseScale(previewSize: 200, gridIconSize: 128),
            1.0,
            accuracy: 0.0001
        )
    }

    func testFocusRestoreRequiresVisiblePresentationAndNoActiveDrag() {
        XCTAssertTrue(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: false,
                frontmostProcessIdentifier: 999,
                frontmostBundleIdentifier: "com.apple.finder",
                ownProcessIdentifier: 123
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: true,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: false,
                frontmostProcessIdentifier: nil,
                frontmostBundleIdentifier: nil,
                ownProcessIdentifier: 123
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .dismissing,
                didAcceptDrop: false,
                frontmostProcessIdentifier: nil,
                frontmostBundleIdentifier: nil,
                ownProcessIdentifier: 123
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: false,
                presentation: .visible,
                didAcceptDrop: false,
                frontmostProcessIdentifier: nil,
                frontmostBundleIdentifier: nil,
                ownProcessIdentifier: 123
            )
        )
    }

    func testAcceptedDropFocusRestoreRespectsOtherFrontmostApp() {
        XCTAssertTrue(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: true,
                frontmostProcessIdentifier: 123,
                frontmostBundleIdentifier: "com.example.qlaunch",
                ownProcessIdentifier: 123
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: true,
                frontmostProcessIdentifier: nil,
                frontmostBundleIdentifier: nil,
                ownProcessIdentifier: 123
            )
        )
        XCTAssertTrue(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: true,
                frontmostProcessIdentifier: 999,
                frontmostBundleIdentifier: "com.apple.dock",
                ownProcessIdentifier: 123
            )
        )
        XCTAssertFalse(
            DockDragStateRules.shouldRestoreFocusAfterExternalDockDrag(
                isExternalDockDragActive: false,
                panelVisible: true,
                presentation: .visible,
                didAcceptDrop: true,
                frontmostProcessIdentifier: 999,
                frontmostBundleIdentifier: "com.apple.finder",
                ownProcessIdentifier: 123
            )
        )
    }
}
