import AppKit
import Metal
import QuartzCore
import QLaunchpadCore
import simd

extension LaunchpadMetalView {
    func smoothstep(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }

    func isRootDisplayCollection(_ items: [LaunchpadItem]) -> Bool {
        if store.isSearching { return false }
        if displayedFolderID != nil { return false }
        return true
    }

    func slotIndex(for itemID: String, in items: [LaunchpadItem], fallbackIndex: Int) -> Int {
        if isRootDisplayCollection(items) {
            return store.rootGridSlotIndex(for: itemID) ?? fallbackIndex
        }
        return store.gridSlotIndex(for: itemID) ?? fallbackIndex
    }

    func currentVisualSlotsMetadata(
        for targetFolderID: String?
    ) -> (isSearching: Bool, isInfiniteCanvas: Bool, isRootCustomPaging: Bool, rootPageCapacity: Int, customPages: [LaunchpadCustomPage]) {
        let isSearching = store.isSearching
        let isInfiniteCanvas = GridLayoutPreset.current.isInfiniteCanvas
        let isRootCustomPaging = !isSearching
            && targetFolderID == nil
            && !isInfiniteCanvas
            && store.isRootCustomPaging
        return (
            isSearching: isSearching,
            isInfiniteCanvas: isInfiniteCanvas,
            isRootCustomPaging: isRootCustomPaging,
            rootPageCapacity: isRootCustomPaging ? store.rootPageCapacity : 0,
            customPages: isRootCustomPaging ? store.activeRootPages : []
        )
    }

