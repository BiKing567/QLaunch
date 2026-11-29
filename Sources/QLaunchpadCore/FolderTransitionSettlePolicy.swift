import Foundation

public enum FolderTransitionDirection: Equatable, Sendable {
    case opening
    case closing
}

public enum FolderTransitionSettleOutcome: Equatable, Sendable {
    case waitForSettledFrame
    case waitForPreviews
    case finishReady
    case finishTimedOut

    public var shouldFinish: Bool {
        self == .finishReady || self == .finishTimedOut
    }
}

public enum FolderTransitionSettlePolicy {
    /// Upper bound to wait for destination folder preview images after the
    /// closing morph reaches its settled frame before completing handoff
    /// with existing retained/foreground images.
    public static let closePreviewWaitTimeout: TimeInterval = 0.12

    public static let initialPresentationRetryInterval: TimeInterval = 0.5
    public static let sustainedPresentationRetryInterval: TimeInterval = 1.0
    public static let initialPresentationRetryCount: Int = 4

    public static func presentationRetryInterval(attempt: Int) -> TimeInterval {
        attempt < initialPresentationRetryCount
            ? initialPresentationRetryInterval
            : sustainedPresentationRetryInterval
    }

    public static func evaluate(
        direction: FolderTransitionDirection,
        hasDrawnSettledFrame: Bool,
        previewsReady: Bool,
        waitedDuration: TimeInterval,
        timeout: TimeInterval = closePreviewWaitTimeout
    ) -> FolderTransitionSettleOutcome {
        guard hasDrawnSettledFrame else {
            return .waitForSettledFrame
        }
        switch direction {
        case .opening:
            // Settled open folder view renders full-size Metal icons with no 9-grid thumbnails.
            return .finishReady
        case .closing:
            if previewsReady {
                return .finishReady
            }
            if waitedDuration >= max(0, timeout) {
                return .finishTimedOut
            }
            return .waitForPreviews
        }
    }
}

/// Tracks whether the current folder transition generation still needs an
/// actually presented frame before input unlock and teardown run.
///
/// Checking `shouldAttachPresentedHandler` intentionally keeps the gate armed
/// across commit retries and subsequent normal frames until `markPresented`
/// observes a matching presentation callback or `disarm()` resets the state.
public struct FolderTransitionPresentationGate: Equatable, Sendable {
    public private(set) var awaitingGeneration: UInt64?
    public private(set) var settledGeneration: UInt64 = 0
    public private(set) var requiresRootFrame: Bool = false

    public init() {}

    public var isAwaitingPresentation: Bool {
        awaitingGeneration != nil
    }

    public mutating func arm(generation: UInt64, requiresRootFrame: Bool) {
        awaitingGeneration = generation
        self.requiresRootFrame = requiresRootFrame
    }

    public mutating func disarm() {
        awaitingGeneration = nil
        requiresRootFrame = false
    }

    public func shouldAttachPresentedHandler(
        currentGeneration: UInt64,
        isTransitionActive: Bool,
        isPreparingFolderOpen: Bool,
        isRootFrame: Bool
    ) -> Bool {
        guard !isTransitionActive, !isPreparingFolderOpen else { return false }
        guard awaitingGeneration == currentGeneration else { return false }
        guard settledGeneration != currentGeneration else { return false }
        if requiresRootFrame && !isRootFrame {
            return false
        }
        return true
    }

    @discardableResult
    public mutating func markPresented(
        generation: UInt64,
        currentGeneration: UInt64
    ) -> Bool {
        guard currentGeneration == generation,
              awaitingGeneration == generation,
              settledGeneration != generation else {
            return false
        }
        settledGeneration = generation
        awaitingGeneration = nil
        requiresRootFrame = false
        return true
    }

    public func shouldContinuePresentationRetry(
        expectedGeneration: UInt64,
        currentGeneration: UInt64,
        hasPendingTransitionEnd: Bool,
        isInputLocked: Bool,
        isWindowPresented: Bool,
        isWindowVisible: Bool
    ) -> Bool {
        guard isWindowPresented,
              isWindowVisible,
              currentGeneration == expectedGeneration,
              settledGeneration != expectedGeneration else {
            return false
        }
        return hasPendingTransitionEnd
            || isInputLocked
            || awaitingGeneration == expectedGeneration
    }
}

package final class FolderClosePresentationRetry {
    private let enqueue: @MainActor (TimeInterval, DispatchWorkItem) -> Void
    private var pending: DispatchWorkItem?

    @MainActor
    package var isScheduled: Bool { pending != nil }

    package init(enqueue: @escaping @MainActor (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }) {
        self.enqueue = enqueue
    }

    deinit {
        pending?.cancel()
    }

    @MainActor
    package func cancel() {
        pending?.cancel()
        pending = nil
    }

    @MainActor
    package func startIfNeeded(while shouldRetry: @escaping () -> Bool, redraw: @escaping () -> Void) {
        guard pending == nil else { return }
        schedule(attempt: 0, shouldRetry: shouldRetry, redraw: redraw)
    }

    @MainActor
    private func schedule(attempt: Int, shouldRetry: @escaping () -> Bool, redraw: @escaping () -> Void) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, let current = self.pending else { return }
            guard shouldRetry() else {
                self.pending = nil
                return
            }
            redraw()
            // A redraw can settle this close or start another one.
            guard self.pending === current else { return }
            self.pending = nil
            if shouldRetry() {
                let nextAttempt = min(attempt + 1, FolderTransitionSettlePolicy.initialPresentationRetryCount)
                self.schedule(attempt: nextAttempt, shouldRetry: shouldRetry, redraw: redraw)
            }
        }
        pending = item
        enqueue(FolderTransitionSettlePolicy.presentationRetryInterval(attempt: attempt), item)
    }
}
