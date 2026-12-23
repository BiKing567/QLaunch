import CoreGraphics
import Foundation

public enum DockEdge: String, Equatable, Sendable {
    case bottom
    case left
    case right
}

public enum DockDropEdgeDetector {
    public static func resolveEdge(
        orientationPreference: String?,
        screenSafeInsets: LaunchpadSafeInsets
    ) -> DockEdge {
        if screenSafeInsets.left > 0
            && screenSafeInsets.left >= screenSafeInsets.right
            && screenSafeInsets.left >= screenSafeInsets.bottom {
            return .left
        }
        if screenSafeInsets.right > 0
            && screenSafeInsets.right >= screenSafeInsets.bottom {
            return .right
        }
        if screenSafeInsets.bottom > 0 {
            return .bottom
        }
        switch (orientationPreference ?? "").lowercased() {
        case "left":
            return .left
        case "right":
            return .right
        default:
            return .bottom
        }
    }

    public static func triggerDepth(
        for edge: DockEdge,
        screenSafeInsets: LaunchpadSafeInsets,
        preserveSideEdgePaging: Bool = false
    ) -> CGFloat {
        let edgeInset: CGFloat
        switch edge {
        case .bottom:
            edgeInset = screenSafeInsets.bottom
            if edgeInset > 0 {
                return max(edgeInset + 8, 48)
            }
            return 32
        case .left:
            edgeInset = screenSafeInsets.left
        case .right:
            edgeInset = screenSafeInsets.right
        }
        if preserveSideEdgePaging,
           (edge == .left || edge == .right),
           edgeInset > 0 {
            // Keep the persistent side Dock trigger tight against the physical
            // screen edge so the 24–48pt outer strip stays available for
            // 48pt edge-paging.
            return min(max(edgeInset * 0.35, 20), 24)
        }
        // Left/right Dock shares the screen edge with 48pt horizontal
        // edge-paging. Keep the Dock zone tight so the outer paging strip
        // still receives drags.
        if edgeInset > 0 {
            return max(edgeInset, 24)
        }
        return 20
    }

    /// Depth directly against the physical screen edge where Dock intent is
    /// unambiguous even after a lateral drag.
    public static func deepEdgeDepth(
        for edge: DockEdge,
        screenSafeInsets: LaunchpadSafeInsets
    ) -> CGFloat {
        switch edge {
        case .bottom:
            return 18
        case .left, .right:
            return min(14, triggerDepth(for: edge, screenSafeInsets: screenSafeInsets))
        }
    }

    public static func isPointInDockTriggerZone(
        _ appKitPoint: CGPoint,
        in bounds: CGRect,
        edge: DockEdge,
        screenSafeInsets: LaunchpadSafeInsets,
        preserveSideEdgePaging: Bool = false
    ) -> Bool {
        guard bounds.width > 0,
              bounds.height > 0,
              bounds.contains(appKitPoint) else { return false }
        let depth = triggerDepth(
            for: edge,
            screenSafeInsets: screenSafeInsets,
            preserveSideEdgePaging: preserveSideEdgePaging
        )
        switch edge {
        case .bottom:
            return appKitPoint.y <= bounds.minY + depth
        case .left:
            return appKitPoint.x <= bounds.minX + depth
        case .right:
            return appKitPoint.x >= bounds.maxX - depth
        }
    }

    public static func shouldBeginEditableDockDrag(
        appKitPoint: CGPoint,
        recentDeltaAppKit: CGVector,
        in bounds: CGRect,
        edge: DockEdge,
        screenSafeInsets: LaunchpadSafeInsets,
        preserveSideEdgePaging: Bool = false
    ) -> Bool {
        guard isPointInDockTriggerZone(
            appKitPoint,
            in: bounds,
            edge: edge,
            screenSafeInsets: screenSafeInsets,
            preserveSideEdgePaging: preserveSideEdgePaging
        ) else {
            return false
        }
        let distanceToEdge: CGFloat
        switch edge {
        case .bottom:
            distanceToEdge = appKitPoint.y - bounds.minY
        case .left:
            distanceToEdge = appKitPoint.x - bounds.minX
        case .right:
            distanceToEdge = bounds.maxX - appKitPoint.x
        }
        if distanceToEdge <= deepEdgeDepth(for: edge, screenSafeInsets: screenSafeInsets) {
            switch edge {
            case .bottom:
                return recentDeltaAppKit.dy <= 2
            case .left:
                return recentDeltaAppKit.dx <= 2
            case .right:
                return recentDeltaAppKit.dx >= -2
            }
        }
        return isDragMovingTowardDock(deltaAppKit: recentDeltaAppKit, edge: edge)
    }