    func makeVisualSlotsSignature(
        displaySignature: AppListSignature,
        displayedFolderID targetFolderID: String?
    ) -> VisualSlotsSignature {
        let meta = currentVisualSlotsMetadata(for: targetFolderID)
        return VisualSlotsSignature(
            displaySignature: displaySignature,
            displayedFolderID: targetFolderID,
            isSearching: meta.isSearching,
            isInfiniteCanvas: meta.isInfiniteCanvas,
            isRootCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    func visualSlotsMatchCurrentLayout(
        for items: [LaunchpadItem],
        displayedFolderID targetFolderID: String?
    ) -> Bool {
        guard let lastVisualSlotsSignature,
              reorderVisualSlots.count == items.count else { return false }
        let meta = currentVisualSlotsMetadata(for: targetFolderID)
        return lastVisualSlotsSignature.matches(
            items: items,
            displayedFolderID: targetFolderID,
            isSearching: meta.isSearching,
            isInfiniteCanvas: meta.isInfiniteCanvas,
            isRootCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    func buildVisualSlotMap(for items: [LaunchpadItem]) -> [String: Double] {
        let meta = currentVisualSlotsMetadata(for: displayedFolderID)
        return LaunchpadVisualSlotMap.build(
            itemIDs: items.map(\.id),
            useCustomPaging: meta.isRootCustomPaging,
            rootPageCapacity: meta.rootPageCapacity,
            customPages: meta.customPages
        )
    }

    func resetReorderVisualSlots(
        to items: [LaunchpadItem],
        displaySignature: AppListSignature? = nil
    ) {
        reorderVisualSlots = buildVisualSlotMap(for: items)
        isReorderAnimationActive = false
        lastVisualSlotsSignature = makeVisualSlotsSignature(
            displaySignature: displaySignature ?? AppListSignature(items: items),
            displayedFolderID: displayedFolderID
        )
    }

    func synchronizeReorderVisualSlots(
        with items: [LaunchpadItem],
        precomputedTargetSlots: [String: Double]? = nil
    ) {
        if reorderVisualSlots.count == items.count,
           items.allSatisfy({ reorderVisualSlots[$0.id] != nil }) {
            return
        }
        lastVisualSlotsSignature = nil
        let targetSlots = precomputedTargetSlots ?? buildVisualSlotMap(for: items)
        let ids = Set(items.map(\.id))
        reorderVisualSlots = reorderVisualSlots.filter { ids.contains($0.key) }
        for (index, item) in items.enumerated() where reorderVisualSlots[item.id] == nil {
            reorderVisualSlots[item.id] = targetSlots[item.id] ?? Double(index)
        }
    }

    /// Replace the visible collection without discarding the current visual
    /// slots. Surviving icons then glide from their old cells to their new
    /// indices instead of snapping after folder membership changes.
    func applyAnimatedLayout(
        _ items: [LaunchpadItem],
        emergingItemIDs: Set<String> = [],
        emergingFrom originSlot: Double? = nil
    ) {
        displayedItems = items
        let signature = AppListSignature(items: items)
        lastDisplaySignature = signature
        lastVisualSlotsSignature = nil
        let targetSlots = buildVisualSlotMap(for: items)
        if let originSlot {
            for id in emergingItemIDs where targetSlots[id] != nil {
                reorderVisualSlots[id] = originSlot
            }
        }
        synchronizeReorderVisualSlots(with: items, precomputedTargetSlots: targetSlots)
        isReorderAnimationActive = items.enumerated().contains { index, item in
            let slot = targetSlots[item.id] ?? Double(index)
            return abs((reorderVisualSlots[item.id] ?? slot) - slot) >= 0.001
        }
        if !isReorderAnimationActive {
            lastVisualSlotsSignature = makeVisualSlotsSignature(
                displaySignature: signature,
                displayedFolderID: displayedFolderID
            )
        } else {
            startDisplayLink()
        }
        needsDisplay = true
    }

    func tickReorderAnimation(dt: CFTimeInterval) {
        guard !reorderVisualSlots.isEmpty else {
            isReorderAnimationActive = false
            return
        }
        if !isReorderAnimationActive,
           visualSlotsMatchCurrentLayout(for: displayedItems, displayedFolderID: displayedFolderID) {
            return
        }

        let targetSlots = buildVisualSlotMap(for: displayedItems)
        let step = 1 - exp(-dt * reorderAnimationRate)
        var active = false
        for (index, item) in displayedItems.enumerated() {
            let target = targetSlots[item.id] ?? Double(index)
            let current = reorderVisualSlots[item.id] ?? target
            let distance = target - current
            if abs(distance) < 0.001 {
                reorderVisualSlots[item.id] = target
            } else {
                reorderVisualSlots[item.id] = current + distance * step
                active = true
            }
        }
        isReorderAnimationActive = active
        if !active {
            lastVisualSlotsSignature = makeVisualSlotsSignature(
                displaySignature: lastDisplaySignature ?? AppListSignature(items: displayedItems),
                displayedFolderID: displayedFolderID
            )
        } else {
            lastVisualSlotsSignature = nil
        }
    }

    func noteDisplayChangeIfNeeded() {
        let target = store.activeDisplayItems
        let targetFolderID = store.isSearching ? nil : store.openedFolderID
        let requestedFolderID: String?
        if let transition = folderTransition {
            requestedFolderID = transition.direction == .opening ? transition.folderID : nil
        } else if let pending = pendingFolderOpen {
            requestedFolderID = pending.folderID
        } else if pendingDisplayItems != nil {
            requestedFolderID = pendingDisplayFolderID
        } else {
            requestedFolderID = displayedFolderID
        }
        guard requestedFolderID != targetFolderID
                || lastDisplaySignature?.matches(target) != true else { return }
        let signature = AppListSignature(items: target)
        lastDisplaySignature = signature

        if displayedItems.isEmpty {
            displayedItems = target
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            pendingDisplayItems = nil
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
            return
        }

        if tryBeginFolderTransition(to: target, signature: signature) {
            return
        }
        if folderTransition != nil {
            finishFolderTransition()
            if lastDisplaySignature?.matches(target) == true {
                return
            }
        }
        if displayedFolderID == targetFolderID, signature.matches(displayedItems) {
            pendingDisplayItems = nil
            return
        }

        // An automatic-sort change on the infinite canvas contains the same
        // icons in a different order. Reuse their existing textures and move
        // their visual slots directly. Running this through the generic
        // fade/prewarm/prune transition delayed the reorder and could reveal
        // transient blank icons in lazy-texture mode.
        if GridLayoutPreset.current.isInfiniteCanvas,
           contentTransitionPhase == .idle,
           displayedFolderID == targetFolderID,
           displayedItems.count == target.count,
           Set(displayedItems.map(\.id)) == Set(target.map(\.id)) {
            if reorderVisualSlots.isEmpty {
                resetReorderVisualSlots(to: displayedItems)
            }
            pendingDisplayItems = nil
            applyAnimatedLayout(target)
            return
        }

        pendingDisplayItems = target
        pendingDisplayFolderID = targetFolderID
        switch contentTransitionPhase {
        case .idle:
            frozenPageOffset = currentPageOffset
            contentTransitionPhase = .fadingOut
            contentTransitionStart = CACurrentMediaTime()
            contentTransitionAlpha = 1
            startDisplayLink()
        case .fadingOut:
            break
        case .fadingIn:
            frozenPageOffset = currentPageOffset
            let already = 1 - CGFloat(contentTransitionAlpha)
            contentTransitionPhase = .fadingOut
            contentTransitionStart = CACurrentMediaTime()
                - contentTransitionHalfDuration * already
            startDisplayLink()
        }
        // Kick low-memory baking for the incoming list (search/folder) during fade-out
        // so icons are ready when the new grid fades in.
        if IconRenderQuality.current.usesLazyTextureLoading {
            resourcePrewarmSignature = nil
            lastTextureWindowPage = -1
            isResourcePrewarmingPaused = false
            scheduleLazyResourcePrewarming(
                around: max(0, Int(store.pageOffset.rounded())),
                prune: false
            )
        }
    }

    func tickContentTransition(now: CFTimeInterval) {
        guard contentTransitionPhase != .idle else { return }
        let t = CGFloat((now - contentTransitionStart) / contentTransitionHalfDuration)
        switch contentTransitionPhase {
        case .idle:
            break
        case .fadingOut:
            contentTransitionAlpha = Float(1 - smoothstep(t))
            if t >= 1 {
                let wasDisplayingFolder = displayedFolderID != nil
                displayedItems = pendingDisplayItems ?? store.activeDisplayItems
                displayedFolderID = store.isSearching ? nil : store.openedFolderID
                if wasDisplayingFolder && store.openedFolderID == nil {
                    if GridLayoutPreset.current.isInfiniteCanvas, let snapshot = lastFolderSource {
                        let rootItems = store.isSearching ? store.launchpadItems : displayedItems
                        restoreRootCanvas(snapshot, items: rootItems)
                    }
                    lastFolderSource = nil
                }
                resetReorderVisualSlots(to: displayedItems)
                pendingDisplayItems = nil
                currentPageOffset = store.pageOffset
                frozenPageOffset = store.pageOffset
                contentTransitionPhase = .fadingIn
                contentTransitionStart = now
                contentTransitionAlpha = 0
                // Search / folder swaps change the visible app set. Refresh the
                // low-memory texture window immediately or results stay blank.
                if IconRenderQuality.current.usesLazyTextureLoading {
                    resourcePrewarmSignature = nil
                    lastTextureWindowPage = -1
                    isResourcePrewarmingPaused = false
                    scheduleLazyResourcePrewarming(
                        around: max(0, Int(store.pageOffset.rounded())),
                        prune: true
                    )
                }
            }
        case .fadingIn:
            contentTransitionAlpha = Float(smoothstep(t))
            if t >= 1 {
                contentTransitionAlpha = 1
                contentTransitionPhase = .idle
                if displayedFolderID != (store.isSearching ? nil : store.openedFolderID)
                    || lastDisplaySignature?.matches(displayedItems) != true {
                    lastDisplaySignature = nil
                    noteDisplayChangeIfNeeded()
                }
            }
        }
    }

    // MARK: Folder open / close morph

    /// Intercept a root ↔ folder swap and play the iOS-style expand instead of
    /// the generic fade. Search and reduced-motion still use the fade.
    func tryBeginFolderTransition(
        to target: [LaunchpadItem],
        signature: AppListSignature
    ) -> Bool {
        guard store.isPresented,
              store.layoutMode.isUser,
              !store.isSearching,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return false
        }

        let nextFolderID = store.openedFolderID

        // 1. If an active transition is already in progress, handle interruption/reversal:
        if var active = folderTransition {
            if nextFolderID == nil {
                // Requested to close folder while transition is running
                if active.direction == .closing {
                    return true
                }
                reverseFolderTransition(&active, to: .closing)
                active.rootItems = target
                folderTransition = active
                startDisplayLink()
                needsDisplay = true
                lastDisplaySignature = signature
                return true
            } else if nextFolderID == active.folderID {
                // Requested to reopen the same folder while transition is running
                if active.direction == .opening {
                    return true
                }
                reverseFolderTransition(&active, to: .opening)
                folderTransition = active
                startDisplayLink()
                needsDisplay = true
                lastDisplaySignature = signature
                return true
            } else {
                // Switching to a different folder: finish current transition cleanly first
                finishFolderTransition()
            }
        }

        if let pending = pendingFolderOpen {
            if nextFolderID == nil {
                folderTransitionGeneration &+= 1
                pendingFolderOpen = nil
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
                lastFolderSource = nil
                folderDrawableProvider.invalidate()
                folderCoordinator?.dismissFolderDepthBackdrop()
                lastDisplaySignature = signature
                return true
            } else if nextFolderID == pending.folderID {
                if signature != pending.signature {
                    pendingFolderOpen = PendingFolderOpen(
                        folderID: pending.folderID,
                        target: target,
                        signature: signature,
                        rootItems: pending.rootItems,
                        rootPageOffset: pending.rootPageOffset,
                        canvasScale: pending.canvasScale,
                        canvasPan: pending.canvasPan,
                        canvasAdaptive: pending.canvasAdaptive,
                        source: pending.source
                    )
                }
                return true
            } else {
                pendingFolderOpen = nil
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
            }
        }

        if nextFolderID == displayedFolderID {
            return false
        }

        if let nextFolderID, displayedFolderID == nil {
            if IconRenderQuality.current == .quality,
               folderCoordinator?.isDepthBackdropActive != true,
               folderCoordinator?.isDepthBackdropFailed != true {
                prepareAndBakeFolderBackdrop(folderID: nextFolderID, target: target, signature: signature)
                lastDisplaySignature = signature
                return true
            }
            if beginFolderOpenTransition(folderID: nextFolderID, target: target) {
                lastDisplaySignature = signature
                return true
            }
            return false
        }

        if nextFolderID == nil, let previous = displayedFolderID {
            if beginFolderCloseTransition(folderID: previous, target: target) {
                lastDisplaySignature = signature
                return true
            }
        }
        return false
    }

    func prepareAndBakeFolderBackdrop(
        folderID: String,
        target: [LaunchpadItem],
        signature: AppListSignature
    ) {
        let rootItems = displayedItems
        let rootPageOffset = currentPageOffset
        let rootCanvasScale = canvasScale
        let rootCanvasPan = canvasPan
        let rootCanvasAdaptive = canvasStateUsesAdaptiveLayout
        let source = folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            useVisualSlots: true
        )
        frozenPageOffset = rootPageOffset
        if let source {
            lastFolderSource = FolderSourceSnapshot(
                folderID: folderID,
                center: source.center,
                size: source.size,
                rootPageOffset: rootPageOffset,
                canvasScale: rootCanvasScale,
                canvasPan: rootCanvasPan,
                canvasAdaptive: rootCanvasAdaptive,
                boundsSize: bounds.size
            )
        }
        pendingFolderOpen = PendingFolderOpen(
            folderID: folderID,
            target: target,
            signature: signature,
            rootItems: rootItems,
            rootPageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            source: source
        )
        folderCoordinator?.updateFolderTitleTransition(nil)
        prepareFolderTransitionResources(folderID: folderID, folderItems: target, prewarmItems: target)
        if let surface = layer as? CAMetalLayer {
            folderDrawableProvider.prefetch(from: surface)
        }
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        folderCoordinator?.bakeFolderTransitionBackdrop(
            folderID: folderID,
            generation: folderTransitionGeneration,
            rootItems: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive
        )
        startDisplayLink()
    }

    func handleBackdropReady(isReady: Bool) {
        if let pending = pendingFolderOpen {
            pendingFolderOpen = nil
            if store.openedFolderID == pending.folderID {
                if !beginFolderOpenTransition(
                    folderID: pending.folderID,
                    target: pending.target,
                    pendingSnapshot: pending
                ) {
                    finishFolderTransition()
                    folderCoordinator?.updateFolderTitleTransition(nil)
                    if isReady {
                        folderCoordinator?.updateFolderTransitionProgress(1.0)
                    }
                }
            } else {
                currentPageOffset = pending.rootPageOffset
                frozenPageOffset = pending.rootPageOffset
                if store.openedFolderID == nil {
                    lastFolderSource = nil
                }
                // The folder closed (or changed) while its depth bake was in
                // flight. Do not leave the completed depth surface behind.
                if isReady {
                    folderCoordinator?.dismissFolderDepthBackdrop()
                }
            }
        }
        startDisplayLink()
        needsDisplay = true
    }

    @discardableResult
    func beginFolderOpenTransition(
        folderID: String,
        target: [LaunchpadItem],
        pendingSnapshot: PendingFolderOpen? = nil
    ) -> Bool {
        if var active = folderTransition, active.folderID == folderID {
            reverseFolderTransition(&active, to: .opening)
            folderTransition = active
            startDisplayLink()
            needsDisplay = true
            return true
        }

        let rootItems = pendingSnapshot?.rootItems ?? displayedItems
        let rootPageOffset = pendingSnapshot?.rootPageOffset ?? currentPageOffset
        let rootCanvasScale = pendingSnapshot?.canvasScale ?? canvasScale
        let rootCanvasPan = pendingSnapshot?.canvasPan ?? canvasPan
        let rootCanvasAdaptive = pendingSnapshot?.canvasAdaptive ?? canvasStateUsesAdaptiveLayout
        let source = pendingSnapshot?.source ?? folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            useVisualSlots: true
        )
        guard let source else { return false }
        folderCoordinator?.updateFolderTitleTransition(nil)

        lastFolderSource = FolderSourceSnapshot(
            folderID: folderID,
            center: source.center,
            size: source.size,
            rootPageOffset: rootPageOffset,
            canvasScale: rootCanvasScale,
            canvasPan: rootCanvasPan,
            canvasAdaptive: rootCanvasAdaptive,
            boundsSize: bounds.size
        )
        frozenPageOffset = rootPageOffset
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        pendingDisplayItems = nil
        hasDrawnFolderFrame = false
        isFolderCloseInputLocked = false
        isMouseDownSwallowedDuringLock = false
        isRightMouseDownSwallowedDuringLock = false
        settlingFolderPreviewSeeds = nil
        folderTransition = FolderTransition(
            direction: .opening,
            folderID: folderID,
            sourceCenter: source.center,
            sourceSize: source.size,
            rootItems: rootItems,
            folderItems: target,
            rootPageOffset: rootPageOffset,
            folderPageOffset: 0,
            rootCanvasScale: rootCanvasScale,
            rootCanvasPan: rootCanvasPan,
            rootCanvasAdaptive: rootCanvasAdaptive,
            startTime: 0,
            duration: folderOpenDuration,
            startProgress: 0,
            targetProgress: 1,
            progress: 0,
            attemptsBackgroundMotionComposite: IconRenderQuality.current != .quality,
            refreshesBackgroundPlatesBeforeComposite:
                isSharedRootDocumentActive || hasPendingSharedRootHandoff
        )
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        prepareFolderTransitionResources(folderID: folderID, folderItems: target, prewarmItems: target)
        store.setFolderTransitionActive(true)
        if IconRenderQuality.current == .quality,
           folderCoordinator?.isDepthBackdropActive != true,
           folderCoordinator?.isDepthBackdropBaking != true {
            folderCoordinator?.bakeFolderTransitionBackdrop(
                folderID: folderID,
                generation: folderTransitionGeneration,
                rootItems: rootItems,
                pageOffset: rootPageOffset,
                canvasScale: rootCanvasScale,
                canvasPan: rootCanvasPan,
                canvasAdaptive: rootCanvasAdaptive
            )
        }
        startDisplayLink()
        needsDisplay = true
        return true
    }

    @discardableResult
    func beginFolderCloseTransition(
        folderID: String,
        target: [LaunchpadItem]
    ) -> Bool {
        if var active = folderTransition, active.folderID == folderID {
            reverseFolderTransition(&active, to: .closing)
            active.rootItems = target
            folderTransition = active
            startDisplayLink()
            needsDisplay = true
            return true
        }

        let source = resolvedFolderSource(folderID: folderID, rootItems: target)
        guard let source else { return false }

        frozenPageOffset = currentPageOffset
        contentTransitionPhase = .idle
        contentTransitionAlpha = 1
        pendingDisplayItems = nil
        hasDrawnFolderFrame = false
        isFolderCloseInputLocked = true
        settlingFolderPreviewSeeds = nil
        folderTransition = FolderTransition(
            direction: .closing,
            folderID: folderID,
            sourceCenter: source.center,
            sourceSize: source.size,
            rootItems: target,
            folderItems: displayedItems,
            rootPageOffset: source.pageOffset,
            folderPageOffset: store.lastClosedFolderPageOffset ?? currentPageOffset,
            rootCanvasScale: source.canvasScale,
            rootCanvasPan: source.canvasPan,
            rootCanvasAdaptive: source.canvasAdaptive,
            startTime: 0,
            duration: folderCloseDuration,
            startProgress: 1,
            targetProgress: 0,
            progress: 1,
            attemptsBackgroundMotionComposite: IconRenderQuality.current != .quality
        )
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        prepareFolderTransitionResources(folderID: folderID, folderItems: displayedItems, prewarmItems: target)
        store.setFolderTransitionActive(true)
        startDisplayLink()
        needsDisplay = true
        return true
    }

    func reverseFolderTransition(
        _ transition: inout FolderTransition,
        to direction: FolderTransition.Direction
    ) {
        guard transition.direction != direction else { return }
        folderTransitionGeneration &+= 1
        disarmFolderTransitionPresentationGate()
        transition.direction = direction
        if direction == .closing {
            isFolderCloseInputLocked = true
        } else {
            isFolderCloseInputLocked = false
            isMouseDownSwallowedDuringLock = false
            isRightMouseDownSwallowedDuringLock = false
        }
        let now = CACurrentMediaTime()
        let currentP = transition.progress
        transition.startProgress = currentP
        transition.targetProgress = direction == .opening ? 1 : 0

        let totalDistance = abs(transition.targetProgress - transition.startProgress)
        let baseDuration = direction == .opening ? folderOpenDuration : folderCloseDuration
        transition.duration = max(0.12, baseDuration * Double(totalDistance))
        transition.startTime = now
        transition.hasDrawnSettledFrame = false
        transition.settledWaitStartTime = nil
    }

    func appInfo(forID id: String) -> AppInfo? {
        store.app(withID: id) ?? iconTextures.app(forID: id)
    }

    func prepareFolderTransitionResources(
        folderID: String,
        folderItems: [LaunchpadItem],
        prewarmItems: [LaunchpadItem]
    ) {
        var previewApps: [AppInfo] = []
        for item in folderItems.prefix(FolderPreviewLayout.capacity) {
            if case .app(let app) = item {
                previewApps.append(app)
            }
        }
        let appName = effectiveAppearance.name.rawValue
        let nativePreviewMap = folderCoordinator?.lookupFolderPreviewImages(for: folderID)
        var retainedImages: [CGImage] = []
        var retainedMap: [String: CGImage] = [:]
        for app in previewApps {
            if let img = nativePreviewMap?[app.id]
                ?? AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: appName, allowFallback: true) {
                retainedImages.append(img)
                retainedMap[app.id] = img
            } else {
                AppIconImageProvider.shared.prepare(app: app)
                if let img = AppIconImageProvider.shared.cachedCGImage(for: app, appearanceName: appName, allowFallback: true) {
                    retainedImages.append(img)
                    retainedMap[app.id] = img
                }
            }
        }
        if var transition = folderTransition {
            transition.retainedPreviewImages = retainedImages
            transition.retainedPreviewImagesByAppID = retainedMap
            folderTransition = transition
        }

        guard IconRenderQuality.current.usesLazyTextureLoading else { return }
        resourcePrewarmSignature = nil
        lastTextureWindowPage = -1
        isResourcePrewarmingPaused = false
        let appIDs = Set(prewarmItems.compactMap { item -> String? in
            if case .app(let app) = item { return app.id }
            return nil
        })
        iconTextures.expandAllowedAppIDs(appIDs)
        scheduleLazyResourcePrewarming(
            around: max(0, Int(store.pageOffset.rounded())),
            prune: false
        )
    }

