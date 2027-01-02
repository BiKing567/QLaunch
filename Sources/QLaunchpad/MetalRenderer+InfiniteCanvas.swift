import AppKit
import QuartzCore
import QLaunchpadCore

extension LaunchpadMetalView {
    static func canvasDisplaySignature(
        items: [LaunchpadItem],
        isSearching: Bool
    ) -> AppListSignature? {
        isSearching ? AppListSignature(items: items) : nil
    }

    func infiniteCanvasMetrics(itemCount: Int) -> InfiniteCanvasMetrics {
        InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: canvasStateUsesAdaptiveLayout,
            maximumScale: canvasMaximumScale,
            safeInsets: store.safeInsets
        )
    }

    func synchronizeCanvasStateIfNeeded(itemCount: Int) {
        let preset = GridLayoutPreset.current
        guard preset.isInfiniteCanvas else {
            if canvasStatePreset?.isInfiniteCanvas == true {
                currentPageOffset = store.pageOffset
                frozenPageOffset = store.pageOffset
            }
            canvasStatePreset = preset
            canvasStateItemCount = 0
            canvasStateSignature = nil
            canvasStateUsesAdaptiveLayout = false
            canvasStateSize = .zero
            store.setInfiniteCanvasNavigationColumns(InfiniteCanvasMetrics.columns)
            resetCanvasMotion()
            return
        }
        // Freeze the outgoing geometry while it fades away. Incoming search
        // results and folder contents adopt their fitted layout on fade-in.
        // Folder morph also keeps the outgoing canvas until it completes.
        let usesAdaptiveLayout: Bool
        if let transition = folderTransition {
            usesAdaptiveLayout = transition.direction == .closing
                ? true
                : transition.rootCanvasAdaptive
        } else if contentTransitionPhase == .fadingOut {
            usesAdaptiveLayout = canvasStateUsesAdaptiveLayout
        } else {
            usesAdaptiveLayout = store.isSearching || store.openedFolderID != nil
        }
        // Wheel, pinch, drag, and display-link ticks all synchronize the
        // canvas. Only search needs the O(n) display signature.
        let signature = Self.canvasDisplaySignature(
            items: displayedItems,
            isSearching: store.isSearching
        )
        let presetChanged = canvasStatePreset != preset
        let adaptiveChanged = canvasStateUsesAdaptiveLayout != usesAdaptiveLayout
        let itemCountChanged = canvasStateItemCount != itemCount
        let searchContentsChanged = store.isSearching && canvasStateSignature != signature
        let sizeChanged = !canvasStateSizeMatchesView
        guard presetChanged
                || adaptiveChanged
                || itemCountChanged
                || searchContentsChanged
                || sizeChanged else { return }
        let metrics = InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: usesAdaptiveLayout,
            maximumScale: preset.infiniteCanvasMaximumScale,
            safeInsets: store.safeInsets
        )
        store.setInfiniteCanvasNavigationColumns(metrics.columnCount)
        // Reorder, grouping, and drawable-size callbacks must keep the user's
        // zoom. Only a layout mode change (preset / search / folder) re-fits.
        let shouldResetCamera = presetChanged
            || adaptiveChanged
            || canvasStateSize.width < 1
            || canvasStateSize.height < 1
            || bounds.size.width < 1
            || bounds.size.height < 1
        if shouldResetCamera {
            let initialScale = usesAdaptiveLayout
                ? metrics.fittedScale
                : metrics.viewportFillingScale
            let restored = usesAdaptiveLayout ? nil : pendingCanvasRestore
            if !usesAdaptiveLayout { pendingCanvasRestore = nil }
            canvasScale = restored?.scale ?? max(initialScale, 0.12)
            canvasPan = restored?.pan ?? .zero
            canvasPanStart = canvasPan
            resetCanvasMotion()
            canvasZoomAnchor = metrics.viewportCenter
            canvasRippleCenter = metrics.viewportCenter
            canvasRippleReferenceScale = canvasScale
            canvasRippleReferencePan = canvasPan
            canvasTransformHistory = [CanvasTransformSample(
                time: CACurrentMediaTime(),
                scale: canvasScale,
                pan: canvasPan
            )]
            currentPageOffset = 0
            frozenPageOffset = 0
        } else {
            let oldMetrics = InfiniteCanvasMetrics(
                size: canvasStateSize,
                itemCount: canvasStateItemCount,
                adaptsToItemCount: canvasStateUsesAdaptiveLayout,
                maximumScale: canvasStatePreset?.infiniteCanvasMaximumScale
                    ?? preset.infiniteCanvasMaximumScale,
                safeInsets: store.safeInsets
            )
            let preserved = metrics.cameraPreservingGridPoint(
                from: oldMetrics,
                scale: canvasScale,
                pan: canvasPan,
                minimumScale: max(metrics.fittedScale, 0.12),
                maximumScale: canvasMaximumScale
            )
            canvasScale = preserved.scale
            canvasPan = preserved.pan
            canvasPanStart = canvasPan
        }
        canvasStatePreset = preset
        canvasStateItemCount = itemCount
        canvasStateSignature = signature
        canvasStateUsesAdaptiveLayout = usesAdaptiveLayout
        canvasStateSize = bounds.size
    }

    var canvasStateSizeMatchesView: Bool {
        abs(canvasStateSize.width - bounds.size.width) < 0.5
            && abs(canvasStateSize.height - bounds.size.height) < 0.5
    }

    func canvasVisualTransform(
        globalIndex: Double,
        now: CFTimeInterval,
        metrics: InfiniteCanvasMetrics
    ) -> (center: CGPoint, scale: CGFloat) {
        guard now < canvasRippleActiveUntil,
              canvasTransformHistory.count > 1 else {
            return (
                metrics.screenCenter(globalIndex: globalIndex, scale: canvasScale, pan: canvasPan),
                canvasScale
            )
        }

        // The reference transform is frozen when the wheel impulse arrives.
        // Recomputing distance from each animated center made the selected
        // history timestamp move backwards and forwards, which looked like jitter.
        let referenceCenter = metrics.screenCenter(
            globalIndex: globalIndex,
            scale: canvasRippleReferenceScale,
            pan: canvasRippleReferencePan
        )
        let distance = hypot(
            referenceCenter.x - canvasRippleCenter.x,
            referenceCenter.y - canvasRippleCenter.y
        )
        let maximumDistance = max(hypot(bounds.width, bounds.height) * 0.8, 1)
        let distancePhase = min(max(distance / maximumDistance, 0), 1)
        // Keep most of the canvas attached to the cursor; only the outer rings
        // accumulate meaningful delay. This reads as depth without a hard wave.
        let delay = canvasRippleMaximumDelay
            * CFTimeInterval(pow(distancePhase, 1.45))
        let sample = canvasTransformSample(at: now - delay)
        // A fixed end time makes one wheel burst produce one ripple. Taper the
        // delayed transform to zero before that deadline so it never snaps back.
        let fadeProgress = CGFloat(min(
            max((canvasRippleActiveUntil - now) / canvasRippleFadeDuration, 0),
            1
        ))
        let strength = canvasRippleMaximumStrength
            * smoothstep(distancePhase)
            * smoothstep(fadeProgress)
        let visualScale = canvasScale + (sample.scale - canvasScale) * strength
        let visualPan = CGPoint(
            x: canvasPan.x + (sample.pan.x - canvasPan.x) * strength,
            y: canvasPan.y + (sample.pan.y - canvasPan.y) * strength
        )
        return (
            metrics.screenCenter(
                globalIndex: globalIndex,
                scale: visualScale,
                pan: visualPan
            ),
            visualScale
        )
    }

    var canvasMotionIsActive: Bool {
        abs(canvasZoomVelocity) > 0.002
            || hypot(canvasPanVelocity.x, canvasPanVelocity.y) > 0.5
            || canvasEdgePanCanContinue
            || CACurrentMediaTime() < canvasRippleActiveUntil
    }

    var canvasEdgePanCanContinue: Bool {
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            return false
        }
        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) > 0.5 {
            return true
        }
        let target = canvasEdgePanTargetVelocity
        guard hypot(target.x, target.y) > 0.5 else { return false }
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let proposed = CGPoint(
            x: canvasPan.x + target.x / 60,
            y: canvasPan.y + target.y / 60
        )
        let clamped = metrics.clampedPan(proposed, scale: canvasScale)
        return hypot(clamped.x - canvasPan.x, clamped.y - canvasPan.y) > 0.01
    }

    func isPointerInCanvasEdgeZone(_ pointer: CGPoint) -> Bool {
        CanvasEdgePan.isPointerInEdgeZone(
            pointer: pointer,
            bounds: bounds.size,
            edgeInset: canvasEdgePanInset
        )
    }

    var canvasEdgePanTargetVelocity: CGPoint {
        guard GridLayoutPreset.current.isInfiniteCanvas,
              contentTransitionPhase == .idle,
              !isFolderTransitionActive,
              !isPanningPage,
              !DockDragStateRules.blocksCanvasEdgePan(isExternalDockDragActive: isExternalDockDragActive),
              canvasEdgePanArmed,
              let pointer = canvasEdgePointer else {
            return .zero
        }

        let horizontalInset = CanvasEdgePan.horizontalInset(
            boundsWidth: bounds.width,
            edgeInset: canvasEdgePanInset
        )
        let verticalInset = CanvasEdgePan.verticalInset(
            boundsHeight: bounds.height,
            edgeInset: canvasEdgePanInset
        )
        func edgeStrength(_ distance: CGFloat, inset: CGFloat) -> CGFloat {
            guard inset > 0 else { return 0 }
            return smoothstep(min(max((inset - distance) / inset, 0), 1))
        }

        let left = edgeStrength(pointer.x, inset: horizontalInset)
        let right = edgeStrength(bounds.width - pointer.x, inset: horizontalInset)
        let top = edgeStrength(pointer.y, inset: verticalInset)
        let bottom = edgeStrength(bounds.height - pointer.y, inset: verticalInset)
        var direction = CGPoint(x: left - right, y: top - bottom)
        let magnitude = hypot(direction.x, direction.y)
        if magnitude > 1 {
            direction.x /= magnitude
            direction.y /= magnitude
        }
        return CGPoint(
            x: direction.x * canvasEdgePanMaximumSpeed,
            y: direction.y * canvasEdgePanMaximumSpeed
        )
    }

    func resetCanvasMotion() {
        canvasZoomVelocity = 0
        canvasPanVelocity = .zero
        canvasEdgePanVelocity = .zero
        canvasEdgePointer = nil
        canvasEdgePanArmed = false
        isSpaceKeyDown = false
        isSpacePanning = false
        isMouseDown = false
        updateSpaceCursor()
        canvasRippleActiveUntil = 0
        canvasLastZoomInputTime = 0
        canvasPinchNeedsRipple = false
        canvasPanSampleTime = 0
        canvasTransformHistory.removeAll(keepingCapacity: true)
    }

    func tickCanvasMotion(now: CFTimeInterval, dt: CGFloat) {
        guard GridLayoutPreset.current.isInfiniteCanvas else { return }
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)

        if abs(canvasZoomVelocity) > 0.002 {
            let oldScale = canvasScale
            let minimumScale = max(metrics.fittedScale, 0.12)
            let proposedScale = oldScale * exp(canvasZoomVelocity * dt)
            let newScale = min(max(proposedScale, minimumScale), canvasMaximumScale)
            let relativeX = canvasZoomAnchor.x - metrics.viewportCenter.x
            let relativeY = canvasZoomAnchor.y - metrics.viewportCenter.y
            let worldOffsetX = (relativeX - canvasPan.x) / max(oldScale, 0.001)
            let worldOffsetY = (relativeY - canvasPan.y) / max(oldScale, 0.001)
            canvasScale = newScale
            canvasPan = metrics.clampedPan(
                CGPoint(
                    x: relativeX - worldOffsetX * newScale,
                    y: relativeY - worldOffsetY * newScale
                ),
                scale: newScale
            )
            if abs(newScale - proposedScale) > 0.0001 {
                canvasZoomVelocity = 0
            } else {
                canvasZoomVelocity *= exp(-canvasZoomDamping * dt)
            }
        } else {
            canvasZoomVelocity = 0
        }

        if !isPanningPage,
           hypot(canvasPanVelocity.x, canvasPanVelocity.y) > 0.5 {
            let proposed = CGPoint(
                x: canvasPan.x + canvasPanVelocity.x * dt,
                y: canvasPan.y + canvasPanVelocity.y * dt
            )
            let clamped = metrics.clampedPan(proposed, scale: canvasScale)
            if abs(clamped.x - proposed.x) > 0.01 { canvasPanVelocity.x = 0 }
            if abs(clamped.y - proposed.y) > 0.01 { canvasPanVelocity.y = 0 }
            canvasPan = clamped
            let damping = exp(-canvasPanDamping * dt)
            canvasPanVelocity.x *= damping
            canvasPanVelocity.y *= damping
        } else if !isPanningPage {
            canvasPanVelocity = .zero
        }

        tickCanvasEdgePan(metrics: metrics, dt: dt)

        if now < canvasRippleActiveUntil {
            canvasTransformHistory.append(CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            ))
            let cutoff = now - canvasRippleMaximumDelay - 0.12
            if let firstKept = canvasTransformHistory.firstIndex(where: { $0.time >= cutoff }),
               firstKept > 0 {
                canvasTransformHistory.removeFirst(firstKept)
            }
        } else if canvasTransformHistory.count > 1 {
            canvasTransformHistory = [CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            )]
        }
    }

    func tickCanvasEdgePan(metrics: InfiniteCanvasMetrics, dt: CGFloat) {
        guard !isPanningPage else {
            canvasEdgePanVelocity = .zero
            return
        }

        let target = canvasEdgePanTargetVelocity
        let isAccelerating = hypot(target.x, target.y)
            > hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y)
        let response: CGFloat = isAccelerating ? 9 : 5.5
        let blend = 1 - exp(-response * dt)
        canvasEdgePanVelocity.x += (target.x - canvasEdgePanVelocity.x) * blend
        canvasEdgePanVelocity.y += (target.y - canvasEdgePanVelocity.y) * blend

        if hypot(canvasEdgePanVelocity.x, canvasEdgePanVelocity.y) <= 0.5,
           target == .zero {
            canvasEdgePanVelocity = .zero
            return
        }

        let proposed = CGPoint(
            x: canvasPan.x + canvasEdgePanVelocity.x * dt,
            y: canvasPan.y + canvasEdgePanVelocity.y * dt
        )
        let clamped = metrics.clampedPan(proposed, scale: canvasScale)
        if abs(clamped.x - proposed.x) > 0.01 { canvasEdgePanVelocity.x = 0 }
        if abs(clamped.y - proposed.y) > 0.01 { canvasEdgePanVelocity.y = 0 }
        canvasPan = clamped
    }

    func canvasTransformSample(at time: CFTimeInterval) -> CanvasTransformSample {
        guard let first = canvasTransformHistory.first else {
            return CanvasTransformSample(time: time, scale: canvasScale, pan: canvasPan)
        }
        guard time > first.time else { return first }
        guard let upperIndex = canvasTransformHistory.firstIndex(where: { $0.time >= time }) else {
            return canvasTransformHistory.last ?? first
        }
        guard upperIndex > 0 else { return canvasTransformHistory[upperIndex] }
        let lower = canvasTransformHistory[upperIndex - 1]
        let upper = canvasTransformHistory[upperIndex]
        let span = max(upper.time - lower.time, 0.0001)
        let progress = CGFloat((time - lower.time) / span)
        return CanvasTransformSample(
            time: time,
            scale: lower.scale + (upper.scale - lower.scale) * progress,
            pan: CGPoint(
                x: lower.pan.x + (upper.pan.x - lower.pan.x) * progress,
                y: lower.pan.y + (upper.pan.y - lower.pan.y) * progress
            )
        )
    }

    func zoomInfiniteCanvas(with event: NSEvent) {
        synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY
            : event.scrollingDeltaX
        guard abs(delta) > 0.001 else { return }

        let now = CACurrentMediaTime()
        let appKitPoint = convert(event.locationInWindow, from: nil)
        let anchor = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
        applyInfiniteCanvasZoomImpulse(
            delta * 0.7,
            anchor: anchor,
            now: now,
            forceNewRipple: false
        )
    }

    func applyInfiniteCanvasZoomImpulse(
        _ impulse: CGFloat,
        anchor: CGPoint,
        now: CFTimeInterval,
        forceNewRipple: Bool
    ) {
        canvasZoomAnchor = anchor
        let inputGap = now - canvasLastZoomInputTime
        let startsNewRipple = forceNewRipple
            || canvasLastZoomInputTime == 0
            || (inputGap >= canvasRippleBurstGap && now >= canvasRippleActiveUntil)
        canvasLastZoomInputTime = now
        if startsNewRipple {
            canvasRippleCenter = anchor
            canvasRippleReferenceScale = canvasScale
            canvasRippleReferencePan = canvasPan
            canvasRippleActiveUntil = now
                + canvasRippleMaximumDelay
                + canvasRippleFadeDuration
            canvasTransformHistory = [CanvasTransformSample(
                time: now,
                scale: canvasScale,
                pan: canvasPan
            )]
        }
        canvasZoomVelocity = min(max(canvasZoomVelocity + impulse, -3), 3)
        startDisplayLink()
        needsDisplay = true
    }

    func panInfiniteCanvas(with event: NSEvent) {
        synchronizeCanvasStateIfNeeded(itemCount: displayedItems.count)
        let metrics = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let proposed = CGPoint(
            x: canvasPan.x + event.scrollingDeltaX,
            y: canvasPan.y + event.scrollingDeltaY
        )
        canvasPan = metrics.clampedPan(proposed, scale: canvasScale)
        // Trackpad events already include native momentum samples. Do not layer
        // the mouse-drag inertial velocity on top of the system's momentum.
        canvasPanVelocity = .zero
        startDisplayLink()
        needsDisplay = true
    }

    func interactionIconPointSize(metrics: GridMetrics) -> CGFloat {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.iconSize
        }
        return GridLayoutPreset.current.isInfiniteCanvas
            ? 128 * canvasScale
            : metrics.iconSize
    }

    func interactionIconCenter(globalIndex: Double, metrics: GridMetrics) -> CGPoint {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.iconCenter(globalIndex: globalIndex, pageOffset: interactionPageOffset)
        }
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            return metrics.iconCenter(globalIndex: globalIndex, pageOffset: interactionPageOffset)
        }
        let canvas = infiniteCanvasMetrics(itemCount: displayedItems.count)
        return canvasVisualTransform(
            globalIndex: globalIndex,
            now: CACurrentMediaTime(),
            metrics: canvas
        ).center
    }

    func layoutItemIndex(at point: CGPoint, hitRadiusScale: CGFloat = 0.75) -> Int? {
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            return cardMetrics.hitTestAppKit(
                point: point,
                pageOffset: interactionPageOffset,
                hitRadiusScale: hitRadiusScale
            )
        }
        guard GridLayoutPreset.current.isInfiniteCanvas else {
            let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
            guard let hit = metrics.hitTest(
                point: point,
                pageOffset: interactionPageOffset,
                hitRadiusScale: hitRadiusScale
            ) else { return nil }
            if store.isCustomPagingActive {
                guard let item = store.item(atPage: hit.page, slot: hit.localIndex) else {
                    return nil
                }
                return displayedItems.firstIndex(where: { $0.id == item.id })
            }
            let index = hit.page * store.pageCapacity + hit.localIndex
            return displayedItems.indices.contains(index) ? index : nil
        }

        let topLeftPoint = CGPoint(x: point.x, y: bounds.height - point.y)
        let canvas = infiniteCanvasMetrics(itemCount: displayedItems.count)
        let now = CACurrentMediaTime()
        if now < canvasRippleActiveUntil {
            var nearest: (index: Int, distance: CGFloat)?
            for index in displayedItems.indices {
                let transform = canvasVisualTransform(
                    globalIndex: Double(index),
                    now: now,
                    metrics: canvas
                )
                let distance = hypot(
                    topLeftPoint.x - transform.center.x,
                    topLeftPoint.y - transform.center.y
                )
                let radius = 128 * transform.scale * hitRadiusScale
                guard distance <= radius else { continue }
                if nearest == nil || distance < nearest!.distance {
                    nearest = (index, distance)
                }
            }
            return nearest?.index
        }
        guard let index = canvas.itemIndex(
            atTopLeftPoint: topLeftPoint,
            scale: canvasScale,
            pan: canvasPan
        ) else { return nil }
        let center = canvas.screenCenter(
            globalIndex: Double(index),
            scale: canvasScale,
            pan: canvasPan
        )
        let radius = 128 * canvasScale * hitRadiusScale
        guard hypot(topLeftPoint.x - center.x, topLeftPoint.y - center.y) <= radius else {
            return nil
        }
        return index
    }


    func postDismissNotification(openingAppID: String? = nil) {
        let userInfo: [AnyHashable: Any]? = openingAppID.map { ["openingAppID": $0] }
        NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil, userInfo: userInfo)
    }

    func launchAppAndDismiss(_ app: AppInfo) {
        store.recordAppLaunch(app)
        postDismissNotification(openingAppID: app.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            QLaunchAppLauncher.open(app)
        }
    }

    func handleQuickIconClick(item: LaunchpadItem) {
        switch item {
        case .app(let app):
            store.recordAppLaunch(app)
            stationaryDismissedAppID = app.id
            if folderTransition != nil {
                finishFolderTransition()
            }
            postDismissNotification(openingAppID: app.id)
            QLaunchAppLauncher.open(app)
        case .folder(let folder):
            if animatingPresentation {
                animatingPresentation = false
                applyPresentationPhase(1)
                store.markVisible()
            }
            if folderTransition != nil {
                finishFolderTransition()
            }
            store.enterFolder(folder.id)
        }
        isMouseDown = false
        dragSource = nil
        draggedAppID = nil
        isPanningPage = false
        needsDisplay = true
    }

    func hitTestAnimatedItem(at appKitPoint: CGPoint) -> LaunchpadItem? {
        let topPoint = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
        let midX = bounds.midX
        let midY = bounds.midY

        // 1. In-flight folder transition (opening or closing)
        if let transition = folderTransition {
            let local = min(max(transition.progress, 0), 1)
            let destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
            if let cached = transition.destinationLayout {
                destination = cached
            } else {
                destination = folderOpenDestinationLayout(
                    itemCount: transition.folderItems.count,
                    pageOffset: transition.folderPageOffset
                )
            }

            let miniSize = FolderPreviewLayout.miniSize(in: transition.sourceSize)
            var bestFolderItem: (item: LaunchpadItem, distance: CGFloat)?

            let activePage = max(0, Int(round(transition.folderPageOffset)))
            let pageCapacity = destination.cardMetrics.pageCapacity
            let pageStartIndex = activePage * pageCapacity
            let pageEndIndex = min(transition.folderItems.count, pageStartIndex + pageCapacity)

            if pageStartIndex < pageEndIndex {
                for index in pageStartIndex..<pageEndIndex {
                    guard let pose = folderTransitionItemPose(
                        index: index,
                        local: local,
                        transition: transition,
                        destination: destination,
                        activePage: activePage,
                        miniSize: miniSize,
                        midX: midX,
                        midY: midY,
                        snapScale: nil
                    ) else {
                        continue
                    }
                    let item = transition.folderItems[index]
                    let radius = max(pose.size * 0.9, destination.iconSize * 0.85, 60)
                    let visualDist = hypot(topPoint.x - pose.center.x, topPoint.y - pose.center.y)

                    if visualDist <= radius {
                        if bestFolderItem == nil || visualDist < bestFolderItem!.distance {
                            bestFolderItem = (item, visualDist)
                        }
                    }
                }
            }
            if let match = bestFolderItem {
                return match.item
            }
            return nil
        }

        // 2. Opened folder during presentation
        if store.openedFolderID != nil {
            let cardMetrics = FolderCardMetrics(
                boundsSize: bounds.size,
                safeInsets: store.safeInsets,
                itemCount: displayedItems.count
            )
            if let index = cardMetrics.hitTestAppKit(point: appKitPoint, pageOffset: interactionPageOffset, hitRadiusScale: 0.95),
               displayedItems.indices.contains(index) {
                return displayedItems[index]
            }
            return nil
        }

        let items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        guard !items.isEmpty else { return nil }

        // 3. Infinite canvas support
        if GridLayoutPreset.current.isInfiniteCanvas {
            let topLeftPoint = CGPoint(x: appKitPoint.x, y: bounds.height - appKitPoint.y)
            let canvas = infiniteCanvasMetrics(itemCount: items.count)
            let now = CACurrentMediaTime()
            var nearest: (item: LaunchpadItem, distance: CGFloat)?
            for (index, item) in items.enumerated() {
                let transform = canvasVisualTransform(
                    globalIndex: Double(index),
                    now: now,
                    metrics: canvas
                )
                let distance = hypot(topLeftPoint.x - transform.center.x, topLeftPoint.y - transform.center.y)
                let radius = max(128 * transform.scale * 0.9, 60)
                if distance <= radius {
                    if nearest == nil || distance < nearest!.distance {
                        nearest = (item, distance)
                    }
                }
            }
            if let hit = nearest {
                return hit.item
            }
            return nil
        }

        // 4. Root grid items during presentation entrance or dismissal
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let pageOffset = interactionPageOffset
        let cap = store.pageCapacity
        if store.usesVerticalGrid {
            guard let hit = metrics.cellSlot(topPoint: topPoint, pageOffset: pageOffset) else { return nil }
            if store.isCustomPagingActive { return store.item(atPage: hit.page, slot: hit.localIndex) }
            let index = hit.page * cap + hit.localIndex
            return items.indices.contains(index) ? items[index] : nil
        }
        let centerPage = max(0, Int(pageOffset.rounded()))
        let useCustomPaging = store.isCustomPagingActive && store.openedFolderID == nil
        let pageItems = gridPageItemsSlice(
            from: items,
            page: centerPage,
            capacity: cap,
            useCustomPaging: useCustomPaging
        )
        guard !pageItems.isEmpty else { return nil }

        // Check direct cell slot hit first (covers clicks on label or icon margins)
        if let slot = metrics.cellSlot(topPoint: topPoint, pageOffset: pageOffset),
           slot.page == centerPage {
            if useCustomPaging {
                if let item = store.item(atPage: centerPage, slot: slot.localIndex) {
                    return item
                }
            } else {
                let slotIndex = centerPage * cap + slot.localIndex
                if items.indices.contains(slotIndex) {
                    return items[slotIndex]
                }
            }
        }

        var bestItem: (item: LaunchpadItem, distance: CGFloat)?
        let now = CACurrentMediaTime()

        for (local, item) in pageItems.enumerated() {
            let slotIndex = centerPage * cap + local
            let evaluated = evaluateGridItemPose(
                itemID: item.id,
                slotIndex: slotIndex,
                localIndex: local,
                pageOffset: pageOffset,
                now: now,
                metrics: metrics,
                midX: midX,
                midY: midY,
                applyScaleAndOffset: true,
                applyMotion: true
            )

            let radius = max(metrics.iconSize * 1.1, metrics.cellWidth * 0.55, 65)
            let visualDist = hypot(topPoint.x - evaluated.pose.center.x, topPoint.y - evaluated.pose.center.y)
            let restDist = hypot(topPoint.x - evaluated.restCenter.x, topPoint.y - evaluated.restCenter.y)
            let landingDist = hypot(topPoint.x - evaluated.pose.landingCenter.x, topPoint.y - evaluated.pose.landingCenter.y)
            let minDist = min(visualDist, min(restDist, landingDist))

            if minDist <= radius {
                if bestItem == nil || minDist < bestItem!.distance {
                    bestItem = (item, minDist)
                }
            }
        }

        return bestItem?.item
    }

    var windowScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Actual framebuffer pixels per view point. Prefer drawable metrics over
    /// `backingScaleFactor` so a 1:1 label covers an integer number of pixels
    /// even if the layer scale and window scale briefly disagree.
    var pixelsPerPoint: CGSize {
        let fallback = max(windowScale, 1)
        let scaleX = drawableSize.width / max(bounds.width, 1)
        let scaleY = drawableSize.height / max(bounds.height, 1)
        return CGSize(
            width: scaleX >= 0.5 ? scaleX : fallback,
            height: scaleY >= 0.5 ? scaleY : fallback
        )
    }

    /// Display size whose framebuffer coverage equals the atlas texel count.
    func pixelAlignedLabelSize(_ label: LabelLayout) -> CGSize {
        let scale = pixelsPerPoint
        return CGSize(
            width: CGFloat(label.widthPixels) / scale.width,
            height: CGFloat(label.heightPixels) / scale.height
        )
    }

}
