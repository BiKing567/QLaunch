import AppKit
import Metal
import XCTest
import simd
@testable import QLaunchpad
@testable import QLaunchpadCore

@MainActor
final class VerticalGridReuseTests: XCTestCase {
    private struct SpriteFields: Equatable {
        let centerSize, uvRect, kindAlpha: SIMD4<Float>
        let textureSlices: SIMD4<UInt32>

        init(_ sprite: SpriteInstance) {
            centerSize = sprite.centerSize
            uvRect = sprite.uvRect
            kindAlpha = sprite.kindAlpha
            textureSlices = sprite.textureSlices
        }
    }

    private struct Snapshot: Equatable {
        let iconTextures, nextTextures: [ObjectIdentifier]
        let iconSprites: [SpriteFields]
        let labels: [[SpriteFields]]
        let folders: [FolderPlateModel]
    }

    private struct DefaultsSnapshot {
        let defaults = UserDefaults.standard
        let values: [(String, Any?)]

        init(_ keys: [String]) {
            values = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        }

        func restore() {
            for (key, value) in values {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
    }

    private let bypassID = "never-match-any-id"

    func testDefaultGridMatchesBypassedCacheAcrossLayoutAndResourceChanges() throws {
        _ = NSApplication.shared
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable")
        }

        let preferences: [String: Any] = [
            LaunchpadPanelMode.defaultsKey: LaunchpadPanelMode.halfScreen.rawValue,
            HalfScreenPreferences.canvasKey: false,
            HalfScreenPreferences.gridColumnsKey: HalfScreenGridConfiguration.defaultColumns,
            HalfScreenPreferences.gridRowsKey: HalfScreenGridConfiguration.defaultRows,
            HalfScreenPreferences.gridIconPointSizeKey: Double(HalfScreenGridConfiguration.defaultIconPointSize),
            IconRenderQuality.defaultsKey: IconRenderQuality.performance.rawValue,
            AppLabelSize.defaultsKey: AppLabelSize.medium.rawValue,
            "showLabels": true,
            LaunchpadPersistence.layoutModeKey: LaunchpadLayoutMode.auto(.nameAscending).storageValue,
        ]
        let defaults = UserDefaults.standard
        let snapshot = DefaultsSnapshot(Array(preferences.keys) + [
            HalfScreenPagination.pagesKey,
            LaunchpadPersistence.itemOrderKey,
            LaunchpadPersistence.foldersKey,
            LaunchpadPersistence.hiddenAppsKey,
            LaunchpadPersistence.paginationTypeKey,
            LaunchpadPersistence.pagesKey,
        ])
        defer { snapshot.restore() }
        preferences.forEach { defaults.set($0.value, forKey: $0.key) }

        let prefix = "vertical-grid.\(UUID().uuidString)"
        let calculator = "/System/Applications/Calculator.app"
        let entries = (0..<24).map { index in
            CachedAppEntry(
                id: "\(prefix).app.\(index)",
                name: index.isMultiple(of: 4) ? "Sample Application \(index) With A Longer Label" : "Sample App \(index)",
                path: calculator,
                bundleIdentifier: "\(prefix).bundle.\(index)"
            )
        }
        let store = AppStore(cachedEntries: entries)
        store.setLayoutMode(.auto(.nameAscending))
        XCTAssertEqual(store.layoutMode, .auto(.nameAscending))
        XCTAssertTrue(store.isHalfScreenMode && !store.isSearching)
        XCTAssertEqual(store.apps.map(\.id), entries.map(\.id))

        let fixture = makeItems(apps: store.apps)
        var items = fixture.items
        let folders = fixture.folders
        let view = LaunchpadMetalView(store: store)
        let size = CGSize(width: 840, height: 600)
        resize(view, to: size)
        view.displayedItems = items
        view.displayedFolderID = nil
        view.contentTransitionPhase = .idle
        view.presentationPhase = 1
        view.contentScale = 1
        view.iconEntranceProgress = 1
        view.contentOffsetY = 0

        let slices = try store.apps.map { app in
            try XCTUnwrap(view.iconTextures.texture(for: app, allowCreate: true))
        }
        let prepared = Dictionary(uniqueKeysWithValues: zip(store.apps, slices).map { app, slice in
            (app.id, (texture: ObjectIdentifier(slice.texture as AnyObject), slice: slice.slice))
        })
        rebuildLabels(view, items: items)
        let expected = items.compactMap { item -> (ObjectIdentifier, UInt32)? in
            guard case .app(let app) = item, let slice = prepared[app.id] else { return nil }
            return (slice.texture, slice.slice)
        }

        let baseline = renderPair(view, items: items, size: size, pageOffset: 0)
        XCTAssertTrue(!baseline.iconSprites.isEmpty && baseline.labels.contains { !$0.isEmpty }
            && !baseline.folders.isEmpty && baseline.folders.allSatisfy { !$0.members.isEmpty })
        XCTAssertNotNil(view.verticalGridBatch)
        let batchKey = view.verticalGridBatch?.key
        let expectedTextures = expected.map(\.0)
        XCTAssertEqual(baseline.iconTextures + baseline.nextTextures, expectedTextures + expectedTextures)
        XCTAssertEqual(baseline.iconSprites.map(\.textureSlices),
                       expected.map { SIMD4<UInt32>($0.1, $0.1, 0, 0) })

        let scrolled = renderPair(view, items: items, size: size, pageOffset: 0.45)
        XCTAssertNotEqual(scrolled.iconSprites.map(\.centerSize), baseline.iconSprites.map(\.centerSize))
        XCTAssertNotEqual(scrolled.folders, baseline.folders)
        let resizedSize = CGSize(width: 560, height: 420)
        let resized = renderPair(view, items: items, size: resizedSize, pageOffset: 0.45)
        XCTAssertNotEqual(resized.iconSprites.map(\.centerSize), scrolled.iconSprites.map(\.centerSize))
        XCTAssertNotEqual(resized.folders, scrolled.folders)
        XCTAssertEqual(view.verticalGridBatch?.key, batchKey)
        let page1 = renderPair(view, items: items, size: size, pageOffset: 1)
        XCTAssertTrue(!page1.folders.isEmpty && page1.folders.map(\.id) != baseline.folders.map(\.id))

        let originalFolder = folders[0]
        let changedFolder = AppFolder(
            id: originalFolder.id, name: originalFolder.name, appIDs: [store.apps[1].id, store.apps[9].id]
        )
        items = items.map { item in
            if case .folder(let folder) = item, folder.id == changedFolder.id { return .folder(changedFolder) }
            return item
        }
        let membership = renderPair(view, items: items, size: size, pageOffset: 0)
        XCTAssertEqual(membership.folders.first { $0.id == changedFolder.id }?.members.map(\.id), changedFolder.appIDs)

        let originalApp = store.apps[0]
        let renamed = AppInfo(
            id: originalApp.id, name: "Renamed Sample Application With A Much Longer Label",
            url: originalApp.url, bundleIdentifier: originalApp.bundleIdentifier
        )
        items = items.map { item in
            if case .app(let app) = item, app.id == renamed.id { return .app(renamed) }
            return item
        }
        rebuildLabels(view, items: items)
        let renamedText = renderPair(view, items: items, size: size, pageOffset: 0)
        XCTAssertNotEqual(renamedText.labels, baseline.labels)

        view.iconTextures.clear()
        let iconsCleared = renderPair(view, items: items, size: size, pageOffset: 0)
        XCTAssertTrue(iconsCleared.iconTextures.isEmpty && iconsCleared.iconSprites.isEmpty
            && iconsCleared.labels.contains { !$0.isEmpty })
        view.textAtlas.clear()
        let textCleared = renderPair(view, items: items, size: size, pageOffset: 0)
        XCTAssertTrue(textCleared.labels.allSatisfy { $0.isEmpty } && textCleared.iconTextures.isEmpty)
    }

