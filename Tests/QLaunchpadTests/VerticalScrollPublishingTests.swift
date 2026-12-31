import Combine
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

@MainActor
final class VerticalScrollPublishingTests: XCTestCase {
    private struct DefaultsSnapshot {
        private let defaults = UserDefaults.standard
        private let values: [(String, Any?)]

        init(keys: [String]) {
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

    func testHalfScreenVerticalScrollPublishesTargetWithoutInvalidatingStore() throws {
        let snapshot = DefaultsSnapshot(keys: [
            LaunchpadPanelMode.defaultsKey,
            HalfScreenPreferences.canvasKey,
            HalfScreenPreferences.gridColumnsKey,
            HalfScreenPreferences.gridRowsKey,
            HalfScreenPreferences.gridIconPointSizeKey,
            HalfScreenPagination.pagesKey,
            LaunchpadPersistence.itemOrderKey,
            LaunchpadPersistence.foldersKey,
            LaunchpadPersistence.hiddenAppsKey,
            LaunchpadPersistence.paginationTypeKey,
            LaunchpadPersistence.pagesKey,
            LaunchpadPersistence.layoutModeKey
        ])
        defer { snapshot.restore() }

        let defaults = UserDefaults.standard
        defaults.set(LaunchpadPanelMode.halfScreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        defaults.set(false, forKey: HalfScreenPreferences.canvasKey)
        defaults.set(7, forKey: HalfScreenPreferences.gridColumnsKey)
        defaults.set(3, forKey: HalfScreenPreferences.gridRowsKey)
        defaults.set(80.0, forKey: HalfScreenPreferences.gridIconPointSizeKey)
        defaults.set(LaunchpadLayoutMode.user.storageValue, forKey: LaunchpadPersistence.layoutModeKey)

        let entries = (0..<60).map { index in
            CachedAppEntry(
                id: "vertical-scroll.app.\(index)",
                name: String(format: "Vertical Scroll App %02d", index),
                path: "/System/Applications/Calculator.app",
                bundleIdentifier: "test.vertical-scroll.\(index)"
            )
        }
        let store = AppStore(cachedEntries: entries)
        XCTAssertTrue(store.isHalfScreenMode)
        XCTAssertTrue(store.usesVerticalGrid)
        XCTAssertEqual(store.halfScreenGridConfiguration, HalfScreenGridConfiguration())

        store.setLayoutMode(.auto(.nameAscending))
        let deadline = Date().addingTimeInterval(5)
        while store.displayItems.count < entries.count && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(store.displayItems.count, entries.count)
        XCTAssertEqual(store.verticalLimit, 2)

        var publishedTargets: [Double] = []
        var storeInvalidationCount = 0
        var cancellables: [AnyCancellable] = []
        store.pageTarget.$value.dropFirst().sink {
            publishedTargets.append($0)
        }.store(in: &cancellables)
        store.objectWillChange.sink { _ in
            storeInvalidationCount += 1
        }.store(in: &cancellables)

        store.scrollVertically(by: 0.375)
        XCTAssertEqual(store.pageOffset, 0.375)
        XCTAssertEqual(store.targetPage, 0.375)
        store.scrollVertically(by: 100)
        XCTAssertEqual(store.pageOffset, 2)
        XCTAssertEqual(store.targetPage, 2)
        store.scrollVertically(by: 100)
        store.scrollVertically(by: -100)
        XCTAssertEqual(store.pageOffset, 0)
        XCTAssertEqual(store.targetPage, 0)
        store.scrollVertically(by: -100)

        XCTAssertEqual(publishedTargets, [0.375, 2, 0])
        XCTAssertEqual(storeInvalidationCount, 0)
    }
}