    private func folderTransitionRootBackgroundPlates(
        for transition: FolderTransition,
        now: CFTimeInterval
    ) -> [FolderPlateModel] {
        let layoutPreset = GridLayoutPreset.current
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        let rootCapacity = metrics.verticalGrid?.pageCapacity
            ?? (layoutPreset.columns * layoutPreset.exportedRows(itemCount: transition.rootItems.count))
        var style = GridDrawStyle(
            recedeTowardCenter: 1,
            extraAlpha: 1,
            extraIconScale: 1,
            suppressPerIconMotion: true,
            hiddenIDs: [transition.folderID],
            hideLabels: true,
            overridePageCapacity: rootCapacity,
            onlyFolderPlates: true
        )
        if layoutPreset.isInfiniteCanvas {
            style.restCanvas = (
                InfiniteCanvasMetrics(
                    size: bounds.size,
                    itemCount: transition.rootItems.count,
                    adaptsToItemCount: transition.rootCanvasAdaptive,
                    maximumScale: layoutPreset.infiniteCanvasMaximumScale,
                    safeInsets: store.safeInsets
                ),
                transition.rootCanvasScale,
                transition.rootCanvasPan
            )
        }

        var iconDrawTextures: [MTLTexture] = []
        var iconDrawNextTextures: [MTLTexture] = []
        var iconSprites: [SpriteInstance] = []
        var labelsBySheet: [[SpriteInstance]] = []
        var plates: [FolderPlateModel] = []
        let viewport = CGRect(origin: .zero, size: bounds.size)
        _ = buildGrid(
            items: transition.rootItems,
            pageOffset: transition.rootPageOffset,
            alphaScale: 1,
            now: now,
            metrics: metrics,
            midX: bounds.midX,
            midY: bounds.midY,
            iconDrawTextures: &iconDrawTextures,
            iconDrawNextTextures: &iconDrawNextTextures,
            iconSprites: &iconSprites,
            labelsBySheet: &labelsBySheet,
            folderPlates: &plates,
            style: style
        )
        return plates.filter { plate in
            !plate.id.hasPrefix("opened-folder")
                && !plate.isIsolated
                && plate.id != transition.folderID
                && plate.previewVisible
                && plate.rect.width >= 1
                && plate.rect.height >= 1
                && plate.alpha > 0.005
                && plate.rect.insetBy(dx: -32, dy: -32).intersects(viewport)
        }
    }

