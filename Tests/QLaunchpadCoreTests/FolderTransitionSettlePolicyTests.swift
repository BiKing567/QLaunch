import XCTest
@testable import QLaunchpadCore

final class FolderTransitionSettlePolicyTests: XCTestCase {
    func testWaitsBeforeSettledFrameIsDrawnInBothDirections() {
        let opening = FolderTransitionSettlePolicy.evaluate(
            direction: .opening,
            hasDrawnSettledFrame: false,
            previewsReady: false,
            waitedDuration: 1.0
        )
        let closing = FolderTransitionSettlePolicy.evaluate(
            direction: .closing,
            hasDrawnSettledFrame: false,
            previewsReady: true,
            waitedDuration: 1.0
        )

        XCTAssertEqual(opening, .waitForSettledFrame)
        XCTAssertFalse(opening.shouldFinish)
        XCTAssertEqual(closing, .waitForSettledFrame)
        XCTAssertFalse(closing.shouldFinish)
    }

    func testOpeningSettlesImmediatelyOnceSettledFrameIsDrawn() {
        let outcome = FolderTransitionSettlePolicy.evaluate(
            direction: .opening,
            hasDrawnSettledFrame: true,
            previewsReady: false,
            waitedDuration: 0
        )

        XCTAssertEqual(outcome, .finishReady)
        XCTAssertTrue(outcome.shouldFinish)
    }

    func testClosingFinishesImmediatelyWhenPreviewsAreReady() {
        let outcome = FolderTransitionSettlePolicy.evaluate(
            direction: .closing,
            hasDrawnSettledFrame: true,
            previewsReady: true,
            waitedDuration: 0
        )

        XCTAssertEqual(outcome, .finishReady)
        XCTAssertTrue(outcome.shouldFinish)
    }

    func testClosingWaitsWhilePreviewsAreUnreadyWithinTimeout() {
        let outcome = FolderTransitionSettlePolicy.evaluate(
            direction: .closing,
            hasDrawnSettledFrame: true,
            previewsReady: false,
            waitedDuration: FolderTransitionSettlePolicy.closePreviewWaitTimeout - 0.01
        )

        XCTAssertEqual(outcome, .waitForPreviews)
        XCTAssertFalse(outcome.shouldFinish)
    }

    func testClosingFinishesWhenPreviewWaitTimesOut() {
        let outcome = FolderTransitionSettlePolicy.evaluate(
            direction: .closing,
            hasDrawnSettledFrame: true,
            previewsReady: false,
            waitedDuration: FolderTransitionSettlePolicy.closePreviewWaitTimeout
        )

        XCTAssertEqual(outcome, .finishTimedOut)
        XCTAssertTrue(outcome.shouldFinish)
    }

