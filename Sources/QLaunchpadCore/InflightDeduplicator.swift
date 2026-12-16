import Foundation

/// Coalesces concurrent asynchronous requests sharing the same key so only the
/// first caller executes the work while subsequent callers join its callback list.
public struct InflightDeduplicator<Key: Hashable, Callback> {
    private struct Request {
        let id: UUID
        var callbacks: [Callback]
    }

    private var requests: [Key: Request] = [:]

    public var count: Int { requests.count }

    public init() {}

    public func contains(_ key: Key) -> Bool {
        requests[key] != nil
    }

    public func isCurrent(key: Key, id: UUID) -> Bool {
        requests[key]?.id == id
    }

    /// Returns a new request UUID if the caller should execute the work, or `nil`
    /// if the callback was attached to an already in-flight request.
    public mutating func beginOrJoin(key: Key, callback: Callback) -> UUID? {
        if var existing = requests[key] {
            existing.callbacks.append(callback)
            requests[key] = existing
            return nil
        }
        let id = UUID()
        requests[key] = Request(id: id, callbacks: [callback])
        return id
    }

    /// Completes and removes the in-flight request if `id` still matches.
    public mutating func complete(key: Key, id: UUID) -> [Callback]? {
        guard requests[key]?.id == id else { return nil }
        return requests.removeValue(forKey: key)?.callbacks
    }

    public mutating func cancelAll() {
        requests.removeAll(keepingCapacity: true)
    }
}
