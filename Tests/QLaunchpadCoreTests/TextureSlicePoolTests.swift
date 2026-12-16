import XCTest
import QLaunchpadCore

final class TextureSlicePoolTests: XCTestCase {
    private struct Descriptor: Equatable {
        let size: Int
        let format: String
    }

    private final class DummyBacking {
        let id: Int
        init(id: Int) { self.id = id }
    }

    func testAllocatesSequentiallyAcrossChunksAndReusesFreedSlices() {
        var pool = TextureSlicePool<Descriptor, DummyBacking>()
        var nextID = 0
        let desc = Descriptor(size: 512, format: "f16")

        let a0 = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!
        let a1 = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!
        let a2 = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!

        XCTAssertEqual(a0.slice, 0)
        XCTAssertEqual(a1.slice, 1)
        XCTAssertEqual(a0.chunkID, a1.chunkID)
        XCTAssertEqual(a2.slice, 0)
        XCTAssertNotEqual(a0.chunkID, a2.chunkID)
        XCTAssertEqual(pool.chunkCount, 2)
        XCTAssertEqual(pool.activeSliceCount, 3)

        // Release slice 0 from first chunk and ensure next allocation reuses it without creating a 3rd chunk.
        pool.release(a0)
        XCTAssertEqual(pool.chunkCount, 2)
        XCTAssertEqual(pool.activeSliceCount, 2)

        let reused = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!
        XCTAssertEqual(reused.chunkID, a0.chunkID)
        XCTAssertEqual(reused.slice, 0)
        XCTAssertEqual(nextID, 2)
        XCTAssertEqual(pool.chunkCount, 2)
        XCTAssertEqual(pool.activeSliceCount, 3)
    }

    func testEmptyChunkIsReleasedWhenLastActiveSliceIsFreed() {
        var pool = TextureSlicePool<Descriptor, DummyBacking>()
        var nextID = 0
        let desc = Descriptor(size: 256, format: "srgb8")

        let a0 = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!
        let a1 = pool.allocate(descriptor: desc, capacity: 2) { nextID += 1; return DummyBacking(id: nextID) }!
        XCTAssertEqual(pool.chunkCount, 1)

        pool.release(a0)
        XCTAssertEqual(pool.chunkCount, 1)
        XCTAssertEqual(pool.activeSliceCount, 1)

        pool.release(a1)
        XCTAssertEqual(pool.chunkCount, 0)
        XCTAssertEqual(pool.activeSliceCount, 0)
    }

    func testDifferentDescriptorsNeverShareChunks() {
        var pool = TextureSlicePool<Descriptor, DummyBacking>()
        var nextID = 0
        let f16 = Descriptor(size: 512, format: "f16")
        let srgb = Descriptor(size: 256, format: "srgb8")

        let a0 = pool.allocate(descriptor: f16, capacity: 4) { nextID += 1; return DummyBacking(id: nextID) }!
        let b0 = pool.allocate(descriptor: srgb, capacity: 4) { nextID += 1; return DummyBacking(id: nextID) }!

        XCTAssertNotEqual(a0.chunkID, b0.chunkID)
        XCTAssertEqual(pool.chunkCount, 2)

        pool.removeAll()
        XCTAssertEqual(pool.chunkCount, 0)
        XCTAssertEqual(pool.activeSliceCount, 0)
    }

    func testRandomizedChurnMaintainsSliceAndChunkInvariants() {
        var pool = TextureSlicePool<Descriptor, DummyBacking>()
        var nextID = 0
        let desc = Descriptor(size: 512, format: "f16")
        var live: [TextureSlicePool<Descriptor, DummyBacking>.Allocation] = []

        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextRand() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }

        for _ in 0..<400 {
            if live.isEmpty || (nextRand() % 3 != 0 && live.count < 80) {
                if let alloc = pool.allocate(descriptor: desc, capacity: 16, makeBacking: {
                    nextID += 1
                    return DummyBacking(id: nextID)
                }) {
                    live.append(alloc)
                }
            } else {
                let idx = Int(nextRand() % UInt64(live.count))
                let removed = live.remove(at: idx)
                pool.release(removed)
            }
            XCTAssertEqual(pool.activeSliceCount, live.count)
            XCTAssertLessThanOrEqual(pool.chunkCount, live.count)
            if live.isEmpty {
                XCTAssertEqual(pool.chunkCount, 0)
            }
        }

        for alloc in live {
            pool.release(alloc)
        }
        XCTAssertEqual(pool.activeSliceCount, 0)
        XCTAssertEqual(pool.chunkCount, 0)
    }

    func testForEachBackingAndRemoveChunksByIDs() {
        var pool = TextureSlicePool<Descriptor, DummyBacking>()
        let desc = Descriptor(size: 512, format: "f16")
        var nextID = 0

        var allocations: [TextureSlicePool<Descriptor, DummyBacking>.Allocation] = []
        for _ in 0..<5 {
            guard let alloc = pool.allocate(descriptor: desc, capacity: 2, makeBacking: {
                nextID += 1
                return DummyBacking(id: nextID)
            }) else {
                return XCTFail("Expected allocation")
            }
            allocations.append(alloc)
        }
        XCTAssertEqual(pool.chunkCount, 3)
        XCTAssertEqual(pool.activeSliceCount, 5)

        var seenChunkIDs: [UInt64] = []
        var purgedChunkIDs: Set<UInt64> = []
        pool.forEachBacking { chunkID, backing in
            seenChunkIDs.append(chunkID)
            if backing.id == 2 {
                purgedChunkIDs.insert(chunkID)
            }
        }
        XCTAssertEqual(seenChunkIDs.count, 3)
        XCTAssertEqual(purgedChunkIDs.count, 1)

        pool.removeChunks(withIDs: purgedChunkIDs)
        XCTAssertEqual(pool.chunkCount, 2)
        XCTAssertEqual(pool.activeSliceCount, 3)
    }
}
