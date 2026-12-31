import AppKit
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class HalfBlankClickTests: XCTestCase {
    func testHalfScreenBlankClickInsidePanelDoesNotDismissLaunchpad() {
        XCTAssertFalse(
            LaunchpadEmptyAreaClickPolicy.dismissesLaunchpad(
                isHalfScreen: true,
                didDrag: false
            )
        )
    }

    func testFullscreenBlankClickStillDismissesLaunchpad() {
        XCTAssertTrue(
            LaunchpadEmptyAreaClickPolicy.dismissesLaunchpad(
                isHalfScreen: false,
                didDrag: false
            )
        )
    }

    func testDraggingBlankAreaNeverDismissesInEitherMode() {
        XCTAssertFalse(
            LaunchpadEmptyAreaClickPolicy.dismissesLaunchpad(
                isHalfScreen: true,
                didDrag: true
            )
        )
        XCTAssertFalse(
            LaunchpadEmptyAreaClickPolicy.dismissesLaunchpad(
                isHalfScreen: false,
                didDrag: true
            )
        )
    }

    func testHalfScreenTransparentMarginRemainsOutsidePanelContainer() {
        let panel = CGRect(x: 100, y: 100, width: 700, height: 500)
        let window = HalfScreenPanelMetrics.windowFrame(for: panel)
        let container = HalfScreenPanelMetrics.containerFrame(
            in: window,
            panelSize: panel.size
        )

        XCTAssertGreaterThan(window.width, panel.width)
        XCTAssertGreaterThan(window.height, panel.height)
        XCTAssertEqual(container.width, panel.width, accuracy: 0.001)
        XCTAssertEqual(container.height, panel.height, accuracy: 0.001)
        XCTAssertFalse(container.contains(CGPoint(x: 1, y: 1)))
        XCTAssertTrue(container.contains(CGPoint(x: container.midX, y: container.midY)))
    }

    func testFolderOutsideCardStillCountsAsOutsideForCollapse() {
        let metrics = FolderCardMetrics(
            boundsSize: CGSize(width: 900, height: 700),
            itemCount: 3,
            targetColumns: 7,
            maxVisibleRows: 4,
            iconSize: 80
        )
        XCTAssertTrue(metrics.isAppKitPointInsideCard(
            CGPoint(x: metrics.cardRect.midX, y: metrics.boundsSize.height - metrics.cardRect.midY)
        ))
        XCTAssertFalse(metrics.isAppKitPointInsideCard(CGPoint(x: 4, y: 4)))
    }
}
