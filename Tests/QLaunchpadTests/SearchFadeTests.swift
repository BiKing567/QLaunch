import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class SearchFadeTests: XCTestCase {
    func testSearchChromeFadeFollowsRootTransitionAndClamps() {
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 0, isFolderOpen: false, reduceMotion: false),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 0.22, isFolderOpen: true, reduceMotion: false),
            0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 1, isFolderOpen: true, reduceMotion: false),
            0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: -1, isFolderOpen: false, reduceMotion: false),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 2, isFolderOpen: true, reduceMotion: false),
            0,
            accuracy: 0.0001
        )

        let midpoint = SearchChromeFadePolicy.opacity(
            progress: 0.11,
            isFolderOpen: false,
            reduceMotion: false
        )
        XCTAssertGreaterThan(midpoint, 0)
        XCTAssertLessThan(midpoint, 1)
        XCTAssertEqual(
            midpoint,
            ScrollEdgeBlur.rootTransitionWeight(progress: 0.11),
            accuracy: 0.0001
        )
    }

    func testSearchChromeFadeIsContinuousWhenTransitionReverses() {
        let opening = SearchChromeFadePolicy.opacity(
            progress: 0.08,
            isFolderOpen: true,
            reduceMotion: false
        )
        let closing = SearchChromeFadePolicy.opacity(
            progress: 0.08,
            isFolderOpen: false,
            reduceMotion: false
        )
        XCTAssertEqual(opening, closing, accuracy: 0.0001)

        let before = SearchChromeFadePolicy.opacity(
            progress: 0.10,
            isFolderOpen: true,
            reduceMotion: false
        )
        let after = SearchChromeFadePolicy.opacity(
            progress: 0.09,
            isFolderOpen: false,
            reduceMotion: false
        )
        XCTAssertGreaterThan(after, before)
        XCTAssertLessThan(after - before, 0.1)
    }

    func testReduceMotionSnapsSearchChromeToFolderState() {
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 0.1, isFolderOpen: true, reduceMotion: true),
            0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SearchChromeFadePolicy.opacity(progress: 0.9, isFolderOpen: false, reduceMotion: true),
            1,
            accuracy: 0.0001
        )
    }

    func testSearchChromeHitTestingAndFocusPolicy() {
        XCTAssertFalse(SearchChromeFadePolicy.isInteractive(opacity: 0))
        XCTAssertFalse(SearchChromeFadePolicy.isInteractive(opacity: 0.05))
        XCTAssertTrue(SearchChromeFadePolicy.isInteractive(opacity: 0.06))
        XCTAssertTrue(SearchChromeFadePolicy.isInteractive(opacity: 1))

        XCTAssertFalse(SearchChromeFadePolicy.acceptsFocus(isFolderOpen: true))
        XCTAssertTrue(SearchChromeFadePolicy.acceptsFocus(isFolderOpen: false))
        XCTAssertTrue(SearchChromeFadePolicy.shouldResignFocus(isFolderOpen: true))
        XCTAssertFalse(SearchChromeFadePolicy.shouldResignFocus(isFolderOpen: false))
    }

    @MainActor
    func testSearchChromeFadeModelTracksProgressInterruptionAndReduceMotion() {
        let model = SearchChromeFadeModel()
        XCTAssertEqual(model.opacity, 1, accuracy: 0.0001)
        XCTAssertTrue(model.isInteractive)
        XCTAssertTrue(model.acceptsFocus)

        model.update(progress: 0.10, isFolderOpen: true, reduceMotion: false)
        let openingOpacity = model.opacity
        XCTAssertGreaterThan(openingOpacity, 0)
        XCTAssertLessThan(openingOpacity, 1)
        XCTAssertTrue(model.isInteractive)
        XCTAssertFalse(model.acceptsFocus)

        model.update(progress: 0.22, isFolderOpen: true, reduceMotion: false)
        XCTAssertEqual(model.opacity, 0, accuracy: 0.0001)
        XCTAssertFalse(model.isInteractive)
        XCTAssertFalse(model.acceptsFocus)

        // Reversing mid-flight uses the same progress curve, so opacity rises
        // continuously instead of jumping to a new animation.
        model.update(progress: 0.10, isFolderOpen: false, reduceMotion: false)
        XCTAssertEqual(model.opacity, openingOpacity, accuracy: 0.0001)
        XCTAssertTrue(model.isInteractive)
        XCTAssertTrue(model.acceptsFocus)

        model.sync(isFolderOpen: true, reduceMotion: false)
        XCTAssertEqual(model.opacity, 0, accuracy: 0.0001)
        XCTAssertFalse(model.isInteractive)
        XCTAssertFalse(model.acceptsFocus)

        model.sync(isFolderOpen: false, reduceMotion: false)
        XCTAssertEqual(model.opacity, 1, accuracy: 0.0001)
        XCTAssertTrue(model.isInteractive)
        XCTAssertTrue(model.acceptsFocus)

        model.update(progress: 0.05, isFolderOpen: true, reduceMotion: true)
        XCTAssertEqual(model.opacity, 0, accuracy: 0.0001)
        XCTAssertFalse(model.isInteractive)
        XCTAssertFalse(model.acceptsFocus)

        model.update(progress: 0.05, isFolderOpen: false, reduceMotion: true)
        XCTAssertEqual(model.opacity, 1, accuracy: 0.0001)
        XCTAssertTrue(model.isInteractive)
        XCTAssertTrue(model.acceptsFocus)
    }
}
