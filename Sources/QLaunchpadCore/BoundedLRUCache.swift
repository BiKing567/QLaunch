/// Generic bounded LRU cache supporting entry-count limits and optional byte/cost limits.
public struct BoundedLRUCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
        var tick: UInt64
    }

    public let capacity: Int
    public let costLimit: Int?
    public private(set) var totalCost: Int = 0

    private var entries: [Key: Entry] = [:]
    private var clock: UInt64 = 0

    public var count: Int { entries.count }

    public init(capacity: Int, costLimit: Int? = nil) {
        self.capacity = max(1, capacity)
        self.costLimit = costLimit.map { max(1, $0) }
    }

    public mutating func get(_ key: Key) -> Value? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.tick = clock
        entries[key] = entry
        return entry.value
    }

    public mutating func set(_ key: Key, value: Value, cost: Int = 0) {
        let normalizedCost = max(0, cost)
        if let costLimit, normalizedCost > costLimit {
            removeValue(forKey: key)
            return
        }

        if let existing = entries.removeValue(forKey: key) {
            totalCost -= existing.cost
        }

        while entries.count >= capacity || (costLimit.map { totalCost + normalizedCost > $0 } ?? false) {
            guard let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key,
                  let removed = entries.removeValue(forKey: oldest) else {
                break
            }
            totalCost -= removed.cost
        }

        clock &+= 1
        entries[key] = Entry(value: value, cost: normalizedCost, tick: clock)
        totalCost += normalizedCost
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = entries.removeValue(forKey: key) else { return nil }
        totalCost -= removed.cost
        return removed.value
    }

    public mutating func removeAll(keepingCapacity: Bool = true) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        totalCost = 0
    }

    public mutating func removeWhere(_ predicate: (Key) -> Bool) {
        for key in entries.keys where predicate(key) {
            if let removed = entries.removeValue(forKey: key) {
                totalCost -= removed.cost
            }
        }
    }

    public mutating func firstValue(where predicate: (Key) -> Bool) -> Value? {
        guard let key = entries.keys.first(where: predicate) else { return nil }
        return get(key)
    }

    public func keys(where predicate: (Key) -> Bool) -> [Key] {
        entries.keys.filter(predicate)
    }
}
