import XCTest
@testable import QLaunchpadCore

final class LaunchpadVisualSlotMapTests: XCTestCase {
    func testNormalPagingBuildsSequentialSlotsForLargeCatalog() {
        let itemIDs = (0..<1000).map { "app-\($0)" }

        let slots = LaunchpadVisualSlotMap.build(
            itemIDs: itemIDs,
            useCustomPaging: false,
            rootPageCapacity: 35,
            customPages: []
        )

        XCTAssertEqual(slots.count, 1000)
        XCTAssertEqual(slots["app-0"], 0)
        XCTAssertEqual(slots["app-35"], 35)
        XCTAssertEqual(slots["app-999"], 999)
    }

    func testCustomPagingUsesSparsePageOffsets() {
        let itemIDs = ["a", "b", "c", "d"]
        let pages = [
            LaunchpadCustomPage(id: "page-0", itemIDs: ["a", "b"]),
            LaunchpadCustomPage(id: "page-1", itemIDs: ["c", "d"])
        ]

        let slots = LaunchpadVisualSlotMap.build(
            itemIDs: itemIDs,
            useCustomPaging: true,
            rootPageCapacity: 35,
            customPages: pages
        )

        XCTAssertEqual(slots, [
            "a": 0,
            "b": 1,
            "c": 35,
            "d": 36
        ])
    }

    func testCustomPagingIgnoresStaleIDsAndFallsBackToIndexForMissingItems() {
        let itemIDs = ["a", "b", "missing-from-page"]
        let pages = [
            LaunchpadCustomPage(id: "page-0", itemIDs: ["stale", "a"]),
            LaunchpadCustomPage(id: "page-1", itemIDs: ["b"])
        ]

        let slots = LaunchpadVisualSlotMap.build(
            itemIDs: itemIDs,
            useCustomPaging: true,
            rootPageCapacity: 35,
            customPages: pages
        )

        XCTAssertNil(slots["stale"])
        XCTAssertEqual(slots["a"], 1)
        XCTAssertEqual(slots["b"], 35)
        XCTAssertEqual(slots["missing-from-page"], 2)
    }
}
