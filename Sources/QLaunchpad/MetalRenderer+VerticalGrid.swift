import AppKit
import Metal
import QLaunchpadCore

extension LaunchpadMetalView {
    /// Only the resource bindings survive a frame. Window size, scroll position,
    /// label snapping and folder clipping are evaluated for every draw.
    struct VerticalGridBatch {
        struct Key: Equatable {
            let pages: ClosedRange<Int>
            let capacity: Int
            let quality: IconRenderQuality
            let pixelSize: Int
            let iconRevision: UInt64
            let customRevision: UInt64
            let textRevision: UInt64
            let items: [LaunchpadItem]
            let apps: [AppInfo]
            let folders: [AppFolder]
            let customPages: [LaunchpadCustomPage]?
        }

        let key: Key
        var textures: [MTLTexture] = []
        var icons: [(slot: Int, slice: UInt32)] = []
        var labels: [(slot: Int, layout: LabelLayout)] = []
        var folders: [(slot: Int, id: String, members: [AppInfo])] = []

        func draw(
            grid: HalfScreenGridMetrics, pageOffset: Double, viewport: CGRect,
            pixelsPerPoint: CGSize, showLabels: Bool,
            iconSprites: inout [SpriteInstance],
            labelsBySheet: inout [[SpriteInstance]],
            folderPlates: inout [FolderPlateModel]
        ) {
            let capacity = key.capacity
            func center(_ slot: Int) -> CGPoint {
                grid.iconCenter(localIndex: slot % capacity, page: slot / capacity, pageOffset: pageOffset)
            }
            let size = grid.iconSize
            for icon in icons {
                iconSprites.append(.icon(
                    center: center(icon.slot), size: size, uv: SIMD4(0, 0, 1, 1), alpha: 1,
                    pressed: false, slice: icon.slice, nextSlice: icon.slice
                ))
            }
            let side = size * 0.8125
            for folder in folders {
                let c = center(folder.slot)
                let rect = CGRect(x: c.x - side * 0.5, y: c.y - side * 0.5, width: side, height: side)
                guard rect.insetBy(dx: -32, dy: -32).intersects(viewport) else { continue }
                folderPlates.append(FolderPlateModel(
                    id: folder.id, rect: rect, alpha: 1, members: folder.members,
                    previewVisible: true, iconSize: size
                ))
            }
            guard showLabels else { return }
            for (slot, label) in labels where labelsBySheet.indices.contains(label.sheet) {
                var c = center(slot)
                c.y += size * 0.5
                c.y += 6
                c.y += label.heightPoints * 0.5
                let labelSize = CGSize(width: CGFloat(label.widthPixels) / pixelsPerPoint.width,
                                       height: CGFloat(label.heightPixels) / pixelsPerPoint.height)
                labelsBySheet[label.sheet].append(.label(
                    center: c, size: labelSize, uv: label.uv, alpha: 0.95, snapToPixels: true
                ))
            }
        }
    }

    /// Keep transitions, interaction effects and lazy texture reveals on the
    /// general renderer. This batch handles the unmodified root grid only.
    func canBatchVerticalGrid(style: GridDrawStyle) -> Bool {
        guard style.hiddenIDs.isEmpty, style.documentHeight == nil, style.restCanvas == nil,
              style.overridePageCapacity == nil, style.verticalOverscan == 0,
              !style.suppressPerIconMotion, !style.hideLabels, style.recedeTowardCenter == 1,
              style.extraAlpha == 1, style.extraIconScale == 1,
              displayedFolderID == nil, store.openedFolderID == nil, !store.isSearching,
              contentTransitionPhase == .idle, !isFolderTransitionActive, !isPreparingFolderOpen,
              presentationPhase == 1, iconEntranceProgress >= 0.999,
              contentScale == 1, contentOffsetY == 0, stationaryDismissedAppID == nil,
              activeAppearanceCrossfade == nil, pendingTargetAppearance == nil,
              !isReorderAnimationActive, !didDrag, draggedAppID == nil, dragSource == nil,
              dragReleaseAnimation == nil, dragHoverVisualTargetID == nil,
              !isExternalDockDragActive, selectedItemIDs.isEmpty, !store.isKeyboardNavigationActive
        else { return false }
        return true
    }

    func verticalBatch(
        items: [LaunchpadItem], pages: ClosedRange<Int>, capacity: Int, custom: Bool,
        quality: IconRenderQuality, pixelSize: Int
    ) -> VerticalGridBatch? {
        let key = VerticalGridBatch.Key(
            pages: pages, capacity: capacity, quality: quality, pixelSize: pixelSize,
            iconRevision: iconTextures.contentRevision, customRevision: CustomIconStore.shared.globalRevision,
            textRevision: textAtlas.contentRevision, items: items, apps: store.apps, folders: store.folders,
            customPages: custom ? store.activeRootPages : nil
        )
        if let batch = verticalGridBatch, batch.key == key { return batch }
        let revisions = CustomIconStore.shared.revisionSnapshot()
        var batch = VerticalGridBatch(key: key)
        for page in pages {
            let pageItems = gridPageItemsSlice(from: items, page: page, capacity: capacity, useCustomPaging: custom)
            for (local, item) in pageItems.enumerated() {
                let slot = page * capacity + local
                let id = item.id
                if let visual = reorderVisualSlots[id], visual != Double(slot) { return nil }
                switch item {
                case .app(let app):
                    let revision = revisions.revision(for: id, bundleIdentifier: app.bundleIdentifier)
                    if let slice = iconTextures.cachedTexture(
                        for: app, quality: quality, pixelSize: pixelSize, iconRevision: revision
                    ) {
                        batch.textures.append(slice.texture)
                        batch.icons.append((slot, slice.slice))
                    }
                case .folder(let folder):
                    let current = store.folder(withID: id) ?? folder
                    batch.folders.append((slot, id, current.appIDs.compactMap { store.app(withID: $0) }))
                }
                if let label = textAtlas.layouts[id] {
                    batch.labels.append((slot, label))
                }
            }
        }
        verticalGridBatch = batch
        return batch
    }
}
