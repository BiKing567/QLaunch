/// Snap math for paging gestures. Mouse-drag on empty space uses a lower
/// commit / flick threshold than trackpad scrolling.
public enum LaunchpadPageSnap {
    public enum PageScrollAxis: Equatable, Sendable {
        case undecided
        case horizontal
        case vertical
    }

    /// Trackpad: ~0.85 pages/sec commits the next page.
    public static let trackpadFlickThreshold = 0.85
    /// Trackpad: halfway to the next page.
    public static let trackpadCommitThreshold = 0.5
    /// Mouse empty-area pan: a short swipe is enough.
    public static let mouseFlickThreshold = 0.35
    /// Mouse empty-area pan: about 1/6 of a page instead of half.
    public static let mouseCommitThreshold = 0.16

    public static func resolveScrollAxis(
        current: PageScrollAxis,
        accumX: Double,
        accumY: Double,
        lockPoints: Double = 8,
        ended: Bool = false
    ) -> PageScrollAxis {
        guard current == .undecided else { return current }
        let absX = abs(accumX)
        let absY = abs(accumY)
        let dominant = max(absX, absY)
        guard dominant >= lockPoints else { return .undecided }
        if absX >= absY * 1.2 {
            return .horizontal
        }
        if absY >= absX * 1.2 {
            return .vertical
        }
        if dominant >= lockPoints * 2 || ended {
            return absX >= absY ? .horizontal : .vertical
        }
        return .undecided
    }

    public static func mouseWheelPageDelta(deltaX: Double, deltaY: Double) -> Double? {
        let primary = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
        guard abs(primary) > 0.01 else { return nil }
        return primary < 0 ? 1 : -1
    }

    public static func discreteTargetPage(
        currentPage: Double,
        pageDelta: Double,
        pageCount: Int,
        loopPages: Bool
    ) -> Double {
        guard pageCount > 1 else { return 0 }
        let maxPage = Double(pageCount - 1)
        let step = pageDelta > 0 ? 1.0 : -1.0
        let next = currentPage.rounded() + step
        if loopPages {
            if next > maxPage {
                return 0
            } else if next < 0 {
                return maxPage
            }
            return next
        } else {
            return min(max(next, 0), maxPage)
        }
    }

    public static func isDiscreteWheel(
        isPrecise: Bool,
        phaseIsEmpty: Bool,
        momentumPhaseIsEmpty: Bool
    ) -> Bool {
        !isPrecise || (phaseIsEmpty && momentumPhaseIsEmpty)
    }

    public static func acceptsDiscreteWheel(
        now: Double,
        lastAcceptedAt: Double,
        cooldown: Double
    ) -> Bool {
        guard lastAcceptedAt.isFinite else { return true }
        return now - lastAcceptedAt >= cooldown
    }

    public static func wrappedLoopPage(
        origin: Double,
        delta: Double,
        velocity: Double,
        pageCount: Int,
        loopPages: Bool,
        flickThreshold: Double,
        commitThreshold: Double
    ) -> Double? {
        guard loopPages && pageCount > 1 else { return nil }
        let maxPage = Double(max(pageCount - 1, 0))
        let baseOrigin = origin.rounded()
        let flickedForward = velocity > flickThreshold && delta >= -0.02
        let flickedBack = velocity < -flickThreshold && delta <= 0.02
        if baseOrigin >= maxPage && (delta > commitThreshold || flickedForward) {
            return 0
        }
        if baseOrigin <= 0 && (delta < -commitThreshold || flickedBack) {
            return maxPage
        }
        return nil
    }

    public static func settledPage(
        offset: Double,
        origin: Double,
        velocity: Double,
        pageCount: Int,
        flickThreshold: Double,
        commitThreshold: Double
    ) -> Double {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        let baseOrigin = origin.rounded()
        let delta = offset - baseOrigin
        let flickedForward = velocity > flickThreshold && delta >= -0.02
        let flickedBack = velocity < -flickThreshold && delta <= 0.02
        let cancelledForward = velocity < -flickThreshold && delta < 1.0
        let cancelledBack = velocity > flickThreshold && delta > -1.0

        let page: Double
        if (delta > commitThreshold && !cancelledForward) || flickedForward {
            page = baseOrigin + max(1, delta.rounded())
        } else if (delta < -commitThreshold && !cancelledBack) || flickedBack {
            page = baseOrigin - max(1, (-delta).rounded())
        } else {
            page = baseOrigin
        }
        return min(max(page, minPage), maxPage)
    }

    public static func settledPage(
        offset: Double,
        origin: Double,
        accumulatedDelta: Double,
        velocity: Double,
        pageCount: Int,
        loopPages: Bool,
        flickThreshold: Double,
        commitThreshold: Double
    ) -> Double {
        if let wrapped = wrappedLoopPage(
            origin: origin,
            delta: accumulatedDelta,
            velocity: velocity,
            pageCount: pageCount,
            loopPages: loopPages,
            flickThreshold: flickThreshold,
            commitThreshold: commitThreshold
        ) {
            return wrapped
        }

        return settledPage(
            offset: offset,
            origin: origin,
            velocity: velocity,
            pageCount: pageCount,
            flickThreshold: flickThreshold,
            commitThreshold: commitThreshold
        )
    }
}