    private func makeItems(apps: [AppInfo]) -> (items: [LaunchpadItem], folders: [AppFolder]) {
        let folderPrefix = "vertical-grid.\(UUID().uuidString)"
        let folders = (0..<18).map { index in
            AppFolder(
                id: "\(folderPrefix).folder.\(index)", name: "Folder \(index)",
                appIDs: [apps[(index * 3) % apps.count].id, apps[(index * 3 + 5) % apps.count].id]
            )
        }
        var items: [LaunchpadItem] = []
        var appIndex = 0
        var folderIndex = 0
        for slot in 0..<42 {
            if [0, 2, 5].contains(slot % 7) {
                items.append(.folder(folders[folderIndex]))
                folderIndex += 1
            } else {
                items.append(.app(apps[appIndex]))
                appIndex += 1
            }
        }
        return (items, folders)
    }

    private func resize(_ view: LaunchpadMetalView, to size: CGSize) {
        view.frame = CGRect(origin: .zero, size: size)
        view.drawableSize = CGSize(width: size.width * 2, height: size.height * 2)
    }

    private func rebuildLabels(_ view: LaunchpadMetalView, items: [LaunchpadItem]) {
        let apps = view.textAtlasApps(for: items)
        view.textAtlas.rebuild(with: apps, scale: view.pixelsPerPoint.width, options: view.textAtlasOptions)
    }

    private func renderPair(
        _ view: LaunchpadMetalView, items: [LaunchpadItem], size: CGSize, pageOffset: Double,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Snapshot {
        let cached = render(view, items: items, size: size, pageOffset: pageOffset,
                            style: LaunchpadMetalView.GridDrawStyle())
        var bypass = LaunchpadMetalView.GridDrawStyle()
        bypass.hiddenIDs = [bypassID]
        let general = render(view, items: items, size: size, pageOffset: pageOffset, style: bypass)
        XCTAssertEqual(cached, general, file: file, line: line)
        return cached
    }

    private func render(
        _ view: LaunchpadMetalView, items: [LaunchpadItem], size: CGSize, pageOffset: Double,
        style: LaunchpadMetalView.GridDrawStyle
    ) -> Snapshot {
        resize(view, to: size)
        view.displayedItems = items
        var iconTextures: [MTLTexture] = []
        var nextTextures: [MTLTexture] = []
        var sprites: [SpriteInstance] = []
        var labels = Array(repeating: [SpriteInstance](), count: view.textAtlas.sheets.count)
        var folders: [FolderPlateModel] = []
        _ = view.buildGrid(
            items: items, pageOffset: pageOffset, alphaScale: 1, now: 1_000,
            metrics: GridMetrics(size: size, safeInsets: view.store.safeInsets),
            midX: size.width / 2, midY: size.height / 2,
            iconDrawTextures: &iconTextures, iconDrawNextTextures: &nextTextures,
            iconSprites: &sprites, labelsBySheet: &labels, folderPlates: &folders, style: style
        )
        return Snapshot(
            iconTextures: iconTextures.map { ObjectIdentifier($0 as AnyObject) },
            nextTextures: nextTextures.map { ObjectIdentifier($0 as AnyObject) },
            iconSprites: sprites.map(SpriteFields.init),
            labels: labels.map { $0.map(SpriteFields.init) },
            folders: folders
        )
    }
}
