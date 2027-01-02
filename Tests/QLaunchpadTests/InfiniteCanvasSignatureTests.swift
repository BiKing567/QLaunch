import AppKit
import Darwin
import Metal
import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

@MainActor
final class InfiniteCanvasSignatureTests: XCTestCase {
    func testCanvasDisplaySignatureIsOnlyProducedForSearch() {
        let items = makeItems(count: 8)

        XCTAssertNil(LaunchpadMetalView.canvasDisplaySignature(
            items: items,
            isSearching: false
        ))
        XCTAssertEqual(
            LaunchpadMetalView.canvasDisplaySignature(items: items, isSearching: true),
            AppListSignature(items: items)
        )
    }

    func testSearchDisplaySignatureInvalidatesWhenIdsChangeOrReorder() {
        let original = makeItems(count: 8)
        var reordered = original
        reordered.swapAt(0, 1)
        var replacement = original
        replacement[0] = .folder(AppFolder(
            id: "replacement",
            name: "Replacement",
            appIDs: []
        ))

        let baseline = LaunchpadMetalView.canvasDisplaySignature(
            items: original,
            isSearching: true
        )
        XCTAssertEqual(baseline, AppListSignature(items: original))
        XCTAssertNotEqual(
            baseline,
            LaunchpadMetalView.canvasDisplaySignature(items: reordered, isSearching: true)
        )
        XCTAssertNotEqual(
            baseline,
            LaunchpadMetalView.canvasDisplaySignature(items: replacement, isSearching: true)
        )
    }

    func testCanvasStateClearsAndInvalidatesSearchSignature() throws {
        _ = NSApplication.shared
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable")
        }

        let defaults = UserDefaults.standard
        let keys = [LaunchpadPanelMode.defaultsKey, GridLayoutPreset.defaultsKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        defaults.set(LaunchpadPanelMode.fullscreen.rawValue, forKey: LaunchpadPanelMode.defaultsKey)
        defaults.set(GridLayoutPreset.infiniteCanvas.rawValue, forKey: GridLayoutPreset.defaultsKey)

        let entries = (0..<4).map { index in
            CachedAppEntry(
                id: "canvas-signature-\(index)",
                name: "Canvas Signature \(index)",
                path: "/System/Applications/Calculator.app",
                bundleIdentifier: "test.qlaunch.canvas-signature.\(index)"
            )
        }
        let store = AppStore(cachedEntries: entries)
        let view = LaunchpadMetalView(store: store)
        view.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        view.displayedItems = store.activeDisplayItems

        view.synchronizeCanvasStateIfNeeded(itemCount: view.displayedItems.count)
        XCTAssertNil(view.canvasStateSignature)

        store.updateSearch("Canvas")
        view.displayedItems = store.activeDisplayItems
        view.synchronizeCanvasStateIfNeeded(itemCount: view.displayedItems.count)
        let firstSearchSignature = view.canvasStateSignature
        XCTAssertEqual(firstSearchSignature?.ids, view.displayedItems.map(\.id))

        store.updateSearch("Signature")
        view.displayedItems = Array(store.activeDisplayItems.reversed())
        view.synchronizeCanvasStateIfNeeded(itemCount: view.displayedItems.count)
        XCTAssertEqual(view.canvasStateSignature?.ids, view.displayedItems.map(\.id))
        XCTAssertNotEqual(view.canvasStateSignature, firstSearchSignature)

        store.updateSearch("")
        view.displayedItems = store.activeDisplayItems
        view.synchronizeCanvasStateIfNeeded(itemCount: view.displayedItems.count)
        XCTAssertNil(view.canvasStateSignature)
    }

    func testCanvasDisplaySignatureBenchmarkMatchesLegacyConstruction() throws {
        guard ProcessInfo.processInfo.environment["QL_CANVAS_BENCH"] == "1" else {
            throw XCTSkip("Set QL_CANVAS_BENCH=1 to run the canvas signature benchmark")
        }

        let items = makeItems(count: 2_000)
        let iterations = max(
            1,
            Int(ProcessInfo.processInfo.environment["QL_CANVAS_BENCH_ITERS"] ?? "") ?? 30_000
        )
        let rounds = max(
            3,
            Int(ProcessInfo.processInfo.environment["QL_CANVAS_BENCH_ROUNDS"] ?? "") ?? 15
        )
        let isSearching =
            ProcessInfo.processInfo.environment["QL_CANVAS_BENCH_SEARCH"] == "1"

        @inline(never)
        func legacySignatureChecksum() -> Int {
            AppListSignature(items: items).ids.count
        }

        @inline(never)
        func currentSignatureChecksum() -> Int {
            LaunchpadMetalView.canvasDisplaySignature(
                items: items,
                isSearching: isSearching
            )?.ids.count ?? 0
        }

        func legacySynchronizationSignature() -> Int {
            var checksum = 0
            for _ in 0..<iterations {
                checksum &+= legacySignatureChecksum()
            }
            return checksum
        }

        func currentSynchronizationSignature() -> Int {
            var checksum = 0
            for _ in 0..<iterations {
                checksum &+= currentSignatureChecksum()
            }
            return checksum
        }

        XCTAssertEqual(currentSynchronizationSignature(), 0)
        XCTAssertEqual(legacySynchronizationSignature(), iterations * items.count)
        _ = legacySynchronizationSignature()
        _ = currentSynchronizationSignature()

        var legacySamples: [UInt64] = []
        var currentSamples: [UInt64] = []
        legacySamples.reserveCapacity(rounds)
        currentSamples.reserveCapacity(rounds)
        for round in 0..<rounds {
            if round.isMultiple(of: 2) {
                var start = cpuTimeNanos()
                _ = legacySynchronizationSignature()
                legacySamples.append(cpuTimeNanos() - start)
                start = cpuTimeNanos()
                _ = currentSynchronizationSignature()
                currentSamples.append(cpuTimeNanos() - start)
            } else {
                var start = cpuTimeNanos()
                _ = currentSynchronizationSignature()
                currentSamples.append(cpuTimeNanos() - start)
                start = cpuTimeNanos()
                _ = legacySynchronizationSignature()
                legacySamples.append(cpuTimeNanos() - start)
            }
        }

        let legacyMedian = median(legacySamples)
        let currentMedian = median(currentSamples)
        let speedup = Double(legacyMedian) / Double(max(currentMedian, 1))
        print(String(
            format: "QL_CANVAS_BENCH legacy_ms=%.3f current_ms=%.3f speedup=%.2fx",
            Double(legacyMedian) / 1_000_000,
            Double(currentMedian) / 1_000_000,
            speedup
        ))
        XCTAssertLessThanOrEqual(
            currentMedian,
            UInt64(Double(legacyMedian) * 1.05),
            "conditional canvas signature regressed beyond 5%"
        )
    }

    private func makeItems(count: Int) -> [LaunchpadItem] {
        (0..<count).map { index in
            .folder(AppFolder(
                id: "canvas-signature-item-\(index)",
                name: "Canvas Signature Item \(index)",
                appIDs: []
            ))
        }
    }

    private func cpuTimeNanos() -> UInt64 {
        var timestamp = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &timestamp)
        return UInt64(timestamp.tv_sec) * 1_000_000_000 + UInt64(timestamp.tv_nsec)
    }

    private func median(_ samples: [UInt64]) -> UInt64 {
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }
}