    func prepareFolderTransitionBackgroundCompositeIfNeeded(
        now: CFTimeInterval
    ) {
        guard var transition = folderTransition else { return }
        let quality = IconRenderQuality.current
        if folderCoordinator?.hasMotionComposite == true {
            if quality != .quality {
                transition.attemptsBackgroundMotionComposite = true
                transition.didAttemptBackgroundMotionComposite = true
                transition.usesBackgroundMotionComposite = true
                folderTransition = transition
            }
            return
        }

        let usesDepthBackedQualityClose = quality == .quality
            && transition.direction == .closing
            && folderCoordinator?.isDepthBackdropActive == true
        guard (quality != .quality || usesDepthBackedQualityClose),
              !transition.didAttemptBackgroundMotionComposite else {
            return
        }
        let local = min(max(transition.progress, 0), 1)
        let shouldPrepare = switch transition.direction {
        case .opening:
            local < 0.22
        case .closing:
            local >= 0.22
        }
        guard shouldPrepare else { return }

        transition.attemptsBackgroundMotionComposite = true
        transition.didAttemptBackgroundMotionComposite = true
        folderTransition = transition

        let plates = folderTransitionRootBackgroundPlates(for: transition, now: now)
        _ = folderCoordinator?.updateScrolledFolderPlates(
            plates,
            backdropAlpha: 0,
            pageOffset: transition.rootPageOffset
        )
        let began = folderCoordinator?.beginFolderMotionComposite(
            excluding: transition.folderID
        ) ?? false
        transition.usesBackgroundMotionComposite = began
        folderTransition = transition
        if began {
            folderCoordinator?.updateFolderTransitionProgress(local)
        }
    }