    func testPresentationGateUnlocksOnceOnNormalClosePresentation() {
        var gate = FolderTransitionPresentationGate()
        gate.arm(generation: 7, requiresRootFrame: true)

        XCTAssertTrue(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 7,
                isTransitionActive: false,
                isPreparingFolderOpen: false,
                isRootFrame: true
            )
        )
        XCTAssertTrue(gate.markPresented(generation: 7, currentGeneration: 7))
        XCTAssertFalse(gate.isAwaitingPresentation)
        XCTAssertFalse(gate.markPresented(generation: 7, currentGeneration: 7))
        XCTAssertFalse(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 7,
                isTransitionActive: false,
                isPreparingFolderOpen: false,
                isRootFrame: true
            )
        )
    }

    func testPresentationGateRequiresIdleRootFrameWhenClosingFolder() {
        var gate = FolderTransitionPresentationGate()
        gate.arm(generation: 3, requiresRootFrame: true)

        XCTAssertFalse(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 3,
                isTransitionActive: false,
                isPreparingFolderOpen: false,
                isRootFrame: false
            )
        )
        XCTAssertFalse(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 3,
                isTransitionActive: true,
                isPreparingFolderOpen: false,
                isRootFrame: true
            )
        )
        XCTAssertFalse(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 3,
                isTransitionActive: false,
                isPreparingFolderOpen: true,
                isRootFrame: true
            )
        )
        XCTAssertTrue(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 3,
                isTransitionActive: false,
                isPreparingFolderOpen: false,
                isRootFrame: true
            )
        )
    }

    func testPresentationGateIgnoresStaleGenerationAndStopsAfterDisarm() {
        var gate = FolderTransitionPresentationGate()
        gate.arm(generation: 9, requiresRootFrame: true)

        XCTAssertFalse(gate.markPresented(generation: 8, currentGeneration: 9))
        XCTAssertFalse(gate.markPresented(generation: 9, currentGeneration: 10))
        XCTAssertTrue(gate.isAwaitingPresentation)

        gate.disarm()
        XCTAssertFalse(gate.isAwaitingPresentation)
        XCTAssertFalse(
            gate.shouldAttachPresentedHandler(
                currentGeneration: 9,
                isTransitionActive: false,
                isPreparingFolderOpen: false,
                isRootFrame: true
            )
        )
        XCTAssertFalse(gate.markPresented(generation: 9, currentGeneration: 9))
    }

    func testPresentationGateContinuesRetryUntilPresentedHiddenOrReplaced() {
        var gate = FolderTransitionPresentationGate()
        gate.arm(generation: 5, requiresRootFrame: true)

        XCTAssertTrue(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 5,
                currentGeneration: 5,
                hasPendingTransitionEnd: false,
                isInputLocked: true,
                isWindowPresented: true,
                isWindowVisible: true
            )
        )
        XCTAssertFalse(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 5,
                currentGeneration: 5,
                hasPendingTransitionEnd: false,
                isInputLocked: true,
                isWindowPresented: false,
                isWindowVisible: true
            )
        )
        XCTAssertFalse(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 5,
                currentGeneration: 5,
                hasPendingTransitionEnd: false,
                isInputLocked: true,
                isWindowPresented: true,
                isWindowVisible: false
            )
        )
        XCTAssertFalse(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 5,
                currentGeneration: 6,
                hasPendingTransitionEnd: true,
                isInputLocked: true,
                isWindowPresented: true,
                isWindowVisible: true
            )
        )

        XCTAssertTrue(gate.markPresented(generation: 5, currentGeneration: 5))
        XCTAssertFalse(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 5,
                currentGeneration: 5,
                hasPendingTransitionEnd: false,
                isInputLocked: true,
                isWindowPresented: true,
                isWindowVisible: true
            )
        )

        gate.arm(generation: 6, requiresRootFrame: true)
        gate.disarm()
        XCTAssertFalse(
            gate.shouldContinuePresentationRetry(
                expectedGeneration: 6,
                currentGeneration: 6,
                hasPendingTransitionEnd: false,
                isInputLocked: false,
                isWindowPresented: true,
                isWindowVisible: true
            )
        )
    }
}

@MainActor
private final class AdvancingRetryQueue {
    private(set) var entries: [(delay: TimeInterval, work: DispatchWorkItem)] = []

    func enqueue(_ delay: TimeInterval, _ work: DispatchWorkItem) {
        entries.append((delay, work))
    }

    func perform(_ index: Int) {
        guard entries.indices.contains(index) else {
            XCTFail("Missing scheduled retry at index \(index)")
            return
        }
        entries[index].work.perform()
    }
}

final class FolderClosePresentationRetryTests: XCTestCase {
    func testRetriesThroughSeventeenthFrameAndStopsAfterPresentation() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var gate = FolderTransitionPresentationGate()
            gate.arm(generation: 1, requiresRootFrame: true)
            // The initial root frame was submitted before the first retry.
            var frames = 1
            XCTAssertFalse(retry.isScheduled)
            retry.startIfNeeded(while: { gate.isAwaitingPresentation }, redraw: {
                frames += 1
                XCTAssertTrue(gate.shouldAttachPresentedHandler(
                    currentGeneration: 1, isTransitionActive: false,
                    isPreparingFolderOpen: false, isRootFrame: true
                ))
            })

            for attempt in 0..<16 {
                guard queue.entries.indices.contains(attempt) else {
                    XCTFail("Missing retry after frame \(frames)")
                    return
                }
                XCTAssertEqual(queue.entries[attempt].delay, attempt < 4 ? 0.5 : 1.0)
                XCTAssertTrue(retry.isScheduled)
                queue.perform(attempt)
                XCTAssertEqual(frames, attempt + 2)
                XCTAssertTrue(gate.isAwaitingPresentation)
            }

