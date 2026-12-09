import Foundation

/// Bookkeeping for a cache bounded by bytes, not by entries: which keys are
/// in it, what each costs, and which to evict (least recently used first)
/// to stay under `capacity`. The values themselves live wherever the app
/// keeps them (a tab's snapshot image); this decides only what goes.
public struct ByteBudgetLRU<Key: Hashable & Sendable>: Sendable {
    public let capacity: UInt64
    public private(set) var totalBytes: UInt64 = 0
    private var costs: [Key: UInt64] = [:]
    /// Least recently used first.
    private var order: [Key] = []

    public init(capacity: UInt64) {
        self.capacity = capacity
    }

    public var count: Int { costs.count }

    public func contains(_ key: Key) -> Bool { costs[key] != nil }

    /// Records |key| at |cost| bytes as the most recently used entry and
    /// returns the keys to evict to fit, oldest first. An entry larger than
    /// the whole capacity is evicted itself.
    public mutating func insert(_ key: Key, cost: UInt64) -> [Key] {
        remove(key)
        costs[key] = cost
        order.append(key)
        totalBytes += cost
        var evicted: [Key] = []
        while totalBytes > capacity, let oldest = order.first {
            remove(oldest)
            evicted.append(oldest)
        }
        return evicted
    }

    /// Marks |key| as just used.
    public mutating func touch(_ key: Key) {
        guard costs[key] != nil, let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }

    public mutating func remove(_ key: Key) {
        guard let cost = costs.removeValue(forKey: key) else { return }
        totalBytes -= cost
        order.removeAll { $0 == key }
    }
}