    @discardableResult
    func tickFolderTransition(now: CFTimeInterval) -> Bool {
        guard var transition = folderTransition else { return false }
        if transition.attemptsBackgroundMotionComposite {
            let hasComposite = folderCoordinator?.hasMotionComposite == true
            transition.usesBackgroundMotionComposite = hasComposite
        }

        if transition.startTime <= 0 {
            transition.startTime = now
        }
        let elapsed = max(0, now - transition.startTime)
        let raw = CGFloat(elapsed / max(transition.duration, 0.001))
        let clamped = min(max(raw, 0), 1)
        let eased = folderOpenEase(clamped)
        transition.progress = transition.startProgress + (transition.targetProgress - transition.startProgress) * eased

        if IconRenderQuality.current == .quality,
           !(store.isHalfScreenMode && !hasDrawnFolderFrame) {
            // Half-screen reveals the depth surface in the same transaction as
            // the first morph drawable (see renderFrame), not on this tick.
            folderCoordinator?.updateFolderTransitionProgress(transition.progress)
        } else if transition.usesBackgroundMotionComposite,
                  folderCoordinator?.hasMotionComposite == true {
            folderCoordinator?.updateFolderTransitionProgress(transition.progress)
        }
        var reachedSettledFrameProgress = false
        if raw >= 1 {
            transition.progress = transition.targetProgress
            // Draw one settled morph frame that matches the destination grid,
            // then swap on the next tick. Switching on this frame made icons
            // flash as they jumped from the interpolator onto buildGrid.
            if transition.hasDrawnSettledFrame {
                if transition.settledWaitStartTime == nil {
                    transition.settledWaitStartTime = now
                }
                if evaluateSettledFolderTransition(transition, now: now).shouldFinish {
                    finishFolderTransition()
                    return false
                }
            } else {
                reachedSettledFrameProgress = true
            }
        }
        folderTransition = transition
        startDisplayLink()
        return reachedSettledFrameProgress
    }

    func evaluateSettledFolderTransition(
        _ transition: FolderTransition,
        now: CFTimeInterval
    ) -> FolderTransitionSettleOutcome {
        guard transition.hasDrawnSettledFrame else {
            return .waitForSettledFrame
        }
        let previewsReady: Bool
        if transition.direction == .closing {
            previewsReady = folderCoordinator?.areClosingFolderPreviewsReady(for: transition.folderID) ?? true
        } else {
            previewsReady = true
        }
        let waited = transition.settledWaitStartTime.map { max(0, now - $0) } ?? 0
        return FolderTransitionSettlePolicy.evaluate(
            direction: transition.direction,
            hasDrawnSettledFrame: transition.hasDrawnSettledFrame,
            previewsReady: previewsReady,
            waitedDuration: waited
        )
    }

    func finishFolderTransition() {
        // Drop any stale native title state. The same render pass (or the
        // next one) rebuilds the destination title from buildGrid; callers
        // that abandon a transition outside a draw clear the view explicitly.
        currentFolderTitleState = nil
        let open = store.openedFolderID != nil && !store.isSearching
        if !open, let transition = folderTransition, transition.direction == .closing {
            var seeds = transition.retainedPreviewImagesByAppID
            if let foregroundSeeds = folderCoordinator?.lookupForegroundFolderPreviewImages(for: transition.folderID) {
                seeds.merge(foregroundSeeds) { current, _ in current }
            }
            settlingFolderPreviewSeeds = seeds.isEmpty ? nil : (folderID: transition.folderID, images: seeds)
        } else {
            settlingFolderPreviewSeeds = nil
        }
        let items = store.activeDisplayItems
        displayedItems = items
        displayedFolderID = open ? store.openedFolderID : nil
        lastDisplaySignature = AppListSignature(items: items)
        resetReorderVisualSlots(to: items)
        currentPageOffset = store.pageOffset
        frozenPageOffset = store.pageOffset
        if GridLayoutPreset.current.isInfiniteCanvas {
            if open {
                applyFolderOpenCanvas(itemCount: items.count)
            } else if let snapshot = lastFolderSource {
                restoreRootCanvas(snapshot)
            }
        }
        if !open {
            lastFolderSource = nil
        }
        folderTransition = nil
        pendingFolderOpen = nil
        let keepsQualityDepthComposite = open
            && IconRenderQuality.current == .quality
            && folderCoordinator?.isDepthBackdropActive == true
        pendingFolderMotionCompositeEnd =
            folderCoordinator?.hasMotionComposite == true && !keepsQualityDepthComposite
        store.setFolderTransitionActive(false)
        pendingFolderTransitionEnd = true
        pendingFolderTransitionGeneration = folderTransitionGeneration
        folderTransitionPresentationGate.arm(
            generation: folderTransitionGeneration,
            requiresRootFrame: !open
        )
        if !open {
            isFolderCloseInputLocked = true
            scheduleFolderCloseSettleWatchdog(generation: folderTransitionGeneration)
        } else {
            isFolderCloseInputLocked = false
            isMouseDownSwallowedDuringLock = false
            isRightMouseDownSwallowedDuringLock = false
        }
        // Morph drawing does not record lazy-reveal misses. Drop any that
        // arrived mid-flight so the settled grid does not fade the same icons
        // in again and flash after they reach full size.
        for item in items {
            iconsMissingTexture.remove(item.id)
            iconRevealStartedAt.removeValue(forKey: item.id)
        }
        if lastDisplaySignature?.matches(store.activeDisplayItems) != true {
            lastDisplaySignature = nil
            noteDisplayChangeIfNeeded()
        }
        if let pending = pendingAppearanceChange {
            pendingAppearanceChange = nil
            handleEffectiveAppearanceChange(pending)
        }
    }

    func disarmFolderTransitionPresentationGate() {
        folderTransitionPresentationGate.disarm()
        folderCloseRetry.cancel()
    }

    func scheduleFolderCloseSettleWatchdog(generation: UInt64) {
        folderCloseRetry.startIfNeeded(while: { [weak self] in
            guard let self else { return false }
            return self.folderTransitionPresentationGate.shouldContinuePresentationRetry(
                expectedGeneration: generation,
                currentGeneration: self.folderTransitionGeneration,
                hasPendingTransitionEnd: self.pendingFolderTransitionEnd,
                isInputLocked: self.isFolderCloseInputLocked,
                isWindowPresented: self.store.isPresented,
                isWindowVisible: self.window?.isVisible == true
            )
        }, redraw: { [weak self] in
            guard let self else { return }
            self.needsDisplay = true
            self.startDisplayLink()
        })
    }

    func syncFolderDepthBackdropIfNeeded() {
        guard store.isPresented,
              IconRenderQuality.current == .quality,
              let folderID = store.openedFolderID,
              !store.isSearching,
              folderTransition == nil,
              pendingFolderOpen == nil,
              folderCoordinator?.isDepthBackdropBaking != true,
              folderCoordinator?.isDepthBackdropFailed != true else {
            return
        }
        let rootItems = store.displayItems
        let rootPageOffset = lastFolderSource?.rootPageOffset ?? (store.usesVerticalGrid ? store.pageOffset : Double(store.currentPage))
        let scale = lastFolderSource?.canvasScale ?? canvasScale
        let pan = lastFolderSource?.canvasPan ?? canvasPan
        let adaptive = lastFolderSource?.canvasAdaptive ?? canvasStateUsesAdaptiveLayout

        folderCoordinator?.bakeFolderTransitionBackdrop(
            folderID: folderID,
            generation: folderTransitionGeneration,
            rootItems: rootItems,
            pageOffset: rootPageOffset,
            canvasScale: scale,
            canvasPan: pan,
            canvasAdaptive: adaptive
        )
        folderCoordinator?.updateFolderTransitionProgress(1.0)
        needsDisplay = true
        startDisplayLink()
    }

    func applyFolderOpenCanvas(itemCount: Int) {
        let metrics = InfiniteCanvasMetrics(
            size: bounds.size,
            itemCount: itemCount,
            adaptsToItemCount: true,
            maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
            safeInsets: store.safeInsets
        )
        let scale = max(metrics.fittedScale, 0.12)
        canvasScale = scale
        canvasPan = .zero
        resetCanvasMotion()
        canvasStatePreset = GridLayoutPreset.current
        canvasStateItemCount = itemCount
        canvasStateSignature = AppListSignature(items: displayedItems)
        canvasStateUsesAdaptiveLayout = true
        canvasStateSize = bounds.size
        canvasZoomAnchor = metrics.viewportCenter
        canvasRippleCenter = metrics.viewportCenter
        canvasRippleReferenceScale = scale
        canvasRippleReferencePan = .zero
        store.setInfiniteCanvasNavigationColumns(metrics.columnCount)
    }

