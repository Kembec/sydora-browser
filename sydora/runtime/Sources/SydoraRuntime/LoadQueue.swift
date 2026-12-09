import Foundation

/// Who asked for a background load, most important last.
public enum LoadPriority: Int, Sendable, Codable, Comparable, CaseIterable {
    /// Speculative: a page Sydora expects to be needed (not used yet).
    case prewarm = 0
    /// One of many: a whole folder loaded with ⌘-click.
    case bulk = 1
    /// An agent's tool needs the page.
    case agent = 2
    /// The user asked for this one page.
    case user = 3

    public static func < (lhs: LoadPriority, rhs: LoadPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct LoadRequest: Sendable, Equatable {
    public var pageID: UUID
    public var priority: LoadPriority
    /// What the load belongs to (its space): `cancel(group:)` drops what a
    /// left space no longer needs.
    public var group: String
    public var enqueuedAt: Date
    public var startedAt: Date?

    public init(pageID: UUID, priority: LoadPriority, group: String, enqueuedAt: Date) {
        self.pageID = pageID
        self.priority = priority
        self.group = group
        self.enqueuedAt = enqueuedAt
    }
}

/// Background page loads with a concurrency limit: no navigation storms
/// when a folder of fifty tabs is loaded at once. Higher priority first,
/// then first come, first served. The app starts what `next` returns and
/// reports each load's end with `finished`; a load that never reports ends
/// after `timeout` (a page that never stops loading must not block the
/// queue).
public struct LoadQueue: Sendable {
    public private(set) var pending: [LoadRequest] = []
    public private(set) var running: [UUID: LoadRequest] = [:]
    /// Loads at once, all priorities together. The app lowers it under
    /// memory pressure.
    public var maxConcurrent: Int
    /// Of those, at most this many for agents: the user's own loads always
    /// find a slot.
    public var maxAgentConcurrent: Int
    public var timeout: TimeInterval

    public init(maxConcurrent: Int = 4, maxAgentConcurrent: Int = 2, timeout: TimeInterval = 10) {
        self.maxConcurrent = maxConcurrent
        self.maxAgentConcurrent = maxAgentConcurrent
        self.timeout = timeout
    }

    /// Queues a load. A page already queued keeps its place and takes the
    /// higher priority; one already loading is not queued again. Returns
    /// whether anything changed.
    @discardableResult
    public mutating func enqueue(_ request: LoadRequest) -> Bool {
        guard running[request.pageID] == nil else { return false }
        if let index = pending.firstIndex(where: { $0.pageID == request.pageID }) {
            guard request.priority > pending[index].priority else { return false }
            pending[index].priority = request.priority
            return true
        }
        pending.append(request)
        return true
    }

    /// The loads to start now (moved to `running`).
    public mutating func next(now: Date) -> [LoadRequest] {
        expire(now: now)
        var started: [LoadRequest] = []
        while running.count < maxConcurrent {
            let agents = running.values.filter { $0.priority == .agent }.count
            let order = pending.indices.sorted { lhs, rhs in
                let left = pending[lhs], right = pending[rhs]
                return left.priority != right.priority ? left.priority > right.priority : lhs < rhs
            }
            guard let index = order.first(where: { pending[$0].priority != .agent || agents < maxAgentConcurrent }) else { break }
            var request = pending.remove(at: index)
            request.startedAt = now
            running[request.pageID] = request
            started.append(request)
        }
        return started
    }

    /// A load ended (loaded, failed, or its tab closed or went away).
    @discardableResult
    public mutating func finished(_ pageID: UUID) -> LoadRequest? {
        running.removeValue(forKey: pageID)
    }

    /// Drops queued loads of |group| up to |priority| (default: the
    /// speculative ones) that have not started. Returns the dropped pages.
    @discardableResult
    public mutating func cancel(group: String, upTo priority: LoadPriority = .prewarm) -> [UUID] {
        let dropped = pending.filter { $0.group == group && $0.priority <= priority }.map(\.pageID)
        pending.removeAll { $0.group == group && $0.priority <= priority }
        return dropped
    }

    /// Drops a page's queued load (its tab closed or was shown).
    @discardableResult
    public mutating func cancel(page pageID: UUID) -> Bool {
        let before = pending.count
        pending.removeAll { $0.pageID == pageID }
        return pending.count != before
    }

    /// Ends running loads older than `timeout`; returns them.
    @discardableResult
    public mutating func expire(now: Date) -> [UUID] {
        let stale = running.values.filter { ($0.startedAt ?? now).addingTimeInterval(timeout) <= now }.map(\.pageID)
        for id in stale { running[id] = nil }
        return stale
    }

    public func isQueued(_ pageID: UUID) -> Bool { pending.contains { $0.pageID == pageID } }
    public func isRunning(_ pageID: UUID) -> Bool { running[pageID] != nil }
}
