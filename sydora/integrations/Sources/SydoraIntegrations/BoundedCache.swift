import Foundation

/// A cache that never holds more than `capacity` entries; the least
/// recently used goes first. Every integration cache is one of these (or
/// has an equivalent bound): nothing grows with the length of a session.
public struct BoundedCache<Key: Hashable, Value> {
    public let capacity: Int
    private var entries: [Key: (value: Value, used: UInt64)] = [:]
    private var tick: UInt64 = 0
    public private(set) var evictions = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    public var count: Int { entries.count }

    public mutating func get(_ key: Key) -> Value? {
        guard let entry = entries[key] else { return nil }
        tick += 1
        entries[key] = (entry.value, tick)
        return entry.value
    }

    /// Reads without counting as a use.
    public func peek(_ key: Key) -> Value? {
        entries[key]?.value
    }

    public mutating func set(_ key: Key, _ value: Value) {
        tick += 1
        entries[key] = (value, tick)
        // O(n) eviction: caches here hold hundreds of entries, not millions.
        while entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
            evictions += 1
        }
    }

    public mutating func remove(_ key: Key) {
        entries[key] = nil
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}
