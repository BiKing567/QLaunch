import AppKit
import QLaunchpadCore

/// Pure state-transition predicates for the external Dock drag handoff so they
/// can be unit tested without a live Metal view or window.
enum DockDragStateRules {
    static func blocksCanvasEdgePan(isExternalDockDragActive: Bool) -> Bool {
        isExternalDockDragActive
    }

    static func shouldCancelActiveDrag(
        didDrag: Bool,
        draggedAppID: String?,
        isDragSessionActive: Bool,
        isExternalDockDragActive: Bool
    ) -> Bool {
        didDrag || draggedAppID != nil || isDragSessionActive || isExternalDockDragActive
    }

    static func shouldClearExternalStateForHidden(isExternalDockDragActive: Bool) -> Bool {
        isExternalDockDragActive
    }

    static func shouldNotifyDelegateOnSessionEnd(wasExternalDockDragActive: Bool) -> Bool {
        wasExternalDockDragActive
    }

    static func shouldAnimateReturnToGrid(
        wasExternalDockDragActive: Bool,
        didAcceptDrop: Bool
    ) -> Bool {
        wasExternalDockDragActive && !didAcceptDrop
    }

    static func releaseScale(previewSize: CGFloat, gridIconSize: CGFloat) -> CGFloat {
        guard previewSize > 0, gridIconSize > 0 else { return 1.0 }
        return min(max(previewSize / gridIconSize, 0.2), 1.0)
    }

    static func shouldRestoreFocusAfterExternalDockDrag(
        isExternalDockDragActive: Bool,
        panelVisible: Bool,
        presentation: LaunchpadPresentation,
        didAcceptDrop: Bool,
        frontmostProcessIdentifier: Int32?,
        frontmostBundleIdentifier: String?,
        ownProcessIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        guard !isExternalDockDragActive,
              panelVisible,
              presentation == .visible else {
            return false
        }
        guard didAcceptDrop else { return true }
        if frontmostProcessIdentifier == nil { return true }
        return frontmostProcessIdentifier == ownProcessIdentifier
            || frontmostBundleIdentifier == "com.apple.dock"
    }
}