            XCTAssertTrue(gate.markPresented(generation: 1, currentGeneration: 1))
            retry.cancel()
            XCTAssertFalse(retry.isScheduled)
            queue.perform(16)
            XCTAssertEqual(frames, 17)
            XCTAssertEqual(queue.entries.count, 17)
            XCTAssertFalse(gate.markPresented(generation: 1, currentGeneration: 1))
        }
    }

    func testRepeatedStartDuringUnavailableCloseFramesDoesNotResetCadence() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var frames = 0

            @MainActor
            func scheduleRetry() {
                retry.startIfNeeded(while: { true }, redraw: {
                    frames += 1
                    scheduleRetry()
                })
            }

            scheduleRetry()
            for attempt in 0..<12 {
                scheduleRetry()
                XCTAssertEqual(queue.entries.count, attempt + 1)
                XCTAssertEqual(queue.entries[attempt].delay, attempt < 4 ? 0.5 : 1.0)
                queue.perform(attempt)
                XCTAssertEqual(frames, attempt + 1)
            }

            // Finishing the morph before the first successful root frame
            // must continue the existing retry sequence.
            scheduleRetry()
            XCTAssertEqual(queue.entries.count, 13)
            XCTAssertEqual(queue.entries[12].delay, 1.0)
            retry.cancel()
            queue.perform(12)
            XCTAssertEqual(frames, 12)
            XCTAssertFalse(retry.isScheduled)
        }
    }

    func testCancelAndStaleWorkCannotAffectNextGeneration() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var gate = FolderTransitionPresentationGate()
            var generation: UInt64 = 1
            var frames = 0
            gate.arm(generation: generation, requiresRootFrame: true)
            retry.startIfNeeded(while: { gate.isAwaitingPresentation }, redraw: { frames += 1 })
            XCTAssertEqual(queue.entries.count, 1)
            retry.cancel()
            generation = 2
            gate.arm(generation: generation, requiresRootFrame: true)
            retry.startIfNeeded(while: { gate.isAwaitingPresentation }, redraw: { frames += 1 })
            XCTAssertEqual(queue.entries.count, 2)

            XCTAssertFalse(gate.markPresented(generation: 1, currentGeneration: generation))
            queue.perform(0)
            XCTAssertTrue(gate.isAwaitingPresentation)
            XCTAssertEqual(frames, 0)
            XCTAssertEqual(queue.entries.count, 2)
            queue.perform(1)
            XCTAssertEqual(frames, 1)
            XCTAssertEqual(queue.entries.count, 3)
            retry.cancel()
            queue.perform(2)
            XCTAssertEqual(frames, 1)
            XCTAssertEqual(queue.entries.count, 3)
        }
    }

    func testHiddenWindowStopsWithoutAnotherRedrawOrEnqueue() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var gate = FolderTransitionPresentationGate()
            gate.arm(generation: 1, requiresRootFrame: true)
            var visible = true
            var frames = 0
            retry.startIfNeeded(while: {
                gate.shouldContinuePresentationRetry(
                    expectedGeneration: 1, currentGeneration: 1,
                    hasPendingTransitionEnd: false, isInputLocked: true,
                    isWindowPresented: true, isWindowVisible: visible
                )
            }, redraw: { frames += 1 })
            XCTAssertEqual(queue.entries.count, 1)
            visible = false
            queue.perform(0)
            XCTAssertFalse(retry.isScheduled)
            XCTAssertEqual(frames, 0)
            XCTAssertEqual(queue.entries.count, 1)
        }
    }

    func testSynchronousCancelAndRestartDuringRedraw() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var oldFrames = 0
            var newFrames = 0
            retry.startIfNeeded(while: { true }, redraw: {
                oldFrames += 1
                retry.cancel()
                retry.startIfNeeded(while: { true }, redraw: { newFrames += 1 })
            })
            XCTAssertEqual(queue.entries.count, 1)
            queue.perform(0)
            XCTAssertEqual(oldFrames, 1)
            XCTAssertEqual(queue.entries.count, 2)
            queue.perform(1)
            XCTAssertEqual(newFrames, 1)
            XCTAssertEqual(queue.entries.count, 3)
            retry.cancel()
            queue.perform(2)
            XCTAssertEqual(newFrames, 1)
            XCTAssertEqual(queue.entries.count, 3)
        }
    }

    func testSynchronousCancelDuringRedrawDoesNotEnqueue() async {
        await MainActor.run {
            let queue = AdvancingRetryQueue()
            let retry = FolderClosePresentationRetry(enqueue: queue.enqueue)
            var frames = 0
            retry.startIfNeeded(while: { true }, redraw: {
                frames += 1
                retry.cancel()
            })
            XCTAssertEqual(queue.entries.count, 1)
            queue.perform(0)
            XCTAssertEqual(frames, 1)
            XCTAssertEqual(queue.entries.count, 1)
        }
    }
}
