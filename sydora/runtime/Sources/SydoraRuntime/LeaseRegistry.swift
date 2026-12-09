import Foundation

/// Why someone holds a page.
public enum LeaseReason: String, Sendable, Codable, CaseIterable {
    /// An agent's tool call works on the page (read, click, type, look).
    case agent
    /// The page's DevTools were opened from Sydora.
    case devtools
    /// The user asked to keep it (reserved for a future command).
    case user
    /// A self-test or benchmark holds it.
    case test
}

/// A temporary claim on a page: while it holds, the governor neither
/// freezes nor hibernates the page. Leases always expire; a holder that
/// keeps working renews its lease, one that crashes or forgets simply lets
/// it run out.
public struct Lease: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let pageID: UUID
    public let owner: String
    public let reason: LeaseReason
    public let acquiredAt: Date
    public internal(set) var expiresAt: Date
}

/// Every lease, with acquisition, renewal, release, cancellation by owner
/// and expiry. Deterministic: time is always passed in.
public struct LeaseRegistry: Sendable {
    public private(set) var leases: [UInt64: Lease] = [:]
    private var nextID: UInt64 = 1
    /// Backpressure: an owner holds at most this many leases; more are
    /// refused (acquire returns nil) until it releases some.
    public var maxPerOwner: Int
    /// The longest a lease may run before it must be renewed.
    public var maxDuration: TimeInterval

    public init(maxPerOwner: Int = 32, maxDuration: TimeInterval = 3600) {
        self.maxPerOwner = maxPerOwner
        self.maxDuration = maxDuration
    }

    /// A lease on |pageID| for |duration| seconds. The same owner asking
    /// again for the same page and reason renews its lease (same id).
    /// nil when the owner is at its limit.
    public mutating func acquire(page pageID: UUID, owner: String, reason: LeaseReason,
                                 duration: TimeInterval, now: Date) -> Lease? {
        let duration = min(max(duration, 0), maxDuration)
        if let existing = leases.values.first(where: {
            $0.pageID == pageID && $0.owner == owner && $0.reason == reason && $0.expiresAt > now
        }) {
            var renewed = existing
            renewed.expiresAt = max(existing.expiresAt, now.addingTimeInterval(duration))
            leases[existing.id] = renewed
            return renewed
        }
        guard leases.values.filter({ $0.owner == owner && $0.expiresAt > now }).count < maxPerOwner else { return nil }
        let lease = Lease(id: nextID, pageID: pageID, owner: owner, reason: reason, acquiredAt: now,
                          expiresAt: now.addingTimeInterval(duration))
        nextID += 1
        leases[lease.id] = lease
        return lease
    }

    /// Extends a live lease; false when it is gone or expired.
    @discardableResult
    public mutating func renew(_ id: UInt64, duration: TimeInterval, now: Date) -> Bool {
        guard var lease = leases[id], lease.expiresAt > now else { return false }
        lease.expiresAt = max(lease.expiresAt, now.addingTimeInterval(min(max(duration, 0), maxDuration)))
        leases[id] = lease
        return true
    }

    /// Gives a lease back. Returns it, or nil if it was already gone.
    @discardableResult
    public mutating func release(_ id: UInt64) -> Lease? {
        leases.removeValue(forKey: id)
    }

    /// Everything |owner| holds, given back at once (a chat closed, an agent
    /// failed or was cancelled).
    @discardableResult
    public mutating func releaseAll(owner: String) -> [Lease] {
        let gone = leases.values.filter { $0.owner == owner }
        for lease in gone { leases[lease.id] = nil }
        return gone.sorted { $0.id < $1.id }
    }

    /// Every lease on |pageID| (the page closed).
    @discardableResult
    public mutating func releaseAll(page pageID: UUID) -> [Lease] {
        let gone = leases.values.filter { $0.pageID == pageID }
        for lease in gone { leases[lease.id] = nil }
        return gone.sorted { $0.id < $1.id }
    }

    /// Drops the leases that ran out by |now| and returns them.
    @discardableResult
    public mutating func expire(now: Date) -> [Lease] {
        let gone = leases.values.filter { $0.expiresAt <= now }
        for lease in gone { leases[lease.id] = nil }
        return gone.sorted { $0.id < $1.id }
    }

    /// The live leases on |pageID|.
    public func leases(on pageID: UUID, now: Date) -> [Lease] {
        leases.values.filter { $0.pageID == pageID && $0.expiresAt > now }.sorted { $0.id < $1.id }
    }

    public func isHeld(_ pageID: UUID, now: Date) -> Bool {
        leases.values.contains { $0.pageID == pageID && $0.expiresAt > now }
    }

    /// Pages with at least one live lease.
    public func heldPages(now: Date) -> Set<UUID> {
        Set(leases.values.filter { $0.expiresAt > now }.map(\.pageID))
    }
}
