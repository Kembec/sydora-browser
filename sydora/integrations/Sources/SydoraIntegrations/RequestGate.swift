import Foundation

/// Why a fetch gave no value.
public enum FetchFailure: Sendable, Equatable {
    /// No connection, timeout (status 0).
    case network
    /// 5xx.
    case server
    /// 429, or 403 from a rate limit: wait longer, even when the user asks.
    case rateLimited
    /// The answer could not be read (the site changed): no backoff.
    case badResponse
    /// Skipped: this identity is backing off after failures.
    case backingOff
    /// The caller went away, or the integration was stopped.
    case cancelled

    /// Failures that should slow the next attempts down.
    var backsOff: Bool { self == .network || self == .server || self == .rateLimited }
}

public enum FetchResult<Value: Sendable>: Sendable {
    case value(Value)
    case failed(FetchFailure)

    public var value: Value? {
        if case .value(let value) = self { return value }
        return nil
    }

    public var failure: FetchFailure? {
        if case .failed(let failure) = self { return failure }
        return nil
    }
}

/// Exponential backoff with jitter, per partition (an identity: a browser
/// profile). Seconds.
public struct BackoffPolicy: Equatable, Sendable {
    public var base: TimeInterval = 30
    public var cap: TimeInterval = 1800
    public var rateLimitBase: TimeInterval = 300
    public var rateLimitCap: TimeInterval = 3600
    /// ± this fraction, so identities that failed together don't retry together.
    public var jitter: Double = 0.2

    public init() {}

    func delay(failures: Int, rateLimited: Bool, random: Double) -> TimeInterval {
        let base = rateLimited ? rateLimitBase : self.base
        let cap = rateLimited ? rateLimitCap : self.cap
        let raw = min(cap, base * pow(2, Double(max(0, failures - 1))))
        return raw * (1 + jitter * (random * 2 - 1))
    }
}

/// The shared door every request of an integration goes through: at most
/// `maxConcurrent` at once (user requests first, then FIFO), and no
/// background requests for an identity that is backing off.
/// Main-actor bound: it is bookkeeping, never blocking work.
@MainActor
public final class RequestGate {
    public enum Priority: Int, Sendable, Comparable {
        case background = 0, user = 1
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Backoff: Equatable, Sendable {
        public var failures: Int
        public var until: TimeInterval
        public var rateLimited: Bool
    }

    /// Changing it takes effect at once: more room starts waiting requests,
    /// less lets running ones finish.
    public var maxConcurrent: Int {
        didSet { pump() }
    }
    public var backoffPolicy = BackoffPolicy()
    public private(set) var inFlight = 0
    /// The highest `inFlight` seen (tests and the benchmark read it).
    public private(set) var peakInFlight = 0
    public var waiting: Int { queue.count }

    /// A waiter's priority, which its owner may raise while it waits (a
    /// user joins a queued background request).
    @MainActor public final class Ticket {
        public var priority: Priority
        public init(_ priority: Priority) { self.priority = priority }
    }

    private var queue: [(id: UInt64, ticket: Ticket, resume: CheckedContinuation<Bool, Never>)] = []
    private var nextID: UInt64 = 0
    /// Ids handed out whose waiter is not queued yet, and those of them
    /// cancelled in that gap. Both stay tiny: an id leaves at once.
    private var pending: Set<UInt64> = []
    private var cancelledEarly: Set<UInt64> = []
    private var backoffs: [String: Backoff] = [:]
    private let random: @Sendable () -> Double

    public init(maxConcurrent: Int, random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.maxConcurrent = maxConcurrent
        self.random = random
    }

    /// Waits for a slot. False when the task was cancelled while waiting
    /// (no slot is held then). Every true must be paired with `release()`.
    public func acquire(_ priority: Priority) async -> Bool {
        await acquire(Ticket(priority))
    }

    /// The same, with a ticket whose priority can rise while it waits.
    public func acquire(_ ticket: Ticket) async -> Bool {
        if Task.isCancelled { return false }
        if inFlight < maxConcurrent && waiting == 0 {
            take()
            return true
        }
        nextID += 1
        let id = nextID
        pending.insert(id)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending.remove(id)
                if cancelledEarly.remove(id) != nil {
                    continuation.resume(returning: false)
                    return
                }
                queue.append((id, ticket, continuation))
                pump()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    public func release() {
        precondition(inFlight > 0, "release without acquire")
        inFlight -= 1
        pump()
    }

    private func take() {
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
    }

    private func cancel(_ id: UInt64) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index).resume.resume(returning: false)
            return
        }
        // Cancelled before it was queued: refuse it when it arrives. An id
        // already served holds its slot; its owner releases it.
        if pending.contains(id) { cancelledEarly.insert(id) }
    }

    /// Highest priority first, then first come.
    private func pump() {
        while inFlight < maxConcurrent, !queue.isEmpty {
            let top = queue.map(\.ticket.priority).max()!
            let index = queue.firstIndex { $0.ticket.priority == top }!
            let waiter = queue.remove(at: index)
            take()
            waiter.resume.resume(returning: true)
        }
    }

    // MARK: Backoff

    /// The partition's backoff at `now`, if it is still waiting.
    public func backoff(_ partition: String, now: TimeInterval) -> Backoff? {
        guard let backoff = backoffs[partition], backoff.until > now else { return nil }
        return backoff
    }

    /// Records how a request of this partition ended.
    public func record(_ partition: String, failure: FetchFailure?, now: TimeInterval) {
        guard let failure else {
            backoffs[partition] = nil
            return
        }
        guard failure.backsOff else { return }
        var backoff = backoffs[partition] ?? Backoff(failures: 0, until: now, rateLimited: false)
        backoff.failures += 1
        backoff.rateLimited = backoff.rateLimited || failure == .rateLimited
        let delay = backoffPolicy.delay(failures: backoff.failures, rateLimited: backoff.rateLimited, random: random())
        backoff.until = max(backoff.until, now + delay)
        backoffs[partition] = backoff
    }

    /// Forgets every backoff (the integration stopped).
    public func resetBackoff() {
        backoffs.removeAll()
    }
}
