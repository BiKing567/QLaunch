import XCTest
@testable import QLaunchpadCore

final class BoundedLRUCacheTests: XCTestCase {
    func testCapacityLRUEvictionAndGetRefreshesRecency() {
        var cache = BoundedLRUCache<String, Int>(capacity: 2)
        cache.set("a", value: 1)
        cache.set("b", value: 2)
        XCTAssertEqual(cache.get("a"), 1)

        // "b" is now least recently used and should be evicted.
        cache.set("c", value: 3)
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.get("a"), 1)
        XCTAssertNil(cache.get("b"))
        XCTAssertEqual(cache.get("c"), 3)
    }

    func testCostLimitMaintainsAccurateTotalCost() {
        var cache = BoundedLRUCache<String, Int>(capacity: 10, costLimit: 100)
        cache.set("a", value: 1, cost: 40)
        cache.set("b", value: 2, cost: 50)
        XCTAssertEqual(cache.totalCost, 90)

        // Updating an existing key adjusts totalCost without double counting.
        cache.set("a", value: 10, cost: 30)
        XCTAssertEqual(cache.totalCost, 80)

        // Adding a 30-cost item must evict the LRU entry ("b", cost 50).
        cache.set("c", value: 3, cost: 30)
        XCTAssertEqual(cache.totalCost, 60)
        XCTAssertNil(cache.get("b"))
        XCTAssertEqual(cache.get("a"), 10)
        XCTAssertEqual(cache.get("c"), 3)

        XCTAssertEqual(cache.removeValue(forKey: "a"), 10)
        XCTAssertEqual(cache.totalCost, 30)

        cache.set("d", value: 4, cost: 20)
        cache.removeWhere { $0 == "c" }
        XCTAssertEqual(cache.totalCost, 20)

        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalCost, 0)
    }

    func testOversizedEntryIsRejectedWithoutPollutingExistingItems() {
        var cache = BoundedLRUCache<String, Int>(capacity: 4, costLimit: 50)
        cache.set("a", value: 1, cost: 30)
        cache.set("huge", value: 99, cost: 51)
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.totalCost, 30)
        XCTAssertNil(cache.get("huge"))
        XCTAssertEqual(cache.get("a"), 1)

        // Replacing an existing key with an oversized entry removes the old entry.
        cache.set("a", value: 2, cost: 100)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalCost, 0)
    }

    func testFirstValueAndKeysFiltering() {
        var cache = BoundedLRUCache<String, Int>(capacity: 4)
        cache.set("app-light", value: 1)
        cache.set("app-dark", value: 2)
        cache.set("other-dark", value: 3)

        let darkKeys = Set(cache.keys { $0.hasSuffix("-dark") })
        XCTAssertEqual(darkKeys, ["app-dark", "other-dark"])
        XCTAssertEqual(cache.firstValue { $0.hasPrefix("app-") && $0.hasSuffix("-dark") }, 2)
    }
}
