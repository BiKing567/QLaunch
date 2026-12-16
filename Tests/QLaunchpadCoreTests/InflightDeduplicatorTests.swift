import XCTest
@testable import QLaunchpadCore

final class InflightDeduplicatorTests: XCTestCase {
    func testCoalescesConcurrentRequestsAndDeliversToAllCallbacks() {
        var deduplicator = InflightDeduplicator<String, (Int) -> Void>()
        var received: [Int] = []

        let leaderID = deduplicator.beginOrJoin(key: "icon-a") { received.append($0 * 1) }
        XCTAssertNotNil(leaderID)
        XCTAssertEqual(deduplicator.count, 1)
        XCTAssertTrue(deduplicator.contains("icon-a"))

        let followerID = deduplicator.beginOrJoin(key: "icon-a") { received.append($0 * 10) }
        XCTAssertNil(followerID)
        XCTAssertEqual(deduplicator.count, 1)

        if let leaderID, let callbacks = deduplicator.complete(key: "icon-a", id: leaderID) {
            for callback in callbacks {
                callback(3)
            }
        } else {
            XCTFail("Expected leader completion callbacks")
        }

        XCTAssertEqual(received, [3, 30])
        XCTAssertEqual(deduplicator.count, 0)
        XCTAssertFalse(deduplicator.contains("icon-a"))
    }

    func testStaleRequestIDCannotCompleteOrClearNewerRequest() {
        var deduplicator = InflightDeduplicator<String, (String) -> Void>()
        var results: [String] = []

        let oldID = deduplicator.beginOrJoin(key: "k") { results.append("old:\($0)") }
        XCTAssertNotNil(oldID)

        deduplicator.cancelAll()
        XCTAssertEqual(deduplicator.count, 0)

        let newID = deduplicator.beginOrJoin(key: "k") { results.append("new:\($0)") }
        XCTAssertNotNil(newID)
        XCTAssertNotEqual(oldID, newID)

        if let oldID {
            XCTAssertFalse(deduplicator.isCurrent(key: "k", id: oldID))
            XCTAssertNil(deduplicator.complete(key: "k", id: oldID))
        }
        XCTAssertEqual(deduplicator.count, 1)

        if let newID, let callbacks = deduplicator.complete(key: "k", id: newID) {
            callbacks.forEach { $0("ok") }
        } else {
            XCTFail("Expected new leader completion callbacks")
        }

        XCTAssertEqual(results, ["new:ok"])
        XCTAssertEqual(deduplicator.count, 0)
    }
}
