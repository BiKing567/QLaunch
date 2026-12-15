import XCTest
import QLaunchpadCore

final class LaunchpadPageSnapTests: XCTestCase {
    func testMouseWheelUsesTheDominantAxisAndFlipsDirection() {
        XCTAssertEqual(
            LaunchpadPageSnap.mouseWheelPageDelta(deltaX: 0, deltaY: -1),
            1
        )
        XCTAssertEqual(
            LaunchpadPageSnap.mouseWheelPageDelta(deltaX: 4, deltaY: 1),
            -1
        )
    }

    func testMouseWheelIgnoresEmptyDelta() {
        XCTAssertNil(LaunchpadPageSnap.mouseWheelPageDelta(deltaX: 0, deltaY: 0))
        XCTAssertNil(LaunchpadPageSnap.mouseWheelPageDelta(deltaX: 0.005, deltaY: 0))
    }

    func testPreciseWheelWithoutPhasesUsesDiscretePaging() {
        XCTAssertTrue(
            LaunchpadPageSnap.isDiscreteWheel(
                isPrecise: true,
                phaseIsEmpty: true,
                momentumPhaseIsEmpty: true
            )
        )
        XCTAssertFalse(
            LaunchpadPageSnap.isDiscreteWheel(
                isPrecise: true,
                phaseIsEmpty: false,
                momentumPhaseIsEmpty: true
            )
        )
        XCTAssertTrue(
            LaunchpadPageSnap.isDiscreteWheel(
                isPrecise: false,
                phaseIsEmpty: false,
                momentumPhaseIsEmpty: false
            )
        )
    }

    func testDiscreteWheelCooldownUsesAcceptedEventTime() {
        XCTAssertTrue(
            LaunchpadPageSnap.acceptsDiscreteWheel(
                now: 0,
                lastAcceptedAt: -.infinity,
                cooldown: 0.8
            )
        )
        XCTAssertFalse(
            LaunchpadPageSnap.acceptsDiscreteWheel(
                now: 0.7,
                lastAcceptedAt: 0,
                cooldown: 0.8
            )
        )
        XCTAssertTrue(
            LaunchpadPageSnap.acceptsDiscreteWheel(
                now: 0.8,
                lastAcceptedAt: 0,
                cooldown: 0.8
            )
        )
    }

