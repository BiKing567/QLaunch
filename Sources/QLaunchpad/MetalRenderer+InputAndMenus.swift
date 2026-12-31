import AppKit
import QuartzCore
import QLaunchpadCore
import UniformTypeIdentifiers

/// Empty-area clicks dismiss the fullscreen Launchpad, but in half-screen mode
/// the panel itself is the dismissal boundary: clicks inside the panel must
/// not close it. The transparent host margin still dismisses outside the panel.
enum LaunchpadEmptyAreaClickPolicy {
    static func dismissesLaunchpad(isHalfScreen: Bool, didDrag: Bool) -> Bool {
        !isHalfScreen && !didDrag
    }
}

extension LaunchpadMetalView {
    func setDragHoverTarget(_ id: String?) {
        dragHoverTargetID = id
        if let id, dragHoverVisualTargetID != id {
            dragHoverVisualTargetID = id
            dragHoverProgress = 0
        }
        startDisplayLink()
    }

    func tickDragVisualAnimations(now: CFTimeInterval, dt: CFTimeInterval) {
        let hoverTarget: CGFloat = didDrag && dragHoverTargetID != nil ? 1 : 0
        let hoverStep = CGFloat(1 - exp(-dt * 18))
        dragHoverProgress += (hoverTarget - dragHoverProgress) * hoverStep
        if hoverTarget == 0, dragHoverProgress < 0.001 {
            dragHoverProgress = 0
            dragHoverVisualTargetID = nil
        }

        if let animation = dragReleaseAnimation,
           now - animation.startTime >= dragReleaseDuration {
            dragReleaseAnimation = nil
        }
        if let started = multiReleaseStartedAt, now - started >= dragReleaseDuration {
            multiReleaseStartedAt = nil
        }
    }

    /// Low-pass pointer velocity separates a pass-through reorder gesture from
    /// a deliberate pause over another icon. Sampling on the display link also
    /// lets speed decay naturally after the pointer stops moving.
    func updateGroupingMotion(at point: CGPoint, now: CFTimeInterval) {
        guard let previousPoint = lastGroupingMotionPoint,
              lastGroupingMotionTime > 0 else {
            lastGroupingMotionPoint = point
            lastGroupingMotionTime = now
            groupingMotionSpeed = 0
            return
        }
        let elapsed = max(now - lastGroupingMotionTime, 1.0 / 240.0)
        let instantaneous = hypot(point.x - previousPoint.x, point.y - previousPoint.y)
            / CGFloat(elapsed)
        let weight = CGFloat(1 - exp(-elapsed * 18))
        groupingMotionSpeed += (instantaneous - groupingMotionSpeed) * weight
        lastGroupingMotionPoint = point
        lastGroupingMotionTime = now
    }

    func beginDragReleaseAnimation(
        itemID: String,
        from: CGPoint? = nil,
        fromScale: CGFloat = 1.0,
        fadeLabel: Bool = false
    ) {
        if let index = displayedItems.firstIndex(where: { $0.id == itemID }) {
            let slot = slotIndex(for: itemID, in: displayedItems, fallbackIndex: index)
            reorderVisualSlots[itemID] = Double(slot)
            lastVisualSlotsSignature = nil
        }
        dragReleaseAnimation = DragReleaseAnimation(
            itemID: itemID,
            from: from ?? CGPoint(
                x: dragPoint.x - dragGrabOffset.x,
                y: dragPoint.y - dragGrabOffset.y
            ),
            startTime: CACurrentMediaTime(),
            fromScale: fromScale,
            fadeLabel: fadeLabel
        )
        startDisplayLink()
    }

    func beginDragReleaseAnimationForCurrentDrag(itemID: String) {
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let approach = dockApproachVisualState(metrics: metrics)
        if approach.progress > 0.01 {
            let center = CGPoint(
                x: dragPoint.x - dragGrabOffset.x * (1 - approach.progress),
                y: dragPoint.y - dragGrabOffset.y * (1 - approach.progress)
            )
            beginDragReleaseAnimation(
                itemID: itemID,
                from: center,
                fromScale: approach.scale,
                fadeLabel: approach.progress > 0.05
            )
        } else {
            beginDragReleaseAnimation(itemID: itemID)
        }
    }

    func commitDragSession(draggedID: String?) {
        let commitResult = store.endDragSession(committed: true)
        if let commitResult, commitResult.pagesPruned {
            let newMax = max(0, commitResult.newPageCount - 1)
            let adjustedOffset = currentPageOffset + Double(commitResult.activePageIndexDelta)
            currentPageOffset = max(0, min(Double(newMax), adjustedOffset))
            frozenPageOffset = currentPageOffset
            let cap = store.rootPageCapacity
            for page in store.activeRootPages {
                guard let shift = commitResult.pageShiftByPageID[page.id], shift != 0 else { continue }
                for itemID in page.itemIDs {
                    if let slot = reorderVisualSlots[itemID] {
                        reorderVisualSlots[itemID] = slot + Double(shift * cap)
                        lastVisualSlotsSignature = nil
                    }
                }
            }
        }
        let items = store.activeDisplayItems
        displayedItems = items
        lastDisplaySignature = AppListSignature(items: items)
        if let draggedID, let index = items.firstIndex(where: { $0.id == draggedID }) {
            let slot = slotIndex(for: draggedID, in: items, fallbackIndex: index)
            reorderVisualSlots[draggedID] = Double(slot)
            lastVisualSlotsSignature = nil
        }
        for id in selectedItemIDs {
            if let index = items.firstIndex(where: { $0.id == id }) {
                let slot = slotIndex(for: id, in: items, fallbackIndex: index)
                reorderVisualSlots[id] = Double(slot)
                lastVisualSlotsSignature = nil
            }
        }
    }

    func presentAutoLayoutReorderHintIfNeeded() {
        guard let message = store.noteBlockedAutoLayoutReorder() else { return }
        presentAlert(title: message)
    }

