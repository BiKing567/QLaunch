import AppKit
import Metal
import QLaunchpadCore

extension LaunchpadMetalView {
    func visiblePageAppInfos(
        items explicitItems: [LaunchpadItem]? = nil,
        pageOffset explicitPageOffset: Double? = nil
    ) -> (apps: [AppInfo], folderPreviewApps: [AppInfo]) {
        let items = explicitItems ?? (displayedItems.isEmpty ? store.activeDisplayItems : displayedItems)
        let capacity = max(store.pageCapacity, 1)
        let offset = explicitPageOffset ?? (displayedItems.isEmpty ? store.pageOffset : currentPageOffset)
        let page = max(0, Int(offset.rounded()))
        let pageItems: [LaunchpadItem]
        if store.usesVerticalGrid {
            let first = max(0, Int(floor(offset)))
            let last = max(first, Int(ceil(offset)))
            if store.isCustomPagingActive {
                pageItems = (first...last).flatMap { store.items(onPage: $0) }
            } else {
                let start = min(items.count, first * capacity)
                pageItems = Array(items[start..<min(items.count, (last + 1) * capacity)])
            }
        } else if store.isCustomPagingActive && store.openedFolderID == nil {
            pageItems = store.items(onPage: page)
        } else {
            let start = min(items.count, page * capacity)
            let end = min(items.count, start + capacity)
            guard start < end else {
                return ([], [])
            }
            pageItems = Array(items[start..<end])
        }
        guard !pageItems.isEmpty else {
            return ([], [])
        }

        var apps: [AppInfo] = []
        var folderApps: [AppInfo] = []
        for item in pageItems {
            switch item {
            case .app(let app):
                apps.append(app)
            case .folder(let folder):
                let members = folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { store.app(withID: $0) }
                folderApps.append(contentsOf: members)
            }
        }
        return (apps, folderApps)
    }

    /// Apps on the page that will actually appear first.
    func firstPageApps() -> [AppInfo] {
        visiblePageAppInfos().apps
    }

    /// Member apps for folder mini previews on the visible first page.
    func firstPageFolderPreviewApps() -> [AppInfo] {
        visiblePageAppInfos().folderPreviewApps
    }

    func isFirstPageReady() -> Bool {
        if store.apps.isEmpty && store.isLoading {
            return false
        }
        let items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        if items.isEmpty {
            return !store.isLoading
        }
        let apps = firstPageApps()
        if !apps.allSatisfy({ iconTextures.cachedTexture(for: $0) != nil }) {
            return false
        }
        let folderApps = firstPageFolderPreviewApps()
        if !folderApps.allSatisfy({ AppIconImageProvider.shared.hasCachedCGImage(for: $0) }) {
            return false
        }
        return true
    }