    func testMouseCommitIsLowerThanHalfPage() {
        XCTAssertLessThan(LaunchpadPageSnap.mouseCommitThreshold, 0.5)
        XCTAssertLessThan(
            LaunchpadPageSnap.mouseCommitThreshold,
            LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertLessThan(
            LaunchpadPageSnap.mouseFlickThreshold,
            LaunchpadPageSnap.trackpadFlickThreshold
        )
    }

    func testMousePanCommitsAfterShortDrag() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 0.18,
            origin: 0,
            velocity: 0,
            pageCount: 4,
            flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
            commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
        )
        XCTAssertEqual(page, 1)
    }

    func testMousePanSnapsBackBelowCommitThreshold() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 0.10,
            origin: 0,
            velocity: 0,
            pageCount: 4,
            flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
            commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
        )
        XCTAssertEqual(page, 0)
    }

    func testMousePanFlicksToNextPage() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 0.06,
            origin: 0,
            velocity: 0.5,
            pageCount: 4,
            flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
            commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
        )
        XCTAssertEqual(page, 1)
    }

    func testMousePanDoesNotLeaveTheCatalog() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 2.4,
            origin: 2,
            velocity: 1,
            pageCount: 3,
            flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
            commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
        )
        XCTAssertEqual(page, 2)
    }

    func testMousePanCanCrossMoreThanOnePage() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 1.6,
            origin: 0,
            velocity: 0,
            pageCount: 4,
            flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
            commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
        )
        XCTAssertEqual(page, 2)
    }

    func testDiscreteTargetPageStepsForwardAndBackward() {
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 0, pageDelta: 1, pageCount: 3, loopPages: true),
            1
        )
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 1, pageDelta: 1, pageCount: 3, loopPages: true),
            2
        )
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 2, pageDelta: -1, pageCount: 3, loopPages: true),
            1
        )
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 1, pageDelta: -1, pageCount: 3, loopPages: true),
            0
        )
    }

    func testDiscreteTargetPageWithLoopPagesWrapsAtBoundaries() {
        // Scrolling up at page 0 wraps to last page
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 0, pageDelta: -1, pageCount: 3, loopPages: true),
            2
        )
        // Scrolling down at last page wraps to first page
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 2, pageDelta: 1, pageCount: 3, loopPages: true),
            0
        )
    }

    func testDiscreteTargetPageWithoutLoopPagesClampsAtBoundaries() {
        // Scrolling up at page 0 stays at page 0
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 0, pageDelta: -1, pageCount: 3, loopPages: false),
            0
        )
        // Scrolling down at last page stays at last page
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 2, pageDelta: 1, pageCount: 3, loopPages: false),
            2
        )
    }

    func testDiscreteTargetPageSinglePageAlwaysZero() {
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 0, pageDelta: 1, pageCount: 1, loopPages: true),
            0
        )
        XCTAssertEqual(
            LaunchpadPageSnap.discreteTargetPage(currentPage: 0, pageDelta: -1, pageCount: 1, loopPages: true),
            0
        )
    }

    func testFastTrackpadFlickAcrossPageWithLoopPagesDoesNotWrapBackToStart() {
        // Reproduces the 2-page loopPages wrap-back bug when flicking past 0.92 or into rubber-band.
        let nearEnd = LaunchpadPageSnap.settledPage(
            offset: 0.95,
            origin: 0,
            accumulatedDelta: 1.05,
            velocity: 20,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(nearEnd, 1)

        let rubberBanded = LaunchpadPageSnap.settledPage(
            offset: 1.15,
            origin: 0,
            accumulatedDelta: 2.0,
            velocity: 20,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(rubberBanded, 1)
    }

    func testFastTrackpadFlickBackwardWithLoopPagesDoesNotWrapBackToLastPage() {
        let nearStart = LaunchpadPageSnap.settledPage(
            offset: 0.05,
            origin: 1,
            accumulatedDelta: -1.05,
            velocity: -20,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(nearStart, 0)

        let rubberBanded = LaunchpadPageSnap.settledPage(
            offset: -0.10,
            origin: 1,
            accumulatedDelta: -1.05,
            velocity: -20,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(rubberBanded, 0)
    }

    func testLoopPagesWrapsWhenGestureStartsAtBoundary() {
        let slowFromLast = LaunchpadPageSnap.settledPage(
            offset: 1.2,
            origin: 1,
            accumulatedDelta: 0.6,
            velocity: 0.2,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(slowFromLast, 0)

        let flickFromLast = LaunchpadPageSnap.settledPage(
            offset: 1.08,
            origin: 1,
            accumulatedDelta: 0.15,
            velocity: 3.0,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(flickFromLast, 0)

        let slowFromFirst = LaunchpadPageSnap.settledPage(
            offset: -0.2,
            origin: 0,
            accumulatedDelta: -0.6,
            velocity: -0.2,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(slowFromFirst, 1)

        let flickFromFirst = LaunchpadPageSnap.settledPage(
            offset: -0.08,
            origin: 0,
            accumulatedDelta: -0.15,
            velocity: -3.0,
            pageCount: 2,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(flickFromFirst, 1)
    }

    func testFastFlickInFourPageLayoutAdvancesOnePageWithoutOvershooting() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 0.95,
            origin: 0,
            accumulatedDelta: 0.95,
            velocity: 20,
            pageCount: 4,
            loopPages: true,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(page, 1)
    }

    func testPullBackReversalCancelsPageTurn() {
        let page = LaunchpadPageSnap.settledPage(
            offset: 0.65,
            origin: 0,
            accumulatedDelta: 0.65,
            velocity: -2.0,
            pageCount: 4,
            loopPages: false,
            flickThreshold: LaunchpadPageSnap.trackpadFlickThreshold,
            commitThreshold: LaunchpadPageSnap.trackpadCommitThreshold
        )
        XCTAssertEqual(page, 0)
    }

    func testResolveScrollAxisHandlesDominantAndDiagonalSwipes() {
        XCTAssertEqual(
            LaunchpadPageSnap.resolveScrollAxis(current: .undecided, accumX: 12, accumY: 2),
            .horizontal
        )
        XCTAssertEqual(
            LaunchpadPageSnap.resolveScrollAxis(current: .undecided, accumX: 2, accumY: 12),
            .vertical
        )
        // At ~45 degrees below tie-breaker distance (2 * lockPoints = 16), stay undecided while moving.
        XCTAssertEqual(
            LaunchpadPageSnap.resolveScrollAxis(current: .undecided, accumX: 11, accumY: 10),
            .undecided
        )
        // Past 2 * lockPoints, break diagonal deadlock in favor of dominant axis.
        XCTAssertEqual(
            LaunchpadPageSnap.resolveScrollAxis(current: .undecided, accumX: 16, accumY: 15),
            .horizontal
        )
        // Short diagonal swipe at gesture end (>= lockPoints) also resolves.
        XCTAssertEqual(
            LaunchpadPageSnap.resolveScrollAxis(current: .undecided, accumX: 9, accumY: 8, ended: true),
            .horizontal
        )
    }
}