    func beginEmptyAreaPagePan(from point: CGPoint) {
        isPanningPage = true
        panStartPoint = point
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
            canvasZoomVelocity = 0
            canvasPanVelocity = .zero
            canvasPanStart = canvasPan
            canvasPanSampleTime = CACurrentMediaTime()
            canvasRippleActiveUntil = 0
            canvasTransformHistory = [CanvasTransformSample(
                time: canvasPanSampleTime,
                scale: canvasScale,
                pan: canvasPan
            )]
        } else {
            store.beginPagePan()
        }
        startDisplayLink()
        needsDisplay = true
    }

    /// AppKit can coalesce mouse-drag events. Read the current screen pointer
    /// on every display-link tick so the page never waits for the next
    /// delivered event before moving.
    func syncPagePanToMouse() {
        guard isPanningPage, let window else { return }
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        applyPagePan(at: convert(windowPoint, from: nil))
    }

    func applyPagePan(at point: CGPoint) {
        if hypot(point.x - dragStart.x, point.y - dragStart.y) > 6 { didDrag = true }
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
            let proposed = CGPoint(
                x: canvasPanStart.x + point.x - panStartPoint.x,
                y: canvasPanStart.y + panStartPoint.y - point.y
            )
            let oldPan = canvasPan
            let newPan = metrics.clampedPan(proposed, scale: canvasScale)
            let now = CACurrentMediaTime()
            let elapsed = now - canvasPanSampleTime
            canvasPan = newPan
            if elapsed >= 1.0 / 240.0 {
                let inverseElapsed = CGFloat(1 / elapsed)
                let instant = CGPoint(
                    x: (newPan.x - oldPan.x) * inverseElapsed,
                    y: (newPan.y - oldPan.y) * inverseElapsed
                )
                canvasPanVelocity = CGPoint(
                    x: canvasPanVelocity.x * 0.3 + instant.x * 0.7,
                    y: canvasPanVelocity.y * 0.3 + instant.y * 0.7
                )
                let speed = hypot(canvasPanVelocity.x, canvasPanVelocity.y)
                if speed > 4_000 {
                    let scale = 4_000 / speed
                    canvasPanVelocity.x *= scale
                    canvasPanVelocity.y *= scale
                }
                canvasPanSampleTime = now
            }
            startDisplayLink()
            needsDisplay = true
            return
        }
        let translationPages: Double
        if store.usesVerticalGrid {
            let grid = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            translationPages = Double((point.y - panStartPoint.y) / max(1, grid.gridHeight))
        } else {
            translationPages = Double(panStartPoint.x - point.x) / Double(max(bounds.width, 1))
        }
        store.updatePagePan(translationPages: translationPages)
        startDisplayLink()
        needsDisplay = true
    }

    /// AppKit can coalesce mouse-drag events. Read the current screen pointer
    /// on every display-link tick so the dragged sprite never waits for the
    /// next delivered event before moving.
    func syncDragPointToMouse() -> CGPoint? {
        guard didDrag, draggedAppID != nil, let window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = convert(windowPoint, from: nil)
        dragPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = dragPoint
        canvasEdgePanArmed = true
        updateEdgePageDirection(for: point)
        return point
    }

    func updateEdgePageDirection(for point: CGPoint) {
        guard !GridLayoutPreset.current.isInfiniteCanvas || store.openedFolderID != nil else {
            edgePageDirection = 0
            return
        }
        guard didDrag, draggedAppID != nil, !isPanningPage else {
            edgePageDirection = 0
            return
        }
        if groupingCandidateID != nil || dragHoverTargetID != nil {
            edgePageDirection = 0
            return
        }

        let safeLeft: CGFloat
        let safeRightThreshold: CGFloat
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            safeLeft = cardMetrics.cardRect.minX + 32
            safeRightThreshold = cardMetrics.cardRect.maxX - 32
        } else {
            let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            safeLeft = max(16, min(metrics.gridLeft - 10, 48))
            let safeRight = max(16, min(bounds.width - (metrics.gridLeft + metrics.gridWidth) - 10, 48))
            safeRightThreshold = bounds.width - safeRight
        }

        let direction: Int
        if store.usesVerticalGrid {
            direction = point.y > bounds.height - 86 ? -1 : (point.y < 42 ? 1 : 0)
        } else if point.x <= safeLeft {
            direction = -1
        } else if point.x >= safeRightThreshold {
            direction = 1
        } else {
            direction = 0
        }

        if direction != edgePageDirection {
            edgePageDirection = direction
            lastEdgePageTurnTime = CACurrentMediaTime()
        }
        // Keep the render loop alive for pointer-following even when the
        // pointer is not currently inside an edge paging zone.
        startDisplayLink()
    }

    func tickEdgePageTurn(now: CFTimeInterval) {
        if store.usesVerticalGrid {
            guard edgePageDirection != 0, didDrag, draggedAppID != nil, !isPanningPage,
                  !isFolderTransitionActive, contentTransitionPhase == .idle else { return }
            let elapsed = now - lastEdgePageTurnTime
            guard elapsed >= 1.0 / 120 else { return }
            lastEdgePageTurnTime = now
            store.scrollVertically(by: Double(edgePageDirection) * min(0.05, elapsed) * 0.85)
            return
        }
        guard !GridLayoutPreset.current.isInfiniteCanvas || store.openedFolderID != nil,
              edgePageDirection != 0,
              didDrag,
              draggedAppID != nil,
              !isPanningPage,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              now - lastEdgePageTurnTime >= edgePageTurnDelay else {
            return
        }

        var destination = store.currentPage + edgePageDirection
        if destination < 0 || destination >= store.pageCount {
            if store.isCustomPagingActive && edgePageDirection > 0 && destination == store.pageCount {
                if !hasCreatedTentativePageDuringDrag {
                    hasCreatedTentativePageDuringDrag = true
                    store.appendTentativePage()
                    store.goToPage(destination)
                    lastEdgePageTurnTime = now
                    edgePageDirection = 0
                    return
                } else {
                    edgePageDirection = 0
                    return
                }
            } else if store.isCustomPagingActive && edgePageDirection < 0 {
                edgePageDirection = 0
                return
            } else if store.loopPages && store.pageCount > 1 && !store.isCustomPagingActive {
                destination = destination < 0 ? store.pageCount - 1 : 0
                // Prevent runaway continuous looping while the pointer stays at the screen edge.
                edgePageDirection = 0
            } else {
                // Do not repeatedly try to page past the catalog ends while the
                // pointer remains against the edge.
                edgePageDirection = 0
                return
            }
        }

        store.goToPage(destination)
        lastEdgePageTurnTime = now
    }

    func canGroup(sourceID: String, targetID: String) -> Bool {
        guard sourceID != targetID,
              let source = displayedItems.first(where: { $0.id == sourceID }),
              let target = displayedItems.first(where: { $0.id == targetID }) else {
            return false
        }
        switch (source, target) {
        case (.app, .app), (.app, .folder):
            return true
        default:
            return false
        }
    }

    func updateReorderDestination(at point: CGPoint) {
        guard let source = dragSource,
              didDrag,
              let draggedAppID,
              store.allowsUserLayoutEditing,
              store.openedFolderID == nil,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive else {
            return
        }

        let approachMetrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let suppressGroupingForDockApproach =
            dockApproachVisualState(
                metrics: approachMetrics,
                respectGroupingLock: false
            ).progress > 0.35

        if selectedItemIDs.count > 1, selectedItemIDs.contains(draggedAppID) {
            if store.isCustomPagingActive {
                let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                let draggedCenter = CGPoint(
                    x: dragPoint.x - dragGrabOffset.x,
                    y: dragPoint.y - dragGrabOffset.y
                )
                guard let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) else { return }
                guard slot.page >= 0 && slot.page < store.pageCount else { return }
                let slotKey = "\(slot.page):\(slot.localIndex)"
                guard slotKey != multiReorderTargetID else { return }
                store.previewMoveItems(Array(selectedItemIDs), toPage: slot.page, targetSlot: slot.localIndex)
                applyAnimatedLayout(store.activeDisplayItems)
                dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
                multiReorderTargetID = slotKey
                startDisplayLink()
                return
            }
            guard let destination = layoutItemIndex(at: point, hitRadiusScale: 1.05),
                  displayedItems.indices.contains(destination),
                  !selectedItemIDs.contains(displayedItems[destination].id) else { return }
            let targetID = displayedItems[destination].id
            guard targetID != multiReorderTargetID else { return }
            let insertion = destination + (destination > source ? 1 : 0)
            store.moveItems(selectedItemIDs, to: insertion, folderID: nil)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            multiReorderTargetID = targetID
            startDisplayLink()
            return
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let draggedCenter = CGPoint(
            x: dragPoint.x - dragGrabOffset.x,
            y: dragPoint.y - dragGrabOffset.y
        )
        let now = CACurrentMediaTime()
        updateGroupingMotion(at: draggedCenter, now: now)

        let iconPointSize = interactionIconPointSize(metrics: metrics)
        let groupingAcquireRadius: CGFloat
        let groupingReleaseRadius: CGFloat
        if GridLayoutPreset.current.isInfiniteCanvas {
            groupingAcquireRadius = iconPointSize * groupingAcquireRadiusScale
            groupingReleaseRadius = iconPointSize * groupingReleaseRadiusScale
        } else {
            let minCellDimension = min(metrics.cellWidth, metrics.cellHeight)
            groupingAcquireRadius = min(iconPointSize * groupingAcquireRadiusScale, minCellDimension * 0.48)
            groupingReleaseRadius = min(iconPointSize * groupingReleaseRadiusScale, minCellDimension * 0.70)
        }

        // 1. Maintain active candidate or confirmed hover target via spatial and velocity hysteresis.
        // As long as the dragged icon stays within the release radius and has not flicked away,
        // lock the candidate firmly and FREEZE reordering so the target icon NEVER dodges away.
        let activeTargetID = dragHoverTargetID ?? groupingCandidateID
        if let activeTargetID,
           canGroup(sourceID: draggedAppID, targetID: activeTargetID),
           let activeIndex = displayedItems.firstIndex(where: { $0.id == activeTargetID }) {
            let activeSlot = slotIndex(for: activeTargetID, in: displayedItems, fallbackIndex: activeIndex)
            let visualIndex = reorderVisualSlots[activeTargetID] ?? Double(activeSlot)
            let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
            let distance = hypot(draggedCenter.x - center.x, draggedCenter.y - center.y)

            if distance <= groupingReleaseRadius && groupingMotionSpeed <= groupingBreakoutSpeedThreshold {
                if groupingMotionSpeed <= groupingSettledSpeedThreshold {
                    if dragHoverTargetID == nil, now - groupingCandidateSince >= groupingDwellDuration {
                        setDragHoverTarget(activeTargetID)
                    }
                } else if dragHoverTargetID == nil {
                    // Moving within the candidate zone: reset dwell timer so continuous
                    // motion never falsely accumulates into a folder merge.
                    groupingCandidateSince = now
                }
                edgePageDirection = 0
                pendingReorderDestination = nil
                startDisplayLink()
                return
            }

            // Dragged away or flicked away with high speed.
            setDragHoverTarget(nil)
            groupingCandidateID = nil
        }

        // 2. Scan for a new grouping candidate in the center grouping zone.
        // When centered over an icon, retain the candidate in place so it stays steady
        // and never swaps slots or dodges away while the user is aiming to group.
        var nearestCandidate: (id: String, distance: CGFloat)?
        if !suppressGroupingForDockApproach {
            for (index, item) in displayedItems.enumerated() where item.id != draggedAppID {
                guard canGroup(sourceID: draggedAppID, targetID: item.id) else { continue }
                let itemSlot = slotIndex(for: item.id, in: displayedItems, fallbackIndex: index)
                let visualIndex = reorderVisualSlots[item.id] ?? Double(itemSlot)
                let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
                let distance = hypot(draggedCenter.x - center.x, draggedCenter.y - center.y)
                guard distance <= groupingAcquireRadius else { continue }
                if nearestCandidate == nil || distance < nearestCandidate!.distance {
                    nearestCandidate = (item.id, distance)
                }
            }
        }

        if let nearestCandidate {
            if groupingCandidateID != nearestCandidate.id {
                groupingCandidateID = nearestCandidate.id
                groupingCandidateSince = now
                if dragHoverVisualTargetID != nearestCandidate.id {
                    dragHoverVisualTargetID = nearestCandidate.id
                    dragHoverProgress = 0
                }
            } else if groupingMotionSpeed <= groupingSettledSpeedThreshold {
                if now - groupingCandidateSince >= groupingDwellDuration {
                    setDragHoverTarget(nearestCandidate.id)
                }
            } else if dragHoverTargetID == nil {
                groupingCandidateSince = now
            }
            edgePageDirection = 0
            pendingReorderDestination = nil
            startDisplayLink()
            return
        }

        // 3. Pointer is outside all icon grouping zones (in the gap/margin between slots).
        groupingCandidateID = nil
        setDragHoverTarget(nil)

        guard displayedItems.indices.contains(source) else { return }

        // Determine destination slot in the grid
        let destination: Int?
        if GridLayoutPreset.current.isInfiniteCanvas {
            let draggedCenterAppKit = CGPoint(
                x: draggedCenter.x,
                y: bounds.height - draggedCenter.y
            )
            destination = layoutItemIndex(at: draggedCenterAppKit, hitRadiusScale: 0.85)
        } else if store.isCustomPagingActive {
            if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset),
               slot.page >= 0 && slot.page < store.pageCount {
                destination = slot.page * store.pageCapacity + slot.localIndex
            } else {
                destination = nil
            }
        } else if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) {
            let slotIndex = slot.page * store.pageCapacity + slot.localIndex
            destination = min(displayedItems.count - 1, max(0, slotIndex))
        } else {
            destination = nil
        }

        if store.isCustomPagingActive {
            guard let destination else {
                pendingReorderDestination = nil
                return
            }
            let currentSlotIndex = store.rootGridSlotIndex(for: draggedAppID)
            if currentSlotIndex == destination {
                pendingReorderDestination = nil
                return
            }
            if groupingMotionSpeed > reorderMaxSpeedThreshold {
                pendingReorderDestination = nil
                return
            }
            if pendingReorderDestination != destination {
                pendingReorderDestination = destination
                pendingReorderSince = now
                startDisplayLink()
                return
            }
            if now - pendingReorderSince < reorderDwellDuration {
                startDisplayLink()
                return
            }
            pendingReorderDestination = nil
            if reorderVisualSlots.isEmpty {
                resetReorderVisualSlots(to: displayedItems)
            }
            let cap = store.pageCapacity
            let targetPage = destination / cap
            let targetSlot = destination % cap
            store.previewMoveItem(id: draggedAppID, toPage: targetPage, targetSlot: targetSlot)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            dragDestination = dragSource
            startDisplayLink()
            return
        }

        guard let destination, displayedItems.indices.contains(destination) else {
            pendingReorderDestination = nil
            return
        }
        if destination == source {
            pendingReorderDestination = nil
            return
        }

        // Debounce live reorder during continuous motion so intermediate icons
        // do not jitter as the cursor sweeps across columns.
        if groupingMotionSpeed > reorderMaxSpeedThreshold {
            pendingReorderDestination = nil
            return
        }

        if pendingReorderDestination != destination {
            pendingReorderDestination = destination
            pendingReorderSince = now
            startDisplayLink()
            return
        }

        if now - pendingReorderSince < reorderDwellDuration {
            startDisplayLink()
            return
        }

        pendingReorderDestination = nil
        if reorderVisualSlots.isEmpty {
            resetReorderVisualSlots(to: displayedItems)
        }
        store.moveItem(from: source, to: destination)
        applyAnimatedLayout(store.displayItems)
        dragSource = destination
        dragDestination = destination
        startDisplayLink()
    }

    var folderRemovalDropRect: CGRect {
        let usableWidth = max(bounds.width - store.safeInsets.left - store.safeInsets.right, 1)
        let centerX = store.safeInsets.left + usableWidth * 0.5
        return CGRect(
            x: centerX - 140,
            y: max(0, bounds.height - 145 - store.safeInsets.bottom),
            width: 280,
            height: 85
        )
    }

    func updateFolderDrag(at point: CGPoint) {
        guard didDrag, store.openedFolderID != nil else { return }
        let cardMetrics = FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        )
        let isRemovalTargeted = folderRemovalDropRect.contains(dragPoint) || !cardMetrics.isPointInsideCard(dragPoint)
        store.setFolderDragState(isDragging: true, removalTargeted: isRemovalTargeted)
        if !isRemovalTargeted {
            updateFolderReorderDestination(at: point)
        }
    }

    func updateFolderReorderDestination(at point: CGPoint) {
        guard let folderID = store.openedFolderID,
              let source = dragSource,
              didDrag,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive else { return }

        guard let destination = layoutItemIndex(at: point, hitRadiusScale: 0.85) else { return }
        guard displayedItems.indices.contains(destination), destination != source else { return }

        if selectedItemIDs.count > 1, selectedItemIDs.contains(draggedAppID ?? "") {
            guard !selectedItemIDs.contains(displayedItems[destination].id) else { return }
            let targetID = displayedItems[destination].id
            guard targetID != multiReorderTargetID else { return }
            let insertion = destination + (destination > source ? 1 : 0)
            store.moveItems(selectedItemIDs, to: insertion, folderID: folderID)
            applyAnimatedLayout(store.activeDisplayItems)
            dragSource = displayedItems.firstIndex(where: { $0.id == draggedAppID })
            multiReorderTargetID = targetID
            startDisplayLink()
            return
        }

        if reorderVisualSlots.isEmpty {
            resetReorderVisualSlots(to: displayedItems)
        }
        store.moveAppInsideFolder(folderID: folderID, from: source, to: destination)
        applyAnimatedLayout(store.activeDisplayItems)
        dragSource = destination
        dragDestination = destination
        startDisplayLink()
    }


    override func layout() {
        super.layout()
        // Text atlas validity already includes backing scale in its signature.
        // Bounds-only layouts must not trigger a full atlas rebuild mid-animation.
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let canvasEdgeTrackingArea {
            removeTrackingArea(canvasEdgeTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        canvasEdgeTrackingArea = area
    }

    // MARK: - Input

    func updateCanvasEdgePointer(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let pointer = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = pointer
        if !isPointerInCanvasEdgeZone(pointer) {
            canvasEdgePanArmed = true
        }
        if GridLayoutPreset.current.isInfiniteCanvas {
            startDisplayLink()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateCanvasEdgePointer(with: event)
        if GridLayoutPreset.current.isInfiniteCanvas {
            updateSpaceCursor()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if isPanningPage && (NSEvent.pressedMouseButtons & 1) == 0 {
            isPanningPage = false
            isSpacePanning = false
            isMouseDown = false
            updateSpaceCursor()
        }
        updateCanvasEdgePointer(with: event)
        if GridLayoutPreset.current.isInfiniteCanvas {
            updateSpaceCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        if !isMouseDown {
            updateSpaceCursor()
        }
        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) > 0.5 {
            startDisplayLink()
        }
    }

    var interactionPageOffset: Double {
        contentTransitionPhase == .fadingOut || isFolderTransitionActive
            ? frozenPageOffset
            : currentPageOffset
    }

    var isDragCancelledByLayout: Bool {
        dragGeneration != store.dragGeneration
    }

    var draggedItemCenter: CGPoint {
        CGPoint(x: dragPoint.x - dragGrabOffset.x, y: dragPoint.y - dragGrabOffset.y)
    }

    private func resetTransientDragTracking(includeReleaseFields: Bool) {
        draggedAppID = nil
        dragDestination = nil
        dragHoverTargetID = nil
        dragHoverVisualTargetID = nil
        groupingCandidateID = nil
        groupingCandidateSince = 0
        pendingReorderDestination = nil
        pendingReorderSince = 0
        lastGroupingMotionPoint = nil
        groupingMotionSpeed = 0
        multiDragStartedAt = nil
        multiReorderTargetID = nil
        if includeReleaseFields {
            dragGrabOffset = .zero
            edgePageDirection = 0
            dragHoverProgress = 0
            lastGroupingMotionTime = 0
            isPanningPage = false
            pageIndicatorClick = false
            pendingAutoLayoutReorderHint = false
        }
    }

    private func beginMultiDragReleaseIfNeeded(for itemID: String) {
        if selectedItemIDs.count > 1 && selectedItemIDs.contains(itemID) {
            multiReleaseCenter = draggedItemCenter
            multiReleaseStartedAt = CACurrentMediaTime()
        }
    }

    private func applyReorderPreviewIfNeeded(_ mutation: () -> Void) {
        if reorderVisualSlots.isEmpty {
            resetReorderVisualSlots(to: displayedItems)
        }
        mutation()
        applyAnimatedLayout(store.activeDisplayItems)
    }

    func resetDragInteractionState(isCancelled: Bool) {
        hasCreatedTentativePageDuringDrag = false
        if store.isDragSessionActive {
            store.endDragSession(committed: false)
        }
        dragSource = nil
        isDockOnlyDrag = false
        dockDragFallbackAppID = nil
        lastDockDragCheckPoint = nil
        dockApproachContext = nil
        edgePageDirection = 0
        resetTransientDragTracking(includeReleaseFields: !isCancelled)
        store.setFolderDragState(isDragging: false)

        if isCancelled {
            didDrag = false
            multiReleaseStartedAt = nil
        } else {
            dragPoint = .zero
            isSpacePanning = false
            needsDisplay = true
            updateSpaceCursor()
        }
    }

    private func endPagePanIfNeeded(includingActiveGesture: Bool = false) {
        if store.openedFolderID != nil
            || !GridLayoutPreset.current.isInfiniteCanvas
            || (includingActiveGesture && store.isPageGestureActive) {
            store.endPagePan()
        }
    }

    func discardCancelledDrag() {
        resetDragInteractionState(isCancelled: true)
    }

    @discardableResult
    func cancelActiveDrag() -> Bool {
        guard DockDragStateRules.shouldCancelActiveDrag(
            didDrag: didDrag,
            draggedAppID: draggedAppID,
            isDragSessionActive: store.isDragSessionActive,
            isExternalDockDragActive: isExternalDockDragActive
        ) else {
            return false
        }
        if isExternalDockDragActive {
            clearExternalDockDragState(notifyDelegate: true)
        }
        discardCancelledDrag()
        startDisplayLink()
        needsDisplay = true
        return true
    }

    func selectionRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(start.x - end.x), height: abs(start.y - end.y))
    }

    func updateMarquee(at point: CGPoint) {
        guard let start = marqueeStart else { return }
        marqueePoint = point
        let rect = selectionRect(from: start, to: point)
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let size = interactionIconPointSize(metrics: metrics)
        let hitIDs = Set(displayedItems.enumerated().compactMap { index, item -> String? in
            let itemSlot = slotIndex(for: item.id, in: displayedItems, fallbackIndex: index)
            let visualIndex = reorderVisualSlots[item.id] ?? Double(itemSlot)
            let center = interactionIconCenter(globalIndex: visualIndex, metrics: metrics)
            let iconRect = CGRect(x: center.x - size / 2, y: center.y - size / 2,
                                  width: size, height: size)
            return rect.intersects(iconRect) ? item.id : nil
        })
        // A new rectangle defines a new selection. Keep the prior selection
        // only for a modifier-click, which is resolved on mouse-up below.
        selectedItemIDs = hitIDs
        selectionOverlay.marqueeRect = rect
        refreshSelectionOverlay()
        startDisplayLink()
    }

    func refreshSelectionOverlay() {
        let validIDs = Set(displayedItems.map(\.id))
        selectedItemIDs.formIntersection(validIDs)
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let size = interactionIconPointSize(metrics: metrics)
        if didDrag, selectedItemIDs.count > 1, let started = multiDragStartedAt {
            let progress = smoothstep(min(1, CGFloat((CACurrentMediaTime() - started) / 0.18)))
            let center = CGPoint(x: draggedItemCenter.x + size * 0.39,
                                 y: draggedItemCenter.y - size * 0.39)
            selectionOverlay.badge = (center, selectedItemIDs.count, progress)
        } else {
            selectionOverlay.badge = nil
        }
    }

    func beginMarquee(at point: CGPoint) {
        multiReleaseStartedAt = nil
        dragReleaseAnimation = nil
        marqueeStart = CGPoint(x: point.x, y: bounds.height - point.y)
        marqueePoint = marqueeStart
        marqueeBaseSelection = selectedItemIDs
        dragSource = nil
        draggedAppID = nil
        selectionOverlay.marqueeRect = nil
    }

    override func mouseDown(with event: NSEvent) {
        if isFolderCloseInputBlocked {
            isMouseDownSwallowedDuringLock = true
            isMouseDown = false
            dragSource = nil
            draggedAppID = nil
            pageIndicatorClick = false
            return
        }
        isMouseDownSwallowedDuringLock = false
        if window?.isKeyWindow == false {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
        }
        if store.openedFolderID == nil, !LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(convert(event.locationInWindow, from: nil)) {
            if window?.firstResponder is NSTextView {
                window?.makeFirstResponder(self)
            }
        }
        updateCanvasEdgePointer(with: event)
        isMouseDown = true
        dragStart = convert(event.locationInWindow, from: nil)
        lastDockDragCheckPoint = nil
        dockDragFallbackAppID = nil
        dockApproachContext = nil
        dragGeneration = store.dragGeneration
        dragPoint = CGPoint(x: dragStart.x, y: bounds.height - dragStart.y)
        resetTransientDragTracking(includeReleaseFields: true)
        dragReleaseAnimation = nil
        multiReleaseStartedAt = nil
        didDrag = false
        marqueeClickItemID = nil
        panStartPoint = dragStart

        if store.openedFolderID == nil, LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(dragStart) {
            return
        }
        let activeCardMetrics: FolderCardMetrics? = store.openedFolderID != nil ? FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        ) : nil
        if !store.usesVerticalGrid, LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: store.pageCount,
            isSearching: store.isSearching
        ), LaunchpadPageIndicatorHitArea.rect(
            in: bounds,
            pageCount: store.pageCount,
            currentPage: store.currentPage,
            safeInsets: store.safeInsets,
            cardMetrics: activeCardMetrics
        ).contains(dragStart) {
            pageIndicatorClick = true
            return
        }

        if isFolderTransitionActive {
            if let transition = folderTransition {
                if transition.direction == .opening {
                    let destination = folderOpenDestinationLayout(
                        itemCount: transition.folderItems.count,
                        pageOffset: transition.folderPageOffset
                    )
                    let local = min(max(transition.progress, 0), 1)
                    let currentCardRect = folderTransitionCardGeometry(
                        for: transition,
                        destination: destination,
                        local: local
                    ).rect
                    let topPoint = CGPoint(x: dragStart.x, y: bounds.height - dragStart.y)
                    if !currentCardRect.contains(topPoint) {
                        store.exitFolder()
                        isMouseDown = false
                        return
                    }
                    if let hitItem = hitTestAnimatedItem(at: dragStart) {
                        handleQuickIconClick(item: hitItem)
                        return
                    }
                    return
                } else {
                    // While closing, ignore clicks to avoid accidental triggers
                    return
                }
            }
            return
        }

        if animatingPresentation || store.presentation == .presenting || store.presentation == .dismissing {
            return
        }
        if contentTransitionPhase != .idle {
            beginEmptyAreaPagePan(from: dragStart)
            return
        }

        if isSpacePanActive {
            isSpacePanning = true
            beginEmptyAreaPagePan(from: dragStart)
            updateSpaceCursor()
            return
        }

        if !store.isSearching,
           !event.modifierFlags.intersection([.shift, .command]).isEmpty {
            marqueeClickItemID = layoutItemIndex(at: dragStart).flatMap {
                displayedItems.indices.contains($0) ? displayedItems[$0].id : nil
            }
            beginMarquee(at: dragStart)
            return
        }

        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        if let index = layoutItemIndex(at: dragStart) {
            if displayedItems.indices.contains(index) {
                let item = displayedItems[index]
                if !selectedItemIDs.contains(item.id) {
                    selectedItemIDs.removeAll()
                    refreshSelectionOverlay()
                }
                if store.openedFolderID != nil, case .app(let app) = item {
                    store.focusApp(id: app.id)
                } else if store.openedFolderID != nil {
                    return
                } else if case .app(let app) = item {
                    store.focusApp(id: app.id)
                }
                dragSource = index
                draggedAppID = item.id
                let globalIndex = Double(slotIndex(for: item.id, in: displayedItems, fallbackIndex: index))
                let iconCenter = interactionIconCenter(globalIndex: globalIndex, metrics: metrics)
                dragGrabOffset = CGPoint(
                    x: dragPoint.x - iconCenter.x,
                    y: dragPoint.y - iconCenter.y
                )
                lastGroupingMotionPoint = iconCenter
                lastGroupingMotionTime = CACurrentMediaTime()
                if GridLayoutPreset.current.isInfiniteCanvas {
                    canvasZoomVelocity = 0
                    canvasPanVelocity = .zero
                    canvasRippleActiveUntil = 0
                }
                if store.allowsUserLayoutEditing {
                    startDisplayLink()
                }
                needsDisplay = true
                return
            }
        }

        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            if !cardMetrics.isAppKitPointInsideCard(dragStart) {
                // Clicked outside the folder card in blank space -> exit folder immediately!
                store.exitFolder()
                return
            }
            // A drag that starts in blank space inside the card remains a normal page-pan gesture
            beginEmptyAreaPagePan(from: dragStart)
            return
        }

        selectedItemIDs.removeAll()
        refreshSelectionOverlay()
        beginEmptyAreaPagePan(from: dragStart)
    }

    override func rightMouseDown(with event: NSEvent) {
        if isFolderCloseInputBlocked {
            isRightMouseDownSwallowedDuringLock = true
            rightMouseStart = nil
            isRightMarquee = false
            return
        }
        isRightMouseDownSwallowedDuringLock = false
        rightMouseStart = convert(event.locationInWindow, from: nil)
        isRightMarquee = false
        marqueeClickItemID = nil
        didDrag = false
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isRightMouseDownSwallowedDuringLock || isFolderCloseInputBlocked {
            return
        }
        guard let start = rightMouseStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !isRightMarquee {
            guard hypot(point.x - start.x, point.y - start.y) > 6,
                  !store.isSearching, contentTransitionPhase == .idle,
                  !isFolderTransitionActive else { return }
            isRightMarquee = true
            beginMarquee(at: start)
        }
        updateMarquee(at: CGPoint(x: point.x, y: bounds.height - point.y))
    }

    override func rightMouseUp(with event: NSEvent) {
        let wasSwallowed = isRightMouseDownSwallowedDuringLock
        defer {
            isRightMouseDownSwallowedDuringLock = false
            rightMouseStart = nil
            isRightMarquee = false
            marqueeStart = nil
            marqueePoint = nil
            selectionOverlay.marqueeRect = nil
        }
        if wasSwallowed || isFolderCloseInputBlocked {
            return
        }
        guard !isRightMarquee else { return }
        if let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isFolderCloseInputBlocked,
              !isRightMouseDownSwallowedDuringLock,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              !isSpacePanActive else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        if LaunchpadFieldHitArea.rect(in: bounds, safeInsets: store.safeInsets).contains(point) {
            return nil
        }
        let activeCardMetrics: FolderCardMetrics? = store.openedFolderID != nil ? FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: displayedItems.count
        ) : nil
        if !store.usesVerticalGrid, LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: store.pageCount,
            isSearching: store.isSearching
        ), LaunchpadPageIndicatorHitArea.rect(
            in: bounds,
            pageCount: store.pageCount,
            currentPage: store.currentPage,
            safeInsets: store.safeInsets,
            cardMetrics: activeCardMetrics
        ).contains(point) {
            return nil
        }

        if let index = layoutItemIndex(at: point) {
            if displayedItems.indices.contains(index) {
                if selectedItemIDs.count > 1,
                   selectedItemIDs.contains(displayedItems[index].id) {
                    return makeSelectionContextMenu()
                }
                if case .folder(let folder) = displayedItems[index] {
                    contextMenuApp = nil
                    contextMenuFolder = folder
                    return makeFolderContextMenu(for: folder)
                }
                if case .app(let app) = displayedItems[index] {
                    return makeAppContextMenu(for: app)
                }
            }
        }

        guard !store.isSearching else { return nil }
        contextMenuApp = nil
        contextMenuFolder = nil
        return makeLayoutSelectorMenu()
    }

    func makeSelectionContextMenu() -> NSMenu {
        contextMenuSelectionIDs = displayedItems.compactMap { item in
            guard selectedItemIDs.contains(item.id) else { return nil }
            if case .app = item { return item.id }
            return nil
        }
        contextMenuSelectionFolderIDs = displayedItems.compactMap { item in
            guard selectedItemIDs.contains(item.id) else { return nil }
            if case .folder = item { return item.id }
            return nil
        }
        let menu = NSMenu(title: "")
        let canEdit = store.allowsUserLayoutEditing
        if store.openedFolderID == nil && contextMenuSelectionIDs.count == selectedItemIDs.count {
            let create = menu.addItem(withTitle: L10n.tr("context.createFolder"),
                                      action: #selector(createFolderFromSelection), keyEquivalent: "")
            create.target = self
            create.isEnabled = canEdit && !store.isSearching
        }
        if !contextMenuSelectionIDs.isEmpty || !contextMenuSelectionFolderIDs.isEmpty {
            let key = contextMenuSelectionFolderIDs.isEmpty
                ? "context.moveToFolder" : "context.mergeIntoFolder"
            let move = NSMenuItem(title: L10n.tr(key), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: L10n.tr(key))
            for folder in store.orderedFolders {
                let item = NSMenuItem(title: folder.name,
                                      action: #selector(moveSelectionToFolder(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = folder.id
                item.isEnabled = contextMenuSelectionIDs.contains { !folder.appIDs.contains($0) }
                    || contextMenuSelectionFolderIDs.contains { $0 != folder.id }
                submenu.addItem(item)
            }
            move.submenu = submenu
            move.isEnabled = canEdit && !submenu.items.isEmpty
            menu.addItem(move)
        }
        if store.openedFolderID != nil && !contextMenuSelectionIDs.isEmpty {
            menu.addItem(.separator())
            let remove = menu.addItem(
                withTitle: L10n.tr("context.removeFromFolder"),
                action: #selector(removeSelectionFromFolder),
                keyEquivalent: ""
            )
            remove.target = self
            remove.isEnabled = canEdit
        }
        return menu
    }

    @objc func createFolderFromSelection() {
        guard store.createFolder(with: contextMenuSelectionIDs) != nil else { return }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    @objc func moveSelectionToFolder(_ sender: NSMenuItem) {
        guard let folderID = sender.representedObject as? String else { return }
        store.moveApps(contextMenuSelectionIDs, toFolder: folderID)
        for sourceID in contextMenuSelectionFolderIDs where sourceID != folderID {
            _ = store.mergeFolder(sourceID: sourceID, into: folderID)
        }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        contextMenuSelectionFolderIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    @objc func removeSelectionFromFolder() {
        guard let folderID = store.openedFolderID,
              store.removeAppsFromFolder(contextMenuSelectionIDs, folderID: folderID) else { return }
        selectedItemIDs.removeAll()
        contextMenuSelectionIDs.removeAll()
        contextMenuSelectionFolderIDs.removeAll()
        applyAnimatedLayout(store.activeDisplayItems)
        refreshSelectionOverlay()
        startDisplayLink()
    }

    func makeAppContextMenu(for app: AppInfo) -> NSMenu {
        contextMenuFolder = nil
        contextMenuApp = app
        store.focusApp(id: app.id)
        needsDisplay = true

        let menu = NSMenu(title: app.name)
        menu.addItem(withTitle: L10n.tr("common.open"), action: #selector(openContextMenuApp), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("common.revealInFinder"), action: #selector(revealContextMenuApp), keyEquivalent: "")
        menu.addItem(withTitle: L10n.tr("context.showInfo"), action: #selector(showContextMenuAppInfo), keyEquivalent: "")

        appRenameEditor.parentWindow = window
        let renameItem = NSMenuItem(
            title: L10n.tr("common.rename"),
            action: #selector(AppRenameEditor.renameFromMenu(_:)),
            keyEquivalent: ""
        )
        renameItem.target = appRenameEditor
        renameItem.representedObject = app.id
        menu.addItem(renameItem)

        appNoteEditor.parentWindow = window
        let noteItem = NSMenuItem(
            title: L10n.tr("context.appNote"),
            action: #selector(AppNoteEditor.noteFromMenu(_:)),
            keyEquivalent: ""
        )
        noteItem.target = appNoteEditor
        noteItem.representedObject = app.id
        menu.addItem(noteItem)

        menu.addItem(.separator())

        let iconImageItem = NSMenuItem(title: L10n.tr("context.iconImage"), action: nil, keyEquivalent: "")
        let iconImageMenu = NSMenu(title: L10n.tr("context.iconImage"))

        let changeIconItem = NSMenuItem(
            title: L10n.tr("context.changeIcon"),
            action: #selector(changeContextMenuAppIcon),
            keyEquivalent: ""
        )
        changeIconItem.target = self
        iconImageMenu.addItem(changeIconItem)

        let pasteIconItem = NSMenuItem(
            title: L10n.tr("context.pasteIcon"),
            action: #selector(pasteContextMenuAppIcon),
            keyEquivalent: ""
        )
        pasteIconItem.target = self
        pasteIconItem.isEnabled = canPasteIconFromClipboard()
        iconImageMenu.addItem(pasteIconItem)

        if CustomIconStore.shared.hasCustomIcon(for: app) {
            let resetIconItem = NSMenuItem(
                title: L10n.tr("context.resetIcon"),
                action: #selector(resetContextMenuAppIcon),
                keyEquivalent: ""
            )
            resetIconItem.target = self
            iconImageMenu.addItem(resetIconItem)
        }

        iconImageMenu.addItem(.separator())

        let currentSizeItem = NSMenuItem(
            title: L10n.tr("context.downloadCurrentIcon"),
            action: #selector(downloadContextMenuAppIconAtCurrentSize),
            keyEquivalent: ""
        )
        currentSizeItem.target = self
        iconImageMenu.addItem(currentSizeItem)
        let maximumSizeItem = NSMenuItem(
            title: L10n.tr("context.downloadMaximumIcon"),
            action: #selector(downloadContextMenuAppIconAtMaximumSize),
            keyEquivalent: ""
        )
        maximumSizeItem.target = self
        iconImageMenu.addItem(maximumSizeItem)
        iconImageItem.submenu = iconImageMenu
        menu.addItem(iconImageItem)
        menu.addItem(.separator())

        let currentFolderID = store.folderContaining(appID: app.id)?.id
        let moveToFolderItem = NSMenuItem(title: L10n.tr("context.moveToFolder"), action: nil, keyEquivalent: "")
        let folderSubmenu = NSMenu(title: L10n.tr("context.moveToFolder"))
        for folder in store.orderedFolders {
            let item = NSMenuItem(
                title: folder.name,
                action: #selector(moveContextMenuAppToFolder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = folder.id
            item.isEnabled = folder.id != currentFolderID
            folderSubmenu.addItem(item)
        }
        moveToFolderItem.submenu = folderSubmenu
        moveToFolderItem.isEnabled = store.allowsUserLayoutEditing && !store.orderedFolders.isEmpty
        menu.addItem(moveToFolderItem)

        if currentFolderID != nil {
            let removeItem = menu.addItem(
                withTitle: L10n.tr("context.removeFromFolder"),
                action: #selector(removeContextMenuAppFromFolder),
                keyEquivalent: ""
            )
            removeItem.target = self
            removeItem.isEnabled = store.allowsUserLayoutEditing
        }
        menu.addItem(.separator())
        let hideItem = menu.addItem(withTitle: L10n.tr("common.hide"), action: #selector(hideContextMenuApp), keyEquivalent: "")
        hideItem.isEnabled = !store.hiddenAppIDs.contains(app.id)
        if AppUninstallerCore.isUninstallable(
            appURL: app.url,
            ownBundleURL: Bundle.main.bundleURL
        ) {
            menu.addItem(.separator())
            appUninstallCoordinator.parentWindow = window
            let uninstallItem = NSMenuItem(
                title: L10n.tr("context.uninstallApp"),
                action: #selector(AppUninstallCoordinator.uninstallFromMenu(_:)),
                keyEquivalent: ""
            )
            uninstallItem.target = appUninstallCoordinator
            uninstallItem.representedObject = app.id
            menu.addItem(uninstallItem)
        }
        for item in menu.items where item.action != nil && item.target == nil {
            item.target = self
        }
        return menu
    }

    func makeLayoutSelectorMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.tr("settings.layout"))

        let userHeader = NSMenuItem(title: L10n.tr("layout.user"), action: nil, keyEquivalent: "")
        userHeader.isEnabled = false
        menu.addItem(userHeader)
        for profile in store.layoutProfiles {
            let item = NSMenuItem(
                title: profile.id == LaunchpadLayoutProfileStore.defaultProfileID
                    ? L10n.tr("layout.profile.default") : profile.name,
                action: #selector(selectLayoutFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = LaunchpadLayoutSelectorID.user(profile.id)
            item.state = (store.layoutMode.isUser && store.activeLayoutProfileID == profile.id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let autoHeader = NSMenuItem(title: L10n.tr("layout.auto"), action: nil, keyEquivalent: "")
        autoHeader.isEnabled = false
        menu.addItem(autoHeader)
        for kind in LaunchpadAutoLayoutKind.allCases {
            let item = NSMenuItem(
                title: kind.localizedTitle,
                action: #selector(selectLayoutFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = LaunchpadLayoutSelectorID.auto(kind)
            if case .auto(let current) = store.layoutMode, current == kind {
                item.state = .on
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let settingsItem = menu.addItem(
            withTitle: L10n.tr("settings.window.title.short"),
            action: #selector(openSettingsFromContextMenu),
            keyEquivalent: ""
        )
        settingsItem.target = self
        return menu
    }

    @objc func openSettingsFromContextMenu() {
        NotificationCenter.default.post(name: .qlaunchpadOpenSettings, object: nil)
    }

    @objc func selectLayoutFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do {
            try store.selectLayoutSelector(id)
        } catch {
            let info = (error as? LaunchpadLayoutProfileError)
                .map(L10n.profileError) ?? error.localizedDescription
            presentAlert(title: L10n.tr("error.layout.switch"), informativeText: info)
        }
    }

    func makeFolderContextMenu(for folder: AppFolder) -> NSMenu {
        let menu = NSMenu(title: folder.name)
        let renameItem = menu.addItem(
            withTitle: L10n.tr("common.rename"),
            action: #selector(renameContextMenuFolder),
            keyEquivalent: ""
        )
        renameItem.target = self

        let mergeItem = NSMenuItem(title: L10n.tr("context.mergeIntoFolder"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L10n.tr("context.mergeIntoFolder"))
        for target in store.orderedFolders where target.id != folder.id {
            let item = NSMenuItem(
                title: target.name,
                action: #selector(mergeContextMenuFolder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = target.id
            submenu.addItem(item)
        }
        mergeItem.submenu = submenu
        mergeItem.isEnabled = !submenu.items.isEmpty
        menu.addItem(mergeItem)
        menu.addItem(.separator())
        let dissolveItem = menu.addItem(
            withTitle: L10n.tr("context.dissolveFolder"),
            action: #selector(dissolveContextMenuFolder),
            keyEquivalent: ""
        )
        dissolveItem.target = self
        return menu
    }

    @objc func openContextMenuApp() {
        guard let app = contextMenuApp else { return }
        launchAppAndDismiss(app)
    }

    @objc func revealContextMenuApp() {
        guard let app = contextMenuApp else { return }
        NSWorkspace.shared.activateFileViewerSelecting([app.url])
    }

    @objc func showContextMenuAppInfo() {
        guard let app = contextMenuApp else { return }
        let bundle = Bundle(url: app.url)
        let version = (bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? L10n.tr("common.unknown")
        presentAlert(
            title: app.name,
            informativeText: L10n.tr("context.appInfo", version, app.bundleIdentifier, app.url.path),
            icon: AppIconSource.shared.image(for: app, size: 128)
        )
    }

    @objc func downloadContextMenuAppIconAtCurrentSize() {
        exportContextMenuAppIcon(pixelSize: AppIconExporter.currentPixelSize)
    }

    @objc func downloadContextMenuAppIconAtMaximumSize() {
        guard let app = contextMenuApp else { return }
        exportContextMenuAppIcon(pixelSize: AppIconExporter.maximumPixelSize(for: app))
    }

    func exportContextMenuAppIcon(pixelSize: Int) {
        guard let app = contextMenuApp else { return }
        do {
            _ = try AppIconExporter.exportPNG(for: app, pixelSize: pixelSize)
            presentFirstIconDownloadHintIfNeeded()
        } catch {
            presentAlert(title: L10n.tr("error.icon.download"), informativeText: error.localizedDescription)
        }
    }

    func presentFirstIconDownloadHintIfNeeded() {
        guard !Self.didShowIconDownloadHint else { return }
        Self.didShowIconDownloadHint = true
        presentAlert(title: L10n.tr("context.iconDownloaded"))
    }

    func canPasteIconFromClipboard() -> Bool {
        let pb = NSPasteboard.general
        if NSImage.canInit(with: pb) {
            return true
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], let first = urls.first {
            let ext = first.pathExtension.lowercased()
            let supported = ["png", "jpg", "jpeg", "icns", "webp", "tiff", "gif", "bmp", "heic"]
            return supported.contains(ext)
        }
        return false
    }

    func imageFromClipboard() -> NSImage? {
        let pb = NSPasteboard.general
        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = images.first {
            return img
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], let first = urls.first {
            return NSImage(contentsOf: first)
        }
        return nil
    }

    @objc func changeContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = L10n.tr("common.choose")

        let completionHandler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.applyCustomIcon(at: url, for: app)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: completionHandler)
        } else if panel.runModal() == .OK, let url = panel.url {
            applyCustomIcon(at: url, for: app)
        }
    }

    @objc func pasteContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        guard let image = imageFromClipboard() else {
            presentAlert(title: L10n.tr("error.icon.clipboardNoImage"))
            return
        }
        applyCustomIcon(image, for: app)
    }

    @objc func resetContextMenuAppIcon() {
        guard let app = contextMenuApp else { return }
        CustomIconStore.shared.resetCustomIcon(for: app)
    }

    func applyCustomIcon(at url: URL, for app: AppInfo) {
        guard let image = NSImage(contentsOf: url) else {
            presentAlert(
                title: L10n.tr("error.icon.invalidImage"),
                informativeText: url.lastPathComponent
            )
            return
        }
        applyCustomIcon(image, for: app)
    }

    func applyCustomIcon(_ image: NSImage, for app: AppInfo) {
        CustomIconStore.shared.stageCustomIcon(sourceImage: image, for: app) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let staged):
                if !CustomIconStore.shared.commitCustomIcon(staged: staged, for: app) {
                    self.presentAlert(title: L10n.tr("error.icon.generate"))
                }
            case .failure(let error):
                self.presentAlert(
                    title: L10n.tr("error.icon.invalidImage"),
                    informativeText: error.localizedDescription
                )
            }
        }
    }

    func presentAlert(title: String, informativeText: String? = nil, icon: NSImage? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        if let informativeText {
            alert.informativeText = informativeText
        }
        if let icon {
            alert.icon = icon
        }
        alert.addButton(withTitle: L10n.tr("common.ok"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @objc func hideContextMenuApp() {
        guard let app = contextMenuApp else { return }
        store.hide(app)
        contextMenuApp = nil
    }

    @objc func moveContextMenuAppToFolder(_ sender: NSMenuItem) {
        guard let app = contextMenuApp,
              let folderID = sender.representedObject as? String else { return }
        _ = store.moveAppToFolder(appID: app.id, folderID: folderID)
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuApp = nil
        needsDisplay = true
    }

    @objc func removeContextMenuAppFromFolder() {
        guard let app = contextMenuApp,
              let folderID = store.folderContaining(appID: app.id)?.id else { return }
        _ = store.removeAppFromFolder(appID: app.id, folderID: folderID)
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuApp = nil
        needsDisplay = true
    }

    @objc func renameContextMenuFolder() {
        guard let folder = contextMenuFolder else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("context.renameFolder")
        alert.addButton(withTitle: L10n.tr("common.save"))
        alert.addButton(withTitle: L10n.tr("common.cancel"))
        let field = NSTextField(string: folder.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 26)
        field.selectText(nil)
        alert.accessoryView = field

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.store.renameFolder(folder.id, to: field.stringValue)
            }
            self.contextMenuFolder = nil
            self.needsDisplay = true
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    @objc func mergeContextMenuFolder(_ sender: NSMenuItem) {
        guard let source = contextMenuFolder,
              let targetID = sender.representedObject as? String,
              store.mergeFolder(sourceID: source.id, into: targetID) else { return }
        applyAnimatedLayout(store.activeDisplayItems)
        contextMenuFolder = nil
    }

    @objc func dissolveContextMenuFolder() {
        guard let folder = contextMenuFolder else { return }
        let originSlot = reorderVisualSlots[folder.id]
            ?? Double(displayedItems.firstIndex(where: { $0.id == folder.id }) ?? 0)
        guard let memberIDs = store.dissolveFolder(folder.id) else { return }
        applyAnimatedLayout(
            store.activeDisplayItems,
            emergingItemIDs: Set(memberIDs),
            emergingFrom: originSlot
        )
        contextMenuFolder = nil
    }

    override func mouseDragged(with event: NSEvent) {
        if isExternalDockDragActive {
            return
        }
        if isMouseDownSwallowedDuringLock || isFolderCloseInputBlocked {
            return
        }
        if isDragCancelledByLayout {
            discardCancelledDrag()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        dragPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        canvasEdgePointer = dragPoint
        let recentDelta = CGVector(
            dx: point.x - (lastDockDragCheckPoint?.x ?? dragStart.x),
            dy: point.y - (lastDockDragCheckPoint?.y ?? dragStart.y)
        )
        if let last = lastDockDragCheckPoint {
            if hypot(point.x - last.x, point.y - last.y) >= 4 {
                lastDockDragCheckPoint = point
            }
        } else {
            lastDockDragCheckPoint = point
        }
        if hypot(point.x - dragStart.x, point.y - dragStart.y) > 12 {
            if !didDrag {
                didDrag = true
                hasCreatedTentativePageDuringDrag = false
                let isRootIconDrag = draggedAppID != nil
                    && store.openedFolderID == nil
                    && marqueeStart == nil
                    && !pageIndicatorClick
                    && !isPanningPage
                    && !isSpacePanning
                if isRootIconDrag && store.allowsUserLayoutEditing {
                    store.beginDragSession()
                }
            }
        }
        if marqueeStart != nil {
            updateMarquee(at: dragPoint)
            return
        }
        if didDrag && selectedItemIDs.count > 1 && draggedAppID != nil && multiDragStartedAt == nil {
            multiDragStartedAt = CACurrentMediaTime()
        }
        if !isPointerInCanvasEdgeZone(dragPoint) || didDrag {
            canvasEdgePanArmed = true
        }

        if !store.allowsUserLayoutEditing,
           let draggedID = draggedAppID,
           !isPanningPage,
           didDrag {
            if !isDockOnlyDrag {
                let delta = CGVector(
                    dx: point.x - dragStart.x,
                    dy: point.y - dragStart.y
                )
                let edge = currentSystemDockEdgeAndInsets(for: point).edge
                if canInitiateExternalDockDrag(for: draggedID) != nil,
                   DockDropEdgeDetector.isDragMovingTowardDock(
                       deltaAppKit: delta,
                       edge: edge
                   ) {
                    isDockOnlyDrag = true
                } else {
                    if case .auto = store.layoutMode {
                        pendingAutoLayoutReorderHint = true
                    }
                    dockDragFallbackAppID = canInitiateExternalDockDrag(for: draggedID) != nil
                        ? draggedID
                        : nil
                    draggedAppID = nil
                    dragSource = nil
                    beginEmptyAreaPagePan(from: dragStart)
                    applyPagePan(at: point)
                    return
                }
            }
            if isDockOnlyDrag {
                if tryBeginExternalDockDragIfNeeded(
                    at: point,
                    recentDelta: recentDelta,
                    requireEditableGate: !isDockOnlyDrag,
                    event: event
                ) {
                    return
                }
                startDisplayLink()
                needsDisplay = true
                return
            }
        }

        if pageIndicatorClick {
            store.selectPage(at: point, in: bounds, scrubbing: true)
            startDisplayLink()
            needsDisplay = true
            return
        }

        if store.openedFolderID != nil, !isPanningPage {
            updateEdgePageDirection(for: point)
            updateFolderDrag(at: point)
            startDisplayLink()
            needsDisplay = true
            return
        }

        if store.openedFolderID == nil,
           !isPanningPage,
           dragSource != nil,
           didDrag,
           tryBeginExternalDockDragIfNeeded(
               at: point,
               recentDelta: recentDelta,
               requireEditableGate: !isDockOnlyDrag,
               event: event
           ) {
            return
        }

        updateEdgePageDirection(for: point)

        if isPanningPage {
            if let fallbackID = dockDragFallbackAppID,
               store.openedFolderID == nil,
               !store.allowsUserLayoutEditing {
                let (edge, screenInsets) = currentSystemDockEdgeAndInsets(for: point)
                let totalDelta = CGVector(
                    dx: point.x - dragStart.x,
                    dy: point.y - dragStart.y
                )
                let movingTowardDock = DockDropEdgeDetector.isDragMovingTowardDock(
                    deltaAppKit: recentDelta,
                    edge: edge
                )
                let inTriggerZone = DockDropEdgeDetector.isPointInDockTriggerZone(
                    point,
                    in: bounds,
                    edge: edge,
                    screenSafeInsets: screenInsets
                )
                let minimalPanTowardDock = DockDropEdgeDetector.isDragMovingTowardDock(
                    deltaAppKit: totalDelta,
                    edge: edge
                ) && abs(currentPageOffset - store.targetPage) < 0.2
                if movingTowardDock && (inTriggerZone || minimalPanTowardDock) {
                    endPagePanIfNeeded(includingActiveGesture: true)
                    isPanningPage = false
                    pendingAutoLayoutReorderHint = false
                    draggedAppID = fallbackID
                    isDockOnlyDrag = true
                    dockDragFallbackAppID = nil
                    if tryBeginExternalDockDragIfNeeded(
                        at: point,
                        recentDelta: recentDelta,
                        requireEditableGate: false,
                        event: event
                    ) {
                        return
                    }
                    startDisplayLink()
                    needsDisplay = true
                    return
                }
            }
            applyPagePan(at: point)
            return
        }

        guard dragSource != nil else { return }
        updateReorderDestination(at: point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        isMouseDown = false
        if isExternalDockDragActive {
            return
        }
        if isMouseDownSwallowedDuringLock {
            isMouseDownSwallowedDuringLock = false
            dragSource = nil
            draggedAppID = nil
            return
        }
        if isFolderCloseInputBlocked {
            dragSource = nil
            draggedAppID = nil
            return
        }
        defer {
            resetDragInteractionState(isCancelled: false)
        }

        if isDockOnlyDrag, didDrag, let draggedAppID {
            beginDragReleaseAnimationForCurrentDrag(itemID: draggedAppID)
            return
        }

        if marqueeStart != nil {
            if !didDrag, let id = marqueeClickItemID {
                selectedItemIDs = marqueeBaseSelection
                if selectedItemIDs.contains(id) { selectedItemIDs.remove(id) }
                else { selectedItemIDs.insert(id) }
            }
            marqueeClickItemID = nil
            marqueeStart = nil
            marqueePoint = nil
            selectionOverlay.marqueeRect = nil
            refreshSelectionOverlay()
            return
        }

        if isSpacePanning {
            endPagePanIfNeeded(includingActiveGesture: true)
            startDisplayLink()
            return
        }

        // AppKit may coalesce the last mouse-drag sample into mouse-up. Resolve
        // that final position before consuming `dragHoverTargetID`, otherwise a
        // visually valid drop can still use the previous non-grouping target.
        if didDrag,
           draggedAppID != nil,
           !isPanningPage,
           store.openedFolderID == nil,
           contentTransitionPhase == .idle,
           !isFolderTransitionActive {
            let releasePoint = convert(event.locationInWindow, from: nil)
            dragPoint = CGPoint(x: releasePoint.x, y: bounds.height - releasePoint.y)
            updateReorderDestination(at: releasePoint)
        }
        if pageIndicatorClick {
            let point = convert(event.locationInWindow, from: nil)
            store.selectPage(at: point, in: bounds, scrubbing: true)
            startDisplayLink()
            return
        }
        if isDragCancelledByLayout {
            if isPanningPage {
                endPagePanIfNeeded()
            }
            discardCancelledDrag()
            return
        }
        if isPanningPage {
            let shouldHintAutoLayoutReorder = pendingAutoLayoutReorderHint && didDrag
            endPagePanIfNeeded()
            startDisplayLink()
            if store.openedFolderID != nil {
                let cardMetrics = FolderCardMetrics(
                    boundsSize: bounds.size,
                    safeInsets: store.safeInsets,
                    itemCount: displayedItems.count
                )
                if !cardMetrics.isAppKitPointInsideCard(dragStart) {
                    store.exitFolder()
                }
                return
            }
            // Search results: a blank click clears the query and returns to the
            // page that was visible before search. A drag still pans results.
            if store.isSearching {
                if !didDrag {
                    store.updateSearch("")
                }
                return
            }
            // An empty-area click is a dismissal gesture in fullscreen. In
            // half-screen mode blank clicks inside the panel stay inside the
            // panel; only the transparent host margin outside it dismisses.
            // Once the pointer moves past the drag threshold, the same gesture
            // remains a page pan and must not dismiss the Launchpad on mouse-up.
            if LaunchpadEmptyAreaClickPolicy.dismissesLaunchpad(
                isHalfScreen: store.isHalfScreenMode,
                didDrag: didDrag
            ) {
                postDismissNotification()
            } else if shouldHintAutoLayoutReorder {
                presentAutoLayoutReorderHintIfNeeded()
            }
            return
        }

        if store.openedFolderID != nil {
            guard let draggedAppID else { return }
            if didDrag {
                if store.isFolderRemovalTargeted,
                   let folderID = store.openedFolderID {
                    let ids = selectedItemIDs.count > 1 && selectedItemIDs.contains(draggedAppID)
                        ? displayedItems.map(\.id).filter { selectedItemIDs.contains($0) }
                        : [draggedAppID]
                    _ = store.removeAppsFromFolder(ids, folderID: folderID)
                    selectedItemIDs.removeAll()
                    applyAnimatedLayout(store.activeDisplayItems)
                } else {
                    beginMultiDragReleaseIfNeeded(for: draggedAppID)
                    beginDragReleaseAnimationForCurrentDrag(itemID: draggedAppID)
                }
                return
            }
            guard let app = store.app(withID: draggedAppID) else { return }
            launchAppAndDismiss(app)
            return
        }

        if didDrag, let draggedAppID {
            if selectedItemIDs.count > 1 && selectedItemIDs.contains(draggedAppID) {
                commitDragSession(draggedID: draggedAppID)
                beginMultiDragReleaseIfNeeded(for: draggedAppID)
                beginDragReleaseAnimationForCurrentDrag(itemID: draggedAppID)
                return
            }
            var completedGrouping = false
            // Folder grouping is strictly gated by deliberate dwell (dragHoverTargetID != nil).
            // Quick drops or passing drops without confirmed folder preview MUST NEVER create a folder.
            if let dragHoverTargetID,
               let source = displayedItems.first(where: { $0.id == draggedAppID }),
               let target = displayedItems.first(where: { $0.id == dragHoverTargetID }) {
                switch (source, target) {
                case (.app, .folder):
                    store.moveAppIntoFolder(appID: draggedAppID, folderID: target.id)
                    completedGrouping = true
                case (.app, .app(let targetApp)):
                    if targetApp.id != draggedAppID {
                        completedGrouping = store.createFolder(
                            draggedAppID: draggedAppID,
                            targetAppID: targetApp.id
                        ) != nil
                    }
                case (.folder, _):
                    break
                }
                if completedGrouping {
                    commitDragSession(draggedID: draggedAppID)
                }
            }
            if !completedGrouping {
                // User dropped without dwelling for a folder -> REORDER gesture ("换一个地方").
                // If dropping quickly onto an icon (where reorder was paused to await dwell intent),
                // commit the destination slot move now so the item settles in the new spot.
                if store.isCustomPagingActive {
                    var targetPage: Int?
                    var targetSlot: Int?

                    if let candidateID = groupingCandidateID,
                       let pos = store.rootGridPosition(for: candidateID) {
                        targetPage = pos.page
                        targetSlot = pos.slot
                    } else if let pending = pendingReorderDestination {
                        let cap = store.pageCapacity
                        targetPage = pending / cap
                        targetSlot = pending % cap
                    } else {
                        let draggedCenter = draggedItemCenter
                        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                        if let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset),
                           slot.page >= 0 && slot.page < store.pageCount {
                            targetPage = slot.page
                            targetSlot = slot.localIndex
                        } else if store.currentPage >= 0 && store.currentPage < store.pageCount {
                            targetPage = store.currentPage
                            targetSlot = store.items(onPage: store.currentPage).count
                        }
                    }

                    if let targetPage, let targetSlot,
                       targetPage >= 0 && targetPage < store.pageCount {
                        let currentPos = store.rootGridPosition(for: draggedAppID)
                        if currentPos?.page != targetPage || currentPos?.slot != targetSlot {
                            applyReorderPreviewIfNeeded {
                                store.previewMoveItem(id: draggedAppID, toPage: targetPage, targetSlot: targetSlot)
                            }
                        }
                    }
                    commitDragSession(draggedID: draggedAppID)
                    beginDragReleaseAnimationForCurrentDrag(itemID: draggedAppID)
                    return
                }

                if let source = dragSource, displayedItems.indices.contains(source) {
                    var destination: Int?
                    if let candidateID = groupingCandidateID,
                       let destIndex = displayedItems.firstIndex(where: { $0.id == candidateID }) {
                        destination = destIndex
                    } else if let pending = pendingReorderDestination,
                              displayedItems.indices.contains(pending) {
                        destination = pending
                    } else {
                        let draggedCenter = draggedItemCenter
                        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
                        if !GridLayoutPreset.current.isInfiniteCanvas,
                           let slot = metrics.cellSlot(topPoint: draggedCenter, pageOffset: interactionPageOffset) {
                            let slotIndex = slot.page * store.pageCapacity + slot.localIndex
                            destination = min(displayedItems.count - 1, max(0, slotIndex))
                        } else {
                            let releaseCenterAppKit = CGPoint(
                                x: draggedCenter.x,
                                y: bounds.height - draggedCenter.y
                            )
                            destination = layoutItemIndex(at: releaseCenterAppKit, hitRadiusScale: 0.85)
                        }
                    }
                    if let destination, destination != source {
                        applyReorderPreviewIfNeeded {
                            store.moveItem(from: source, to: destination)
                        }
                        dragSource = destination
                        dragDestination = destination
                    }
                }
                commitDragSession(draggedID: draggedAppID)
                beginDragReleaseAnimationForCurrentDrag(itemID: draggedAppID)
            }
            return
        }

        guard let source = dragSource, displayedItems.indices.contains(source) else { return }
        if !didDrag, contentTransitionPhase == .idle, !isFolderTransitionActive, !isPreparingFolderOpen {
            let item = displayedItems[source]
            if case .folder(let folder) = item {
                store.enterFolder(folder.id)
                return
            }
            guard case .app(let app) = item else { return }
            launchAppAndDismiss(app)
        }
    }

    override func wantsScrollEventsForSwipeTracking(on axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal
    }

    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        store.usesVerticalGrid ? axis == .vertical : axis == .horizontal
    }


    override func magnify(with event: NSEvent) {
        if isFolderCloseInputBlocked { return }
        guard store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas else {
            handleStandardPinch(with: event)
            return
        }

        if event.phase.contains(.began) {
            canvasPinchNeedsRipple = true
        }
        let magnification = event.magnification
        if abs(magnification) > 0.0001 {
            synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
            let appKitPoint = convert(event.locationInWindow, from: nil)
            let anchor = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
            applyInfiniteCanvasZoomImpulse(
                magnification * 4,
                anchor: anchor,
                now: CACurrentMediaTime(),
                forceNewRipple: canvasPinchNeedsRipple
            )
            canvasPinchNeedsRipple = false
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            canvasPinchNeedsRipple = false
        }
    }

    func handleStandardPinch(with event: NSEvent) {
        guard TrackpadGesturePreferences.isEnabled else {
            super.magnify(with: event)
            return
        }
        // Do not interrupt item dragging or marquee selection
        guard draggedAppID == nil, marqueeStart == nil else { return }

        let now = CACurrentMediaTime()
        if event.phase.contains(.began) || (now - lastStandardPinchTime > 0.35) {
            standardPinchCumulativeMagnification = 0
            standardPinchHandledInGesture = false
            standardPinchInteractiveDismissActive = false
        }
        lastStandardPinchTime = now

        if standardPinchHandledInGesture {
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                standardPinchCumulativeMagnification = 0
                standardPinchHandledInGesture = false
                standardPinchInteractiveDismissActive = false
            }
            return
        }

        standardPinchCumulativeMagnification += event.magnification

        // Inward pinch threshold: exit current folder if inside one. On root grid, pinch in does not dismiss Launchpad.
        if standardPinchCumulativeMagnification <= -0.06 {
            if store.openedFolderID != nil {
                standardPinchHandledInGesture = true
                standardPinchCumulativeMagnification = 0
                standardPinchInteractiveDismissActive = false
                store.exitFolder()
                return
            } else {
                standardPinchCumulativeMagnification = 0
            }
        }

        // Outward spread: check folder hover first, otherwise drive interactive dismissal
        if standardPinchCumulativeMagnification > 0.005 {
            if store.openedFolderID == nil {
                let appKitPoint = convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
                if let index = layoutItemIndex(at: point), displayedItems.indices.contains(index) {
                    if case .folder(let folder) = displayedItems[index] {
                        if standardPinchCumulativeMagnification >= 0.08 {
                            standardPinchHandledInGesture = true
                            standardPinchCumulativeMagnification = 0
                            standardPinchInteractiveDismissActive = false
                            store.enterFolder(folder.id)
                        }
                        return
                    }
                }
            }

            // Not hovering over a folder: continuous interactive dismissal
            standardPinchInteractiveDismissActive = true
            let dismissRatio = min(1.0, max(0.0, standardPinchCumulativeMagnification / 0.18))
            let presentationProgress = 1.0 - dismissRatio
            onInteractiveDismissProgress?(presentationProgress)
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            if standardPinchInteractiveDismissActive {
                let isCancelled = event.phase.contains(.cancelled)
                let completed = !isCancelled && standardPinchCumulativeMagnification >= 0.06
                onInteractiveDismissEnd?(completed)
            }
            standardPinchCumulativeMagnification = 0
            standardPinchHandledInGesture = false
            standardPinchInteractiveDismissActive = false
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if isFolderCloseInputBlocked { return }
        if window?.isKeyWindow == false {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
        }
        if store.openedFolderID == nil, GridLayoutPreset.current.isInfiniteCanvas {
            if event.hasPreciseScrollingDeltas {
                panInfiniteCanvas(with: event)
            } else {
                zoomInfiniteCanvas(with: event)
            }
            return
        }
        if store.usesVerticalGrid {
            guard !isFolderTransitionActive, event.scrollingDeltaY != 0 else { return }
            let grid = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            let points = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 38)
            store.scrollVertically(by: -Double(points / max(grid.gridHeight, 1)))
            startDisplayLink()
            needsDisplay = true
            return
        }
        store.handleScroll(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            isPrecise: event.hasPreciseScrollingDeltas
        )
        startDisplayLink()
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            updateDisplayScreen(window.screen)
            installSpaceKeyMonitor()
        } else {
            removeSpaceKeyMonitor()
            isSpaceKeyDown = false
            isSpacePanning = false
            isMouseDown = false
            updateSpaceCursor()
        }
    }

    func installSpaceKeyMonitor() {
        guard spaceKeyMonitor == nil else { return }
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleSpaceKeyEvent(event)
        }
    }

    func removeSpaceKeyMonitor() {
        if let spaceKeyMonitor {
            NSEvent.removeMonitor(spaceKeyMonitor)
            self.spaceKeyMonitor = nil
        }
    }

    func handleSpaceKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                updateSpaceCursor()
            }
            return event
        }

        if isTextInputActive {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                updateSpaceCursor()
            }
            return event
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isSpace = CanvasSpacePan.isPlainSpace(
            keyCode: event.keyCode,
            hasCommand: modifiers.contains(.command),
            hasControl: modifiers.contains(.control),
            hasOption: modifiers.contains(.option)
        )

        if isSpace {
            switch event.type {
            case .keyDown:
                let wasActive = isSpaceKeyDown
                isSpaceKeyDown = true
                if !wasActive {
                    updateSpaceCursor()
                }
                return nil
            case .keyUp:
                isSpaceKeyDown = false
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    isPanningPage = false
                    isSpacePanning = false
                    isMouseDown = false
                }
                updateSpaceCursor()
                return nil
            default:
                break
            }
        } else if event.keyCode == CanvasSpacePan.spaceKeyCode {
            if isSpaceKeyDown {
                isSpaceKeyDown = false
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    isPanningPage = false
                    isSpacePanning = false
                    isMouseDown = false
                }
                updateSpaceCursor()
            }
        }
        return event
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isSpacePanActive || (isSpacePanning && isMouseDown) {
            let cursor = (isSpacePanning && isMouseDown) ? NSCursor.closedHand : NSCursor.openHand
            addCursorRect(bounds, cursor: cursor)
        }
    }

    func updateSpaceCursor() {
        if store.isHalfScreenMode,
           let host = window?.contentView as? LaunchpadHostView,
           host.isShowingResizeCursor {
            return
        }
        if isSpacePanActive || (isSpacePanning && isMouseDown) {
            let cursor = (isSpacePanning && isMouseDown) ? NSCursor.closedHand : NSCursor.openHand
            cursor.set()
        } else if !isSpacePanning {
            NSCursor.arrow.set()
        }
        window?.invalidateCursorRects(for: self)
    }
}