extension LaunchpadMetalView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .link]
        case .withinApplication:
            return []
        @unknown default:
            return []
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let wasActive = isExternalDockDragActive
        let appID = externalDockDragAppID
        let previewSize = externalDockDragPreviewSize
        let didAcceptDrop = !operation.isEmpty
        clearExternalDockDragState(notifyDelegate: false)
        if DockDragStateRules.shouldNotifyDelegateOnSessionEnd(
            wasExternalDockDragActive: wasActive
        ) {
            onExternalDockDragChanged?(false, didAcceptDrop)
        }
        if DockDragStateRules.shouldAnimateReturnToGrid(
            wasExternalDockDragActive: wasActive,
            didAcceptDrop: didAcceptDrop
        ), let appID {
            let metalPoint: CGPoint
            if let window {
                let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
                let viewPoint = convert(windowPoint, from: nil)
                metalPoint = CGPoint(
                    x: viewPoint.x,
                    y: bounds.height - viewPoint.y
                )
            } else {
                metalPoint = CGPoint(
                    x: screenPoint.x + previewSize * 0.5,
                    y: screenPoint.y + previewSize * 0.5
                )
            }
            let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            let gridIconSize = max(interactionIconPointSize(metrics: metrics), 1)
            beginDragReleaseAnimation(
                itemID: appID,
                from: metalPoint,
                fromScale: DockDragStateRules.releaseScale(
                    previewSize: previewSize,
                    gridIconSize: gridIconSize
                ),
                fadeLabel: true
            )
        }
        needsDisplay = true
        startDisplayLink()
    }

    func clearExternalDockDragState(notifyDelegate: Bool) {
        isExternalDockDragActive = false
        externalDockDragAppID = nil
        externalDockDragPreviewSize = 0
        isDockOnlyDrag = false
        dockDragFallbackAppID = nil
        isMouseDown = false
        lastDockDragCheckPoint = nil
        dockApproachContext = nil
        canvasEdgePointer = nil
        canvasEdgePanVelocity = .zero
        if notifyDelegate {
            onExternalDockDragChanged?(false, false)
        }
    }

    func systemDockTileSizePreference() -> CGFloat? {
        guard let rawValue = CFPreferencesCopyAppValue(
            "tilesize" as CFString,
            "com.apple.dock" as CFString
        ) else {
            return nil
        }
        if let number = rawValue as? NSNumber {
            return CGFloat(number.doubleValue)
        }
        if let doubleValue = rawValue as? Double {
            return CGFloat(doubleValue)
        }
        if let intValue = rawValue as? Int {
            return CGFloat(intValue)
        }
        return nil
    }

    func currentSystemDockEdgeAndInsets(
        for appKitPoint: CGPoint = .zero
    ) -> (edge: DockEdge, safeInsets: LaunchpadSafeInsets) {
        let pointerScreen: NSScreen?
        if let window {
            let windowPoint = convert(appKitPoint, to: nil)
            let screenPoint = window.convertPoint(toScreen: windowPoint)
            pointerScreen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) })
                ?? window.screen
                ?? NSScreen.main
        } else {
            pointerScreen = NSScreen.main
        }
        let screenInsets = LaunchpadSafeInsets.current(for: pointerScreen)
        let orientation = CFPreferencesCopyAppValue(
            "orientation" as CFString,
            "com.apple.dock" as CFString
        ) as? String
        return (
            DockDropEdgeDetector.resolveEdge(
                orientationPreference: orientation,
                screenSafeInsets: screenInsets
            ),
            screenInsets
        )
    }

    func cachedDockApproachContext(for appKitPoint: CGPoint) -> DockApproachContext {
        if let existing = dockApproachContext {
            return existing
        }
        let (edge, screenInsets) = currentSystemDockEdgeAndInsets(for: appKitPoint)
        let context = DockApproachContext(
            edge: edge,
            screenSafeInsets: screenInsets,
            tileSizePreference: systemDockTileSizePreference()
        )
        dockApproachContext = context
        return context
    }

    func dockApproachVisualState(
        metrics: GridMetrics,
        respectGroupingLock: Bool = true
    ) -> (progress: CGFloat, scale: CGFloat, labelAlpha: Float) {
        guard didDrag,
              !isExternalDockDragActive,
              let appID = draggedAppID,
              canInitiateExternalDockDrag(for: appID) != nil,
              (!respectGroupingLock || (dragHoverTargetID == nil && groupingCandidateID == nil)) else {
            return (0, 1, 1)
        }
        let appKitPoint = CGPoint(x: dragPoint.x, y: bounds.height - dragPoint.y)
        let context = cachedDockApproachContext(for: appKitPoint)
        let preserveSideEdgePaging = !isDockOnlyDrag
            && !GridLayoutPreset.current.isInfiniteCanvas
            && store.pageCount > 1
        let gridIconSize = max(interactionIconPointSize(metrics: metrics), 1)
        var availableClearance: CGFloat?
        if context.edge == .bottom,
           store.openedFolderID == nil,
           !GridLayoutPreset.current.isInfiniteCanvas {
            let gridBottomAppKitY = bounds.height - (metrics.gridTop + metrics.gridHeight)
            let depth = DockDropEdgeDetector.triggerDepth(
                for: context.edge,
                screenSafeInsets: context.screenSafeInsets,
                preserveSideEdgePaging: preserveSideEdgePaging
            )
            availableClearance = max(
                48,
                gridBottomAppKitY - depth + metrics.cellHeight * 0.2
            )
        }
        let rampSpan = DockDropEdgeDetector.approachRampSpan(
            for: context.edge,
            launchIconSize: gridIconSize,
            availableClearance: availableClearance
        )
        let progress = DockDropEdgeDetector.dockApproachProgress(
            appKitPoint: appKitPoint,
            in: bounds,
            edge: context.edge,
            screenSafeInsets: context.screenSafeInsets,
            preserveSideEdgePaging: preserveSideEdgePaging,
            rampSpan: rampSpan
        )
        let previewSize = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: gridIconSize,
            dockTileSizePreference: context.tileSizePreference,
            screenSafeInsets: context.screenSafeInsets,
            edge: context.edge
        )
        let dockScale = DockDragStateRules.releaseScale(
            previewSize: previewSize,
            gridIconSize: gridIconSize
        )
        let scale = 1 - (1 - dockScale) * progress
        let labelAlpha = Float(max(0, 1 - progress * 2.2))
        return (progress, scale, labelAlpha)
    }

    func canInitiateExternalDockDrag(for appID: String) -> AppInfo? {
        guard !isExternalDockDragActive,
              store.openedFolderID == nil,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              marqueeStart == nil,
              !pageIndicatorClick,
              !isPanningPage,
              !isSpacePanning else {
            return nil
        }
        guard !(selectedItemIDs.count > 1 && selectedItemIDs.contains(appID)) else {
            return nil
        }
        // Strictly apps only: a folder or anything else with this ID is rejected.
        if displayedItems.contains(where: { item in
            if case .folder(let folder) = item { return folder.id == appID }
            return false
        }) {
            return nil
        }
        let app = displayedItems.compactMap { item -> AppInfo? in
            guard case .app(let app) = item, app.id == appID else { return nil }
            return app
        }.first ?? store.app(withID: appID)
        guard let app,
              FileManager.default.fileExists(atPath: app.url.path) else {
            return nil
        }
        return app
    }

    func tryBeginExternalDockDragIfNeeded(
        at appKitPoint: CGPoint,
        recentDelta: CGVector,
        requireEditableGate: Bool,
        event: NSEvent
    ) -> Bool {
        guard didDrag,
              let appID = draggedAppID,
              let app = canInitiateExternalDockDrag(for: appID) else {
            return false
        }
        let (edge, screenInsets) = currentSystemDockEdgeAndInsets(for: appKitPoint)
        let preserveSideEdgePaging = requireEditableGate
            && !GridLayoutPreset.current.isInfiniteCanvas
            && store.pageCount > 1
        let inTriggerZone: Bool
        if requireEditableGate {
            inTriggerZone = DockDropEdgeDetector.shouldBeginEditableDockDrag(
                appKitPoint: appKitPoint,
                recentDeltaAppKit: recentDelta,
                in: bounds,
                edge: edge,
                screenSafeInsets: screenInsets,
                preserveSideEdgePaging: preserveSideEdgePaging
            )
        } else {
            inTriggerZone = DockDropEdgeDetector.isPointInDockTriggerZone(
                appKitPoint,
                in: bounds,
                edge: edge,
                screenSafeInsets: screenInsets
            )
        }
        guard inTriggerZone else {
            return false
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let iconSize = max(interactionIconPointSize(metrics: metrics), 1)
        let previewSize = DockDropEdgeDetector.dockDragPreviewSize(
            launchIconSize: iconSize,
            dockTileSizePreference: systemDockTileSizePreference(),
            screenSafeInsets: screenInsets,
            edge: edge
        )
        let draggingFrame = NSRect(
            x: appKitPoint.x - previewSize * 0.5,
            y: appKitPoint.y - previewSize * 0.5,
            width: previewSize,
            height: previewSize
        )

        let sourceImage = AppIconSource.shared.image(
            for: app,
            size: max(previewSize * windowScale, 128),
            appearance: effectiveAppearance
        )
        let previewImage = (sourceImage.copy() as? NSImage) ?? sourceImage
        previewImage.size = NSSize(width: previewSize, height: previewSize)

        let item = NSDraggingItem(
            pasteboardWriter: DockDropEdgeDetector.stableDockDropURL(for: app.url) as NSURL
        )
        item.setDraggingFrame(draggingFrame, contents: previewImage)

        // Roll back any Launchpad-side reorder or folder hover preview before
        // handing the drag over to AppKit.
        resetDragInteractionState(isCancelled: true)
        applyAnimatedLayout(store.activeDisplayItems)
        if let index = displayedItems.firstIndex(where: { $0.id == app.id }) {
            let slot = slotIndex(for: app.id, in: displayedItems, fallbackIndex: index)
            reorderVisualSlots[app.id] = Double(slot)
            lastVisualSlotsSignature = nil
        }
        resetCanvasMotion()

        isExternalDockDragActive = true
        externalDockDragAppID = app.id
        externalDockDragPreviewSize = previewSize
        isMouseDown = false

        onExternalDockDragChanged?(true, false)

        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .none

        needsDisplay = true
        startDisplayLink()
        return true
    }
}