    func restoreRootCanvas(
        _ snapshot: FolderSourceSnapshot,
        items: [LaunchpadItem]? = nil
    ) {
        let resolvedItems = items ?? displayedItems
        canvasScale = snapshot.canvasScale
        canvasPan = snapshot.canvasPan
        resetCanvasMotion()
        canvasStatePreset = GridLayoutPreset.current
        canvasStateItemCount = resolvedItems.count
        canvasStateSignature = AppListSignature(items: resolvedItems)
        canvasStateUsesAdaptiveLayout = snapshot.canvasAdaptive
        canvasStateSize = bounds.size
        store.setInfiniteCanvasNavigationColumns(
            infiniteCanvasMetrics(itemCount: resolvedItems.count).columnCount
        )
    }

    func folderOpenEase(_ t: CGFloat) -> CGFloat {
        let x = min(max(t, 0), 1)
        let inv = 1 - x
        return 1 - inv * inv * inv
    }

    /// Horizontal page-edge fading is a full-screen paging affordance. The
    /// half-screen vertical grid keeps the folder card and title at full alpha
    /// at both ends of the morph so they do not dim and pop against the root.
    static func folderTransitionSourcePageFade(
        isInfiniteCanvas: Bool,
        isHalfScreen: Bool,
        sourceCenterX: CGFloat,
        midX: CGFloat,
        boundsWidth: CGFloat
    ) -> Float {
        if isInfiniteCanvas || isHalfScreen { return 1.0 }
        return Float(max(
            0,
            min(1, 1.15 - abs(sourceCenterX - midX) / max(boundsWidth, 1))
        ))
    }