    public static func isDragMovingTowardDock(deltaAppKit: CGVector, edge: DockEdge) -> Bool {
        switch edge {
        case .bottom:
            return deltaAppKit.dy < 0 && abs(deltaAppKit.dy) > abs(deltaAppKit.dx) * 0.75
        case .left:
            return deltaAppKit.dx < 0 && abs(deltaAppKit.dx) > abs(deltaAppKit.dy) * 0.75
        case .right:
            return deltaAppKit.dx > 0 && abs(deltaAppKit.dx) > abs(deltaAppKit.dy) * 0.75
        }
    }

    /// Distance from the Dock trigger edge over which the dragged icon smoothly
    /// shrinks toward the Dock preview size. On compact screens the ramp is
    /// clamped to the available clearance so it never encroaches above the
    /// bottom-row icons; large screens get the full generous band.
    public static func approachRampSpan(
        for edge: DockEdge,
        launchIconSize: CGFloat,
        availableClearance: CGFloat? = nil
    ) -> CGFloat {
        let preferred: CGFloat
        switch edge {
        case .bottom:
            preferred = min(max(launchIconSize * 1.15, 100), 160)
        case .left, .right:
            preferred = min(max(launchIconSize * 0.75, 64), 100)
        }
        if let availableClearance,
           availableClearance.isFinite,
           availableClearance > 0 {
            return min(preferred, max(availableClearance, 48))
        }
        return preferred
    }

    /// Continuous proximity ramp for the drag shrink toward the Dock. Smoothstep
    /// reaches exactly 1.0 at the trigger depth and 0.0 at the outer edge of the
    /// ramp (`triggerDepth + rampSpan`).
    public static func dockApproachProgress(
        appKitPoint: CGPoint,
        in bounds: CGRect,
        edge: DockEdge,
        screenSafeInsets: LaunchpadSafeInsets,
        preserveSideEdgePaging: Bool = false,
        rampSpan: CGFloat
    ) -> CGFloat {
        guard bounds.width > 0,
              bounds.height > 0,
              rampSpan > 0,
              bounds.contains(appKitPoint) else { return 0 }
        let depth = triggerDepth(
            for: edge,
            screenSafeInsets: screenSafeInsets,
            preserveSideEdgePaging: preserveSideEdgePaging
        )
        let distanceToEdge: CGFloat
        switch edge {
        case .bottom:
            distanceToEdge = appKitPoint.y - bounds.minY
        case .left:
            distanceToEdge = appKitPoint.x - bounds.minX
        case .right:
            distanceToEdge = bounds.maxX - appKitPoint.x
        }
        let raw = min(max((depth + rampSpan - distanceToEdge) / rampSpan, 0), 1)
        return raw * raw * (3 - 2 * raw)
    }

    /// Size in points for the drag preview shown while dragging an app over the
    /// system Dock. Matches the Dock's tile size when available (or estimates it
    /// from the active edge inset), never grows larger than a sensible fraction
    /// of the Launchpad icon, and stays within a practical 32...64pt range.
    public static func dockDragPreviewSize(
        launchIconSize: CGFloat,
        dockTileSizePreference: CGFloat?,
        screenSafeInsets: LaunchpadSafeInsets,
        edge: DockEdge
    ) -> CGFloat {
        guard launchIconSize > 24 else {
            return max(launchIconSize, 1)
        }
        let baseDockSize: CGFloat
        if let preference = dockTileSizePreference,
           preference.isFinite,
           preference > 0 {
            baseDockSize = preference
        } else {
            let edgeInset: CGFloat
            switch edge {
            case .bottom:
                edgeInset = screenSafeInsets.bottom
            case .left:
                edgeInset = screenSafeInsets.left
            case .right:
                edgeInset = screenSafeInsets.right
            }
            baseDockSize = edgeInset > 24 ? edgeInset - 12 : 48
        }
        let clampedDockSize = min(max(baseDockSize, 32), 64)
        let launchIconCap = max(24, launchIconSize * 0.72)
        return min(clampedDockSize, launchIconCap)
    }

    /// Resolve Preboot/Cryptex front-door vs. backing app bundle paths so Dock
    /// drops always target the stable Finder-visible `.app` location.
    public static func stableDockDropURL(
        for appURL: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        resolveSymlink: (String) -> String = {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        }
    ) -> URL {
        let standardizedPath = URL(fileURLWithPath: appURL.path).standardizedFileURL.path
        let cryptexPrefixes = [
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications/",
            "/System/Cryptexes/App/System/Applications/"
        ]
        guard cryptexPrefixes.contains(where: { standardizedPath.hasPrefix($0) }) else {
            return appURL
        }
        let resolvedTarget = resolveSymlink(standardizedPath)
        let lastComponent = URL(fileURLWithPath: standardizedPath).lastPathComponent
        let candidates = [
            "/Applications/\(lastComponent)",
            "/System/Applications/\(lastComponent)"
        ]
        for candidate in candidates {
            if fileExists(candidate) {
                let resolvedCandidate = resolveSymlink(candidate)
                if resolvedCandidate == resolvedTarget || resolvedCandidate == standardizedPath {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return appURL
    }
}
