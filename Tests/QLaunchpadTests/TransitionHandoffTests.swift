import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class TransitionHandoffTests: XCTestCase {
    @MainActor
    func testHalfScreenFolderTransitionKeepsFullSourcePageAlpha() {
        let fade = LaunchpadMetalView.folderTransitionSourcePageFade(
            isInfiniteCanvas: false,
            isHalfScreen: true,
            sourceCenterX: 40,
            midX: 420,
            boundsWidth: 840
        )
        XCTAssertEqual(fade, 1.0, accuracy: 0.0001)
    }

    @MainActor
    func testFullScreenFolderTransitionRetainsHorizontalPageFade() {
        let center = LaunchpadMetalView.folderTransitionSourcePageFade(
            isInfiniteCanvas: false,
            isHalfScreen: false,
            sourceCenterX: 420,
            midX: 420,
            boundsWidth: 840
        )
        XCTAssertEqual(center, 1.0, accuracy: 0.0001)

        let edge = LaunchpadMetalView.folderTransitionSourcePageFade(
            isInfiniteCanvas: false,
            isHalfScreen: false,
            sourceCenterX: 0,
            midX: 420,
            boundsWidth: 840
        )
        XCTAssertEqual(edge, 0.65, accuracy: 0.0001)
    }

    @MainActor
    func testInfiniteCanvasFolderTransitionHasNoHorizontalPageFade() {
        let fade = LaunchpadMetalView.folderTransitionSourcePageFade(
            isInfiniteCanvas: true,
            isHalfScreen: false,
            sourceCenterX: 0,
            midX: 420,
            boundsWidth: 840
        )
        XCTAssertEqual(fade, 1.0, accuracy: 0.0001)
    }

    @MainActor
    func testFolderPresentationRequiresActualPresentedTimeWhenDepthIsVisible() {
        XCTAssertFalse(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0,
                requiresVisibleRoot: true
            )
        )
        XCTAssertTrue(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0.016,
                requiresVisibleRoot: true
            )
        )
        XCTAssertTrue(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0,
                requiresVisibleRoot: false
            )
        )
    }

    func testDepthRevealPolicyHidesBakedSurfaceUntilProgressRevealsIt() {
        var policy = FolderDepthRevealPolicy()
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: false), 0)

        policy.reveal()
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: false), 1)
        XCTAssertEqual(policy.contentOpacity(isReady: false, isHidden: false), 0)
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: true), 0)

        policy.hide()
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: false), 0)

        policy.reveal()
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: false), 1)
    }

    @MainActor
    func testRejectedPresentationKeepsGateArmedAndRetryRequestsNextFrame() {
        let queue = TransitionRetryQueue()
        let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
        var gate = FolderTransitionPresentationGate()
        gate.arm(generation: 1, requiresRootFrame: true)

        // A drawable that was never presented must not unlock the close.
        XCTAssertFalse(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0,
                requiresVisibleRoot: true
            )
        )
        XCTAssertTrue(gate.isAwaitingPresentation)

        var requestedFrames = 0
        retry.startIfNeeded(while: {
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 1,
                currentGeneration: 1,
                hasPendingTransitionEnd: false,
                isInputLocked: true,
                isWindowPresented: true,
                isWindowVisible: true
            )
        }, redraw: {
            requestedFrames += 1
        })

        XCTAssertEqual(queue.entries.count, 1)
        XCTAssertEqual(queue.entries[0].delay, 0.5, accuracy: 0.0001)
        queue.perform(0)
        XCTAssertEqual(requestedFrames, 1)
        XCTAssertTrue(gate.isAwaitingPresentation)
        XCTAssertTrue(retry.isScheduled)
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertEqual(queue.entries[1].delay, 0.5, accuracy: 0.0001)

        // The next frame's real presentation callback still completes the close.
        XCTAssertTrue(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0.016,
                requiresVisibleRoot: true
            )
        )
        XCTAssertTrue(gate.markPresented(generation: 1, currentGeneration: 1))
        retry.cancel()
        XCTAssertFalse(retry.isScheduled)
        XCTAssertFalse(gate.isAwaitingPresentation)
    }

    @MainActor
    func testFullScreenAndNonAnimatedBackgroundAcceptPresentationWithoutDepthGate() {
        XCTAssertTrue(
            LaunchpadMetalView.shouldAcceptFolderPresentation(
                presentedTime: 0,
                requiresVisibleRoot: false
            )
        )
        var policy = FolderDepthRevealPolicy()
        policy.reveal()
        XCTAssertEqual(policy.contentOpacity(isReady: true, isHidden: false), 1)
    }
}

@MainActor
private final class TransitionRetryQueue {
    private(set) var entries: [(delay: TimeInterval, work: DispatchWorkItem)] = []

    func enqueue(_ delay: TimeInterval, _ work: DispatchWorkItem) {
        entries.append((delay: delay, work: work))
    }

    func perform(_ index: Int) {
        guard entries.indices.contains(index) else {
            XCTFail("Missing scheduled retry at index \(index)")
            return
        }
        entries[index].work.perform()
    }
}