    func folderMix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    func folderMix(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: folderMix(a.x, b.x, t), y: folderMix(a.y, b.y, t))
    }

    func folderMix(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(
            x: folderMix(a.origin.x, b.origin.x, t),
            y: folderMix(a.origin.y, b.origin.y, t),
            width: folderMix(a.width, b.width, t),
            height: folderMix(a.height, b.height, t)
        )
    }

    func folderIconPresentation(
        folderID: String,
        items: [LaunchpadItem],
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool,
        useVisualSlots: Bool
    ) -> (center: CGPoint, size: CGFloat)? {
        guard let index = items.firstIndex(where: { $0.id == folderID }) else {
            return nil
        }
        let slotIndex = store.rootGridSlotIndex(for: folderID) ?? index
        let visualIndex = useVisualSlots
            ? (reorderVisualSlots[folderID] ?? Double(slotIndex))
            : Double(slotIndex)
        if GridLayoutPreset.current.isInfiniteCanvas {
            let metrics = InfiniteCanvasMetrics(
                size: bounds.size,
                itemCount: items.count,
                adaptsToItemCount: canvasAdaptive,
                maximumScale: GridLayoutPreset.current.infiniteCanvasMaximumScale,
                safeInsets: store.safeInsets
            )
            let center = metrics.screenCenter(
                globalIndex: visualIndex,
                scale: canvasScale,
                pan: canvasPan
            )
            return (center, 128 * canvasScale)
        }
        let metrics = GridMetrics(size: bounds.size, safeInsets: store.safeInsets)
        return (
            metrics.iconCenter(globalIndex: visualIndex, pageOffset: pageOffset),
            metrics.iconSize
        )
    }

    func resolvedFolderSource(
        folderID: String,
        rootItems: [LaunchpadItem]
    ) -> (
        center: CGPoint,
        size: CGFloat,
        pageOffset: Double,
        canvasScale: CGFloat,
        canvasPan: CGPoint,
        canvasAdaptive: Bool
    )? {
        let snapshot = lastFolderSource
        let pageOffset = snapshot?.folderID == folderID
            ? snapshot!.rootPageOffset
            : store.pageOffset
        let canvasScale = snapshot?.folderID == folderID
            ? snapshot!.canvasScale
            : self.canvasScale
        let canvasPan = snapshot?.folderID == folderID
            ? snapshot!.canvasPan
            : self.canvasPan
        let canvasAdaptive = snapshot?.folderID == folderID
            ? snapshot!.canvasAdaptive
            : false
        if let live = folderIconPresentation(
            folderID: folderID,
            items: rootItems,
            pageOffset: pageOffset,
            canvasScale: canvasScale,
            canvasPan: canvasPan,
            canvasAdaptive: canvasAdaptive,
            useVisualSlots: false
        ) {
            return (
                live.center,
                live.size,
                pageOffset,
                canvasScale,
                canvasPan,
                canvasAdaptive
            )
        }
        guard let snapshot, snapshot.folderID == folderID else { return nil }
        let sx = bounds.width / max(snapshot.boundsSize.width, 1)
        let sy = bounds.height / max(snapshot.boundsSize.height, 1)
        return (
            CGPoint(x: snapshot.center.x * sx, y: snapshot.center.y * sy),
            snapshot.size * min(sx, sy),
            snapshot.rootPageOffset,
            snapshot.canvasScale,
            snapshot.canvasPan,
            snapshot.canvasAdaptive
        )
    }

    func folderOpenDestinationLayout(
        itemCount: Int,
        pageOffset: Double = 0
    ) -> (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics) {
        if let cached = cachedFolderDestinationLayout,
           cached.boundsSize == bounds.size,
           cached.safeInsets == store.safeInsets,
           cached.itemCount == itemCount,
           cached.pageOffset == pageOffset {
            return cached.layout
        }
        let cardMetrics = FolderCardMetrics(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: itemCount
        )
        let centers = (0..<itemCount).map {
            cardMetrics.iconCenter(globalIndex: Double($0), pageOffset: pageOffset)
        }
        let layout = (centers, cardMetrics.iconSize, cardMetrics)
        cachedFolderDestinationLayout = CachedFolderDestinationLayout(
            boundsSize: bounds.size,
            safeInsets: store.safeInsets,
            itemCount: itemCount,
            pageOffset: pageOffset,
            layout: layout
        )
        return layout
    }

    func buildFolderTransition(
        alphaScale: Float,
        now: CFTimeInterval,
        metrics: GridMetrics,
        midX: CGFloat,
        midY: CGFloat,
        iconDrawTextures: inout [MTLTexture],
        iconDrawNextTextures: inout [MTLTexture],
        iconSprites: inout [SpriteInstance],
        labelsBySheet: inout [[SpriteInstance]],
        folderPlates: inout [FolderPlateModel]
    ) {
        clippedFolderIconCount = 0
        activeFolderCardMetricsForScissor = nil
        guard let transition = folderTransition else { return }
        let local = min(max(transition.progress, 0), 1)
        let quality = IconRenderQuality.current
        let layoutPreset = GridLayoutPreset.current
        let iconPixelSize = metrics.verticalGrid.map { Int($0.configuration.iconPointSize * quality.rasterScale) }
            ?? layoutPreset.iconPixelSize(for: quality)
        let snapScale = windowScale
        let iconRevisions = CustomIconStore.shared.revisionSnapshot()
        let hasBackdrop = (quality == .quality) && (folderCoordinator?.isDepthBackdropActive ?? false)
        if !hasBackdrop && local < 0.22 {
            let recede = 1 - 0.09 * local
            // Drop the root grid quickly so it does not sit under the flying icons.
            let rootAlpha = Float(max(0, 1 - local / 0.22))
            let rootCapacity = metrics.verticalGrid?.pageCapacity
                ?? (layoutPreset.columns * layoutPreset.exportedRows(itemCount: transition.rootItems.count))
            let refreshesBackgroundPlates =
                transition.refreshesBackgroundPlatesBeforeComposite && !hasDrawnFolderFrame
            var rootStyle = GridDrawStyle(
                recedeTowardCenter: recede,
                extraAlpha: rootAlpha,
                extraIconScale: 1 - 0.05 * local,
                suppressPerIconMotion: true,
                hiddenIDs: [transition.folderID],
                hideLabels: false,
                overridePageCapacity: rootCapacity,
                reusesFolderPresentation: !refreshesBackgroundPlates,
                omitsBackgroundFolderPlates: transition.usesBackgroundMotionComposite
                    && folderCoordinator?.hasMotionComposite == true
            )
            if layoutPreset.isInfiniteCanvas {
                rootStyle.restCanvas = (
                    InfiniteCanvasMetrics(
                        size: bounds.size,
                        itemCount: transition.rootItems.count,
                        adaptsToItemCount: transition.rootCanvasAdaptive,
                        maximumScale: layoutPreset.infiniteCanvasMaximumScale,
                        safeInsets: store.safeInsets
                    ),
                    transition.rootCanvasScale,
                    transition.rootCanvasPan
                )
            }
            _ = buildGrid(
                items: transition.rootItems,
                pageOffset: transition.rootPageOffset,
                alphaScale: alphaScale,
                now: now,
                metrics: metrics,
                midX: midX,
                midY: midY,
                iconDrawTextures: &iconDrawTextures,
                iconDrawNextTextures: &iconDrawNextTextures,
                iconSprites: &iconSprites,
                labelsBySheet: &labelsBySheet,
                folderPlates: &folderPlates,
                style: rootStyle
            )
        }

        let destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics)
        if let cached = transition.destinationLayout {
            destination = cached
        } else {
            let layout = folderOpenDestinationLayout(
                itemCount: transition.folderItems.count,
                pageOffset: transition.folderPageOffset
            )
            folderTransition?.destinationLayout = layout
            destination = layout
        }
        let cardMetrics = destination.cardMetrics
        let cardGeometry = folderTransitionCardGeometry(
            for: transition,
            destination: destination,
            local: local
        )
        let currentCardRect = cardGeometry.rect
        let currentCornerRadius = cardGeometry.cornerRadius

        let sourcePageFade = LaunchpadMetalView.folderTransitionSourcePageFade(
            isInfiniteCanvas: layoutPreset.isInfiniteCanvas,
            isHalfScreen: store.isHalfScreenMode,
            sourceCenterX: transition.sourceCenter.x,
            midX: midX,
            boundsWidth: bounds.width
        )
        let currentFolderFade = Float(1.0 - local) * sourcePageFade + Float(local) * 1.0

        let isAtSourceRest = (local < 0.001)
        let previewMembers = transition.folderItems.prefix(FolderPreviewLayout.capacity).compactMap { item -> AppInfo? in
            if case .app(let app) = item { return app }
            return nil
        }
        folderPlates.append(
            FolderPlateModel(
                id: "opened-folder-" + transition.folderID,
                rect: currentCardRect,
                alpha: alphaScale * currentFolderFade,
                members: previewMembers,
                previewVisible: isAtSourceRest,
                iconSize: 0,
                customCornerRadius: currentCornerRadius
            )
        )

        // Resolve the foreground preview owner from the plate update for this frame.
        let backdropAlpha = Float(local) * 0.28 * alphaScale
        let foregroundOwnedPreviewIDs = folderCoordinator?.updateFolderPlates(folderPlates, backdropAlpha: backdropAlpha) ?? []

        let showLabels = UserDefaults.standard.object(forKey: "showLabels") as? Bool ?? true
        let itemScale = transition.sourceSize / max(metrics.iconSize, 1)
        let startScale = layoutPreset.isInfiniteCanvas
            ? min(itemScale, 1)
            : itemScale
        let targetScale: CGFloat = 1.57
        let currentScale = folderMix(startScale, targetScale, local)
        let formalTitleScale = currentScale / targetScale

        let targetTitleCenter = CGPoint(
            x: cardMetrics.titleRect.midX,
            y: cardMetrics.titleRect.midY
        )

        // Mid-flight title crossfade window: 40% ~ 60%
        let crossfadeT: CGFloat
        if local <= 0.40 {
            crossfadeT = 0
        } else if local >= 0.60 {
            crossfadeT = 1
        } else {
            crossfadeT = (local - 0.40) / 0.20
        }

        let baseTitleAlpha: Float = (showLabels
            ? alphaScale * 0.95
            : alphaScale * Float(local) * 0.95) * currentFolderFade

        let titleCenterX = transition.sourceCenter.x
        let folderTitleLabel = textAtlas.layouts[transition.folderID]
        let labelHeight = folderTitleLabel.map {
            labelsBySheet.indices.contains($0.sheet) ? $0.heightPoints * 0.5 * startScale : 11 * startScale
        } ?? (11 * startScale)
        let sourceLabelCenter = CGPoint(
            x: titleCenterX,
            y: transition.sourceCenter.y + transition.sourceSize * 0.5 + 6 + labelHeight
        )
        let currentCenter = folderMix(sourceLabelCenter, targetTitleCenter, local)

        if let label = folderTitleLabel,
           labelsBySheet.indices.contains(label.sheet) {
            let snapToPixels = local == 0 && abs(currentScale - 1) < 0.001
            let size = snapToPixels
                ? pixelAlignedLabelSize(label)
                : CGSize(
                    width: label.widthPoints * currentScale,
                    height: label.heightPoints * currentScale
                )

            let textureTitleAlpha = baseTitleAlpha * Float(1.0 - crossfadeT)
            if textureTitleAlpha > 0.01 {
                labelsBySheet[label.sheet].append(
                    .label(
                        center: currentCenter,
                        size: size,
                        uv: label.uv,
                        alpha: textureTitleAlpha,
                        snapToPixels: snapToPixels
                    )
                )
            }
        }

        let formalTitleAlpha = baseTitleAlpha * Float(crossfadeT)
        let folderName = store.folder(withID: transition.folderID)?.name ?? ""
        currentFolderTitleState = FolderTitleTransitionState(
            folderID: transition.folderID,
            folderName: folderName,
            center: currentCenter,
            scale: formalTitleScale,
            alpha: CGFloat(formalTitleAlpha),
            targetRect: cardMetrics.titleRect,
            isFullyOpen: false
        )

        let fullUV = SIMD4<Float>(0, 0, 1, 1)
        let miniSize = FolderPreviewLayout.miniSize(in: transition.sourceSize)

        let activePage = max(0, Int(round(transition.folderPageOffset)))
        let pageCapacity = cardMetrics.pageCapacity
        let pageStartIndex = activePage * pageCapacity
        let pageEndIndex = min(transition.folderItems.count, pageStartIndex + pageCapacity)

        if pageStartIndex < pageEndIndex {
            for index in pageStartIndex..<pageEndIndex {
                let item = transition.folderItems[index]
                guard case .app(let app) = item else { continue }
                let isPreviewIcon = (activePage == 0 && index < FolderPreviewLayout.capacity)

                if isPreviewIcon && foregroundOwnedPreviewIDs.contains(app.id) {
                    // The foreground plate owns this preview slot for the current frame.
                    continue
                }

                // Tail-end culling: non-preview icons fade out quickly when collapsing
                // and should not draw once clustered near the collapsed center.
                guard let pose = folderTransitionItemPose(
                    index: index,
                    local: local,
                    transition: transition,
                    destination: destination,
                    activePage: activePage,
                    miniSize: miniSize,
                    midX: midX,
                    midY: midY,
                    snapScale: snapScale
                ) else {
                    continue
                }
                let iconAlpha: CGFloat = isPreviewIcon
                    ? 1.0
                    : min(1.0, (local - 0.20) / 0.80)
                let center = pose.center
                let size = pose.size
                let iconSlice = iconTextures.cachedTexture(
                    for: app,
                    quality: quality,
                    pixelSize: iconPixelSize,
                    iconRevision: iconRevisions.revision(
                        for: app.id,
                        bundleIdentifier: app.bundleIdentifier
                    )
                )
                let iconAlphaScale: Float = isPreviewIcon ? currentFolderFade : 1.0
                let drawnAlpha = alphaScale * Float(iconAlpha) * iconAlphaScale
                if let iconSlice, drawnAlpha > 0.01 {
                    iconDrawTextures.append(iconSlice.texture)
                    iconDrawNextTextures.append(iconSlice.texture)
                    let iconKind: Float = (isPreviewIcon && local < 0.35) ? 3 : 1
                    let snapToPixels = isPreviewIcon && local < 0.1
                    iconSprites.append(
                        SpriteInstance(
                            centerSize: SIMD4(Float(center.x), Float(center.y), Float(size), Float(size)),
                            uvRect: fullUV,
                            kindAlpha: SIMD4(iconKind, drawnAlpha, snapToPixels ? 1 : 0, 0),
                            textureSlices: SIMD4(iconSlice.slice, iconSlice.slice, 0, 0)
                        )
                    )
                }
                let labelFade = max(0, min(1, (local - 0.55) / 0.45))
                if showLabels,
                   labelFade > 0.02,
                   let label = textAtlas.layouts[app.id],
                   labelsBySheet.indices.contains(label.sheet) {
                    let lc = CGPoint(
                        x: center.x,
                        y: center.y + size * 0.5 + 6 + label.heightPoints * 0.5
                    )
                    labelsBySheet[label.sheet].append(
                        .label(
                            center: lc,
                            size: CGSize(
                                width: label.widthPoints,
                                height: label.heightPoints
                            ),
                            uv: label.uv,
                            alpha: drawnAlpha * Float(labelFade) * 0.95,
                            snapToPixels: false
                        )
                    )
                }
            }
        }

        let previewCount = min(FolderPreviewLayout.capacity, transition.folderItems.count)
        let firstSupplementalPreview = activePage == 0 ? min(pageEndIndex, previewCount) : 0
        if firstSupplementalPreview < previewCount {
            let previewProgress = Float(max(0, min(1, (0.5 - local) / 0.5)))
            if previewProgress > 0.005 {
                for index in firstSupplementalPreview..<previewCount {
                    let item = transition.folderItems[index]
                    guard case .app(let app) = item else { continue }
                    guard !foregroundOwnedPreviewIDs.contains(app.id) else { continue }
                    let geometry = folderPreviewMiniGeometry(
                        index: index,
                        transition: transition,
                        miniSize: miniSize,
                        snapScale: snapScale
                    )
                    let drawnAlpha = alphaScale * previewProgress * currentFolderFade
                    let iconSlice = iconTextures.cachedTexture(
                        for: app,
                        quality: quality,
                        pixelSize: iconPixelSize,
                        iconRevision: iconRevisions.revision(
                            for: app.id,
                            bundleIdentifier: app.bundleIdentifier
                        )
                    )
                    if let iconSlice, drawnAlpha > 0.002 {
                        iconDrawTextures.append(iconSlice.texture)
                        iconDrawNextTextures.append(iconSlice.texture)
                        iconSprites.append(
                            SpriteInstance(
                                centerSize: SIMD4(Float(geometry.center.x), Float(geometry.center.y), Float(geometry.size), Float(geometry.size)),
                                uvRect: fullUV,
                                kindAlpha: SIMD4(local < 0.35 ? 3 : 1, drawnAlpha, local < 0.1 ? 1 : 0, 0),
                                textureSlices: SIMD4(iconSlice.slice, iconSlice.slice, 0, 0)
                            )
                        )
                    }
                }
            }
        }
    }


    func folderTransitionCardGeometry(
        for transition: FolderTransition,
        destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics),
        local: CGFloat
    ) -> (rect: CGRect, cornerRadius: CGFloat) {
        let padSize = transition.sourceSize * 0.8125
        let sourcePadRect = CGRect(
            x: transition.sourceCenter.x - padSize * 0.5,
            y: transition.sourceCenter.y - padSize * 0.5,
            width: padSize,
            height: padSize
        )
        let sourceCornerRadius = padSize * 0.225
        return (
            rect: folderMix(sourcePadRect, destination.cardMetrics.cardRect, local),
            cornerRadius: folderMix(sourceCornerRadius, destination.cardMetrics.cardCornerRadius, local)
        )
    }

    func folderPreviewMiniGeometry(
        index: Int,
        transition: FolderTransition,
        miniSize: CGFloat,
        snapScale: CGFloat?
    ) -> (center: CGPoint, size: CGFloat) {
        let rawCenter = FolderPreviewLayout.miniCenter(
            index: index,
            folderCenter: transition.sourceCenter,
            folderSize: transition.sourceSize,
            yIncreasesDown: true
        )
        guard let scale = snapScale else {
            return (rawCenter, miniSize)
        }
        let originX = ((rawCenter.x - miniSize * 0.5) * scale).rounded() / scale
        let originY = ((rawCenter.y - miniSize * 0.5) * scale).rounded() / scale
        let snappedSize = (miniSize * scale).rounded() / scale
        return (CGPoint(x: originX + snappedSize * 0.5, y: originY + snappedSize * 0.5), snappedSize)
    }

    func folderTransitionItemPose(
        index: Int,
        local: CGFloat,
        transition: FolderTransition,
        destination: (centers: [CGPoint], iconSize: CGFloat, cardMetrics: FolderCardMetrics),
        activePage: Int,
        miniSize: CGFloat,
        midX: CGFloat,
        midY: CGFloat,
        snapScale: CGFloat?
    ) -> (center: CGPoint, size: CGFloat)? {
        let isPreviewIcon = (activePage == 0 && index < FolderPreviewLayout.capacity)
        if !isPreviewIcon, local <= 0.20 {
            return nil
        }
        let destCenter = destination.centers.indices.contains(index)
            ? destination.centers[index]
            : CGPoint(x: midX, y: midY)
        let fromCenter: CGPoint
        let fromSize: CGFloat
        if isPreviewIcon {
            (fromCenter, fromSize) = folderPreviewMiniGeometry(
                index: index,
                transition: transition,
                miniSize: miniSize,
                snapScale: snapScale
            )
        } else {
            fromCenter = transition.sourceCenter
            fromSize = destination.iconSize * 0.18
        }
        return (
            center: folderMix(fromCenter, destCenter, local),
            size: folderMix(fromSize, destination.iconSize, local)
        )
    }

}