    /// Bake the visible first page icons and folder previews at user-initiated
    /// priority so presentation never starts with missing homepage visuals.
    func prepareFirstPageIcons() async {
        if store.isHalfScreenMode {
            iconTextures.configure(for: GridLayoutPreset.current)
        }
        if displayedItems.isEmpty, !store.activeDisplayItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let apps = firstPageApps()
        let folderApps = firstPageFolderPreviewApps()
        guard !apps.isEmpty || !folderApps.isEmpty else { return }

        let appsReady = apps.allSatisfy { iconTextures.cachedTexture(for: $0) != nil }
        let foldersReady = folderApps.allSatisfy { AppIconImageProvider.shared.hasCachedCGImage(for: $0) }
        if appsReady && foldersReady { return }

        if IconRenderQuality.current.usesLazyTextureLoading {
            iconTextures.expandAllowedAppIDs(Set(apps.map(\.id)))
        } else {
            iconTextures.setAllowedAppIDs(nil)
        }

        let textureStore = iconTextures
        await Task.detached(priority: .userInitiated) {
            for app in apps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.ensureTexture(for: app) }
            }
            for folderApp in folderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }
        }.value
    }

    /// Prewarm icon GPU resources according to the active render-quality profile.
    /// - Quality / performance: full-catalog resident (smooth paging).
    /// - Low memory: page-window lazy load + prune.
    func scheduleResourcePrewarmingIfNeeded(
        around page: Int? = nil,
        prune: Bool = true
    ) {
        guard !isResourcePrewarmingPaused else { return }
        let quality = IconRenderQuality.current
        if quality.usesLazyTextureLoading {
            scheduleLazyResourcePrewarming(around: page, prune: prune)
        } else {
            scheduleResidentResourcePrewarming()
        }
    }

    /// Original-style full-catalog upload for quality & performance modes.
    func scheduleResidentResourcePrewarming() {
        let catalog = store.apps
        guard !catalog.isEmpty else { return }
        let quality = IconRenderQuality.current
        let preset = GridLayoutPreset.current
        let folders = store.folders
        let pixelSize = preset.iconPixelSize(for: quality)
        let customIconGlobalRevision = CustomIconStore.shared.globalRevision
        // Unrestricted baking — always clear the allow-list first so a previous
        // low-memory session cannot block resident uploads.
        iconTextures.setAllowedAppIDs(nil)

        // Skip only while the same full-catalog job is already running or done.
        if let signature = resourcePrewarmSignature,
           signature.catalog.matches(catalog),
           signature.folders == folders,
           signature.display.matches(catalog),
           signature.page == -1,
           signature.quality == quality.rawValue,
           signature.layout == preset.rawValue,
           signature.pixelSize == pixelSize,
           signature.customIconGlobalRevision == customIconGlobalRevision {
            return
        }

        let signature = IconPrewarmSignature(
            catalog: AppResourceSignature(apps: catalog),
            folders: folders,
            display: AppListSignature(apps: catalog),
            page: -1,
            quality: quality.rawValue,
            layout: preset.rawValue,
            pixelSize: pixelSize,
            customIconGlobalRevision: customIconGlobalRevision
        )
        resourcePrewarmSignature = signature
        resourcePrewarmTask?.cancel()
        lastCatalogSignature = signature.catalog
        lastResourceFolders = folders
        lastTextureWindowPage = -1

        if displayedItems.isEmpty {
            displayedItems = store.activeDisplayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let firstPageApps = self.firstPageApps()
        let firstPageFolderApps = self.firstPageFolderPreviewApps()
        let firstPageAppIDs = Set(firstPageApps.map(\.id))
        let remainingApps = catalog.filter { !firstPageAppIDs.contains($0.id) }
        let allFolderApps = folders.flatMap { folder in
            folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { store.app(withID: $0) }
        }

        let textureStore = iconTextures

        resourcePrewarmTask = Task.detached(priority: .utility) { [weak self] in
            for app in firstPageApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.ensureTexture(for: app) }
            }
            for folderApp in firstPageFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }

            // Reveal the visible batch once. Remaining off-page resident bakes
            // must not wake the main thread once per completed texture.
            guard !Task.isCancelled, let self else { return }
            await self.refreshAfterPriorityPrewarming(expectedSignature: signature)

            for app in remainingApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.texture(for: app, allowCreate: true) }
                await Task.yield()
            }

            for folderApp in allFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
                await Task.yield()
            }

            guard !Task.isCancelled else { return }
            await self.finishResourcePrewarming(expectedSignature: signature)
        }
    }

    /// Page-window lazy load used only by「低内存占用」.
    /// Search uses the active result list (not the root page window), otherwise
    /// result icons stay blank because they were never allowed into the cache.
    func scheduleLazyResourcePrewarming(around page: Int?, prune: Bool) {
        let catalog = store.apps
        let quality = IconRenderQuality.current
        // Prefer the list about to appear during a content transition.
        let items: [LaunchpadItem]
        if let transition = folderTransition {
            items = transition.direction == .opening
                ? transition.folderItems
                : transition.rootItems
        } else if contentTransitionPhase == .fadingOut, let pending = pendingDisplayItems {
            items = pending
        } else {
            items = displayedItems.isEmpty ? store.activeDisplayItems : displayedItems
        }
        guard !catalog.isEmpty else { return }
        // Empty search results still need a signature update so allow-lists reset.
        let targetPage = max(0, page ?? Int(currentPageOffset.rounded()))
        let displaySignature = AppListSignature(items: items)
        let preset = GridLayoutPreset.current
        let signature = IconPrewarmSignature(
            catalog: AppResourceSignature(apps: catalog),
            folders: store.folders,
            display: displaySignature,
            page: store.isSearching && !store.usesVerticalGrid ? -2 : targetPage,
            quality: quality.rawValue,
            layout: preset.rawValue,
            pixelSize: preset.iconPixelSize(for: quality),
            customIconGlobalRevision: CustomIconStore.shared.globalRevision
        )

        // Search: keep the whole result set (capped). Root/folder: page ± 1.
        let searchCap = max(store.pageCapacity * 6, 48)
        let window: IconCacheWindow
        if store.isSearching && !store.usesVerticalGrid {
            window = iconCacheWindow(covering: items, maxCount: searchCap)
        } else {
            window = iconCacheWindow(around: targetPage, items: items, radius: 1)
        }

        if prune, folderTransition == nil {
            pruneIconTextureCaches(appIDs: window.appIDs, folderIDs: window.folderIDs)
            lastTextureWindowPage = targetPage
        } else {
            iconTextures.expandAllowedAppIDs(window.appIDs)
        }

        if signature == resourcePrewarmSignature, resourcePrewarmTask != nil {
            return
        }
        if signature == resourcePrewarmSignature, !prune {
            return
        }

        resourcePrewarmSignature = signature
        resourcePrewarmTask?.cancel()
        lastCatalogSignature = signature.catalog
        lastResourceFolders = store.folders

        if displayedItems.isEmpty {
            displayedItems = store.displayItems
            displayedFolderID = store.isSearching ? nil : store.openedFolderID
            lastDisplaySignature = AppListSignature(items: displayedItems)
            contentTransitionPhase = .idle
            contentTransitionAlpha = 1
        }

        let capacity = max(store.pageCapacity, 1)
        let pageStart = min(items.count, targetPage * capacity)
        let pageEnd = min(items.count, pageStart + capacity)
        let pageItems: [LaunchpadItem]
        if store.isSearching && !store.usesVerticalGrid {
            // Prioritize the first screen of search hits, then the rest of the cap.
            pageItems = Array(items.prefix(capacity))
        } else {
            pageItems = pageStart < pageEnd ? Array(items[pageStart..<pageEnd]) : []
        }
        var pageAppIDs = Set<String>()
        for item in pageItems {
            if case .app(let app) = item { pageAppIDs.insert(app.id) }
        }
        let priorityApps =
            window.apps.filter { pageAppIDs.contains($0.id) }
            + window.apps.filter { !pageAppIDs.contains($0.id) }
        let windowFolderApps = window.folders.flatMap { pair in
            pair.folder.appIDs.prefix(FolderPreviewLayout.capacity).compactMap { id in
                pair.members.first(where: { $0.id == id }) ?? store.app(withID: id)
            }
        }
        let textureStore = iconTextures

        resourcePrewarmTask = Task.detached(priority: .utility) { [weak self] in
            for app in priorityApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = textureStore.texture(for: app, allowCreate: true) }
            }
            for folderApp in windowFolderApps {
                guard !Task.isCancelled else { return }
                autoreleasepool { _ = AppIconImageProvider.shared.prepare(app: folderApp) }
            }

            guard !Task.isCancelled, let self else { return }
            await self.finishResourcePrewarming(expectedSignature: signature)
        }
    }

    struct IconCacheWindow {
        var apps: [AppInfo]
        var appIDs: Set<String>
        var folders: [(folder: AppFolder, members: [AppInfo])]
        var folderIDs: Set<String>
    }

    func itemsForPages(
        around page: Int,
        radius: Int,
        in items: [LaunchpadItem]
    ) -> [LaunchpadItem] {
        if store.isCustomPagingActive && store.openedFolderID == nil {
            let startPage = max(0, page - radius)
            let endPage = min(store.pageCount - 1, page + radius)
            guard startPage <= endPage else { return [] }
            var result: [LaunchpadItem] = []
            for p in startPage...endPage {
                result.append(contentsOf: store.items(onPage: p))
            }
            return result
        }
        let capacity = max(store.pageCapacity, 1)
        let startPage = max(0, page - radius)
        let endPage = page + radius
        let start = min(items.count, startPage * capacity)
        let end = min(items.count, (endPage + 1) * capacity)
        guard start < end else { return [] }
        return Array(items[start..<end])
    }

    /// Apps/folders on `[page-radius ... page+radius]` (clamped).
    func iconCacheWindow(
        around page: Int,
        items: [LaunchpadItem],
        radius: Int = 1
    ) -> IconCacheWindow {
        if store.isCustomPagingActive && store.openedFolderID == nil {
            let covering = itemsForPages(around: page, radius: radius, in: items)
            return iconCacheWindow(covering: covering, maxCount: covering.count)
        }
        let capacity = max(store.pageCapacity, 1)
        let startPage = max(0, page - radius)
        let endPage = page + radius
        let start = min(items.count, startPage * capacity)
        let end = min(items.count, (endPage + 1) * capacity)
        guard start < end else {
            return IconCacheWindow(apps: [], appIDs: [], folders: [], folderIDs: [])
        }
        return iconCacheWindow(covering: Array(items[start..<end]), maxCount: end - start)
    }

    /// Flatten an arbitrary item list into a bake/retain window (search results).
    func iconCacheWindow(
        covering items: [LaunchpadItem],
        maxCount: Int
    ) -> IconCacheWindow {
        var apps: [AppInfo] = []
        var appIDs = Set<String>()
        var folders: [(AppFolder, [AppInfo])] = []
        var folderIDs = Set<String>()
        var seenApps = Set<String>()
        var counted = 0

        for item in items {
            guard counted < maxCount else { break }
            switch item {
            case .app(let app):
                if seenApps.insert(app.id).inserted {
                    apps.append(app)
                    appIDs.insert(app.id)
                    counted += 1
                }
            case .folder(let folder):
                let current = store.folder(withID: folder.id) ?? folder
                if folderIDs.insert(current.id).inserted {
                    let members = current.appIDs.compactMap { store.app(withID: $0) }
                    folders.append((current, members))
                    counted += 1
                }
            }
        }
        return IconCacheWindow(
            apps: apps,
            appIDs: appIDs,
            folders: folders,
            folderIDs: folderIDs
        )
    }

    func pruneIconTextureCaches(appIDs: Set<String>, folderIDs: Set<String>) {
        iconTextures.retainOnly(appIDs: appIDs)
    }

    func scheduleTextAtlasRebuildIfNeeded(
        apps: [AppInfo],
        scale: CGFloat,
        options: TextAtlas.Options
    ) {
        guard !apps.isEmpty else { return }
        let signature = TextAtlasSignature(apps: apps, scale: scale, options: options)
        guard lastTextSignature != signature, pendingTextSignature != signature else { return }

        textAtlasBuildTask?.cancel()
        pendingTextSignature = signature
        let source = textAtlas
        textAtlasBuildTask = Task.detached(priority: .utility) { [weak self] in
            let replacement = source.rebuilt(with: apps, scale: scale, options: options)
            guard !Task.isCancelled else { return }
            await self?.installTextAtlas(replacement, signature: signature)
        }
    }

    func installTextAtlas(_ replacement: TextAtlas, signature: TextAtlasSignature) {
        guard pendingTextSignature == signature else { return }
        textAtlas.replaceContents(with: replacement)
        lastTextSignature = signature
        pendingTextSignature = nil
        textAtlasBuildTask = nil
        store.setApplyingRenderQuality(false)
        suppressLazyIconReveal = false
        startDisplayLink()
        needsDisplay = true
    }

    func cancelTextAtlasBuild() {
        textAtlasBuildTask?.cancel()
        textAtlasBuildTask = nil
        pendingTextSignature = nil
    }

    func finishResourcePrewarming(expectedSignature: IconPrewarmSignature) {
        guard !isResourcePrewarmingPaused,
              resourcePrewarmSignature == expectedSignature else { return }
        resourcePrewarmTask = nil
        store.setApplyingRenderQuality(false)
        suppressLazyIconReveal = false
        startDisplayLink()
        needsDisplay = true
    }

    func refreshAfterPriorityPrewarming(expectedSignature: IconPrewarmSignature) {
        guard !isResourcePrewarmingPaused,
              resourcePrewarmSignature == expectedSignature else { return }
        startDisplayLink()
        needsDisplay = true
    }

    func pauseResourcePrewarming() {
        isResourcePrewarmingPaused = true
        // A matching signature is only reusable after a plan completed. If its
        // task is still present, cancellation leaves work unfinished and the
        // next resume must create a replacement task.
        if resourcePrewarmTask != nil {
            resourcePrewarmSignature = nil
        }
        resourcePrewarmTask?.cancel()
        resourcePrewarmTask = nil
        firstPagePrepareTask?.cancel()
        firstPagePrepareTask = nil
    }

    func resumeResourcePrewarming() {
        _ = iconTextures.restoreNonVolatileChunks()
        isResourcePrewarmingPaused = false
        resourcePrewarmSignature = nil
        scheduleResourcePrewarmingIfNeeded(prune: true)
    }

    func signalFirstFrameRenderedIfNeeded() {
        guard !firstFrameWaiters.isEmpty else { return }
        let waiters = firstFrameWaiters
        firstFrameWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0() }
    }

    func attachFirstFrameCompletion(to commandBuffer: MTLCommandBuffer) {
        guard !firstFrameWaiters.isEmpty, !isFirstFrameCompletionScheduled else { return }
        let generation = firstFrameGeneration
        isFirstFrameCompletionScheduled = true
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let succeeded = buffer.status == .completed
            Task { @MainActor [weak self] in
                guard let self, generation == self.firstFrameGeneration else { return }
                self.isFirstFrameCompletionScheduled = false
                if succeeded {
                    self.isPrimingPresentationFrame = false
                    self.signalFirstFrameRenderedIfNeeded()
                } else {
                    // Keep the panel transparent and retry instead of starting
                    // presentation with a missing drawable.
                    self.startDisplayLink()
                    self.needsDisplay = true
                }
            }
        }
    }

    // MARK: Search transition

    /// Root tiles, every app (including folder members), and folder titles.
    /// Resident quality / performance keep this set so view swaps do not
    /// rebuild the atlas on the first fade-in frame.
    func residentTextAtlasItems() -> [LaunchpadItem] {
        if let cached = cachedResidentTextAtlasItems {
            return cached
        }
        var items: [LaunchpadItem] = []
        var seen = Set<String>()
        func append(_ item: LaunchpadItem) {
            guard seen.insert(item.id).inserted else { return }
            items.append(item)
        }
        for item in store.launchpadItems {
            append(item)
        }
        for app in store.apps {
            append(.app(app))
        }
        cachedResidentTextAtlasItems = items
        return items
    }

    func textAtlasApps(for items: [LaunchpadItem]) -> [AppInfo] {
        var result: [AppInfo] = []
        var seen = Set<String>()
        func append(_ app: AppInfo) {
            guard seen.insert(app.id).inserted else { return }
            result.append(app)
        }

        for item in items {
            switch item {
            case .app(let app):
                append(app)
            case .folder(let folder):
                if let cached = folderAppInfoCache[folder.id], cached.name == folder.name {
                    append(cached.app)
                } else {
                    let memberURL = folder.appIDs.lazy.compactMap { self.store.app(withID: $0)?.url }.first
                        ?? URL(fileURLWithPath: "/Applications")
                    let fakeApp = AppInfo(
                        id: folder.id,
                        name: folder.name,
                        url: memberURL,
                        bundleIdentifier: folder.id,
                        pinyin: .empty
                    )
                    folderAppInfoCache[folder.id] = (folder.name, fakeApp)
                    append(fakeApp)
                }
            }
        }
        return result
    }

}
