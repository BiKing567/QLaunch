import Foundation

/// Pure value-type pool that manages fixed-capacity 2D texture array slices
/// by descriptor (pixel format / edge size) and releases empty backing chunks
/// immediately when their last active slice is freed.
public struct TextureSlicePool<Descriptor: Equatable, Backing> {
    public struct Allocation {
        public let chunkID: UInt64
        public let backing: Backing
        public let slice: UInt32
    }

    private struct Chunk {
        let id: UInt64
        let descriptor: Descriptor
        let backing: Backing
        let capacity: Int
        var freeSlices: [Int]
        var activeCount: Int = 0
    }

    private var chunks: [Chunk] = []
    private var nextChunkID: UInt64 = 1

    public init() {}

    public var chunkCount: Int {
        chunks.count
    }

    public var activeSliceCount: Int {
        chunks.reduce(0) { $0 + $1.activeCount }
    }

    public mutating func allocate(
        descriptor: Descriptor,
        capacity: Int,
        makeBacking: () -> Backing?
    ) -> Allocation? {
        guard capacity > 0 else { return nil }
        let chunkIndex: Int
        if let existingIndex = chunks.firstIndex(where: {
            $0.descriptor == descriptor && !$0.freeSlices.isEmpty
        }) {
            chunkIndex = existingIndex
        } else {
            guard let backing = makeBacking() else { return nil }
            let id = nextChunkID
            nextChunkID &+= 1
            let chunk = Chunk(
                id: id,
                descriptor: descriptor,
                backing: backing,
                capacity: capacity,
                freeSlices: Array((0..<capacity).reversed())
            )
            chunks.append(chunk)
            chunkIndex = chunks.count - 1
        }

        guard let slice = chunks[chunkIndex].freeSlices.popLast() else { return nil }
        chunks[chunkIndex].activeCount += 1
        let chunk = chunks[chunkIndex]
        return Allocation(chunkID: chunk.id, backing: chunk.backing, slice: UInt32(slice))
    }

    public mutating func release(_ allocation: Allocation) {
        guard let chunkIndex = chunks.firstIndex(where: { $0.id == allocation.chunkID }) else { return }
        let sliceIndex = Int(allocation.slice)
        guard sliceIndex >= 0, sliceIndex < chunks[chunkIndex].capacity else { return }
        chunks[chunkIndex].freeSlices.append(sliceIndex)
        chunks[chunkIndex].activeCount -= 1
        if chunks[chunkIndex].activeCount <= 0 {
            chunks.remove(at: chunkIndex)
        }
    }

    public mutating func removeAll() {
        chunks.removeAll(keepingCapacity: false)
    }

    public func forEachBacking(_ body: (UInt64, Backing) -> Void) {
        for chunk in chunks {
            body(chunk.id, chunk.backing)
        }
    }

    public mutating func removeChunks(withIDs ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        chunks.removeAll { ids.contains($0.id) }
    }
}
