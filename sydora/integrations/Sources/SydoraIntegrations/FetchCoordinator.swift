import Foundation

/// Counters of a coordinator, for tests, the benchmark and the log.
public struct FetchStats: Equatable, Sendable {
    /// Fetches that really ran (each is one network request or more).
    public var started = 0
    /// Callers served by a fetch already running for the same key.
    public var coalesced = 0
    /// Callers served from the cache.
    public var cacheHits = 0
    /// Callers that went away before their answer (their result is not delivered).
    public var cancelledWaiters = 0
    /// Fetches dropped before they started because nobody waited any more.
    public var droppedBeforeStart = 0
    /// Answers that arrived after `reset()` and were thrown away.
    public var staleDropped = 0
    /// Calls refused because their identity was backing off.
    public var backoffSkips = 0
    public init() {}
}

/// One answer per key at a time, shared by everyone who asks.
///
/// - Single flight: callers asking for a key that is being fetched wait for
///   that fetch instead of starting another.
/// - Bounded cache with a freshness per value (`ttl`); callers say how old an
///   answer they accept (`maxAge`).
/// - Every fetch goes through a shared `RequestGate`: concurrency limit and
///   per-partition backoff. The partition is the identity (a browser
///   profile) and must be part of the key, so two identities never share
///   an answer.
/// - Cancellation: a caller that goes away stops waiting at once; a fetch
///   nobody waits for any more is not started. One already running finishes
///   (the network layer can't stop it) and fills the cache.
/// - `reset()` drops the cache and every answer still on its way.
@MainActor
public final class FetchCoordinator<Key: Hashable & Sendable, Value: Sendable> {
    public typealias Fetch = @MainActor (Key) async -> FetchResult<Value>

    private struct Stored {
        let value: Value
        let at: TimeInterval
        let ttl: TimeInterval
    }

    @MainActor private final class Flight {
        let key: Key
        let epoch: Int
        let ticket: RequestGate.Ticket
        var waiters: [UInt64: CheckedContinuation<FetchResult<Value>, Never>] = [:]
        var started = false
        var task: Task<Void, Never>?
        init(key: Key, epoch: Int, priority: RequestGate.Priority) {
            self.key = key
            self.epoch = epoch
            ticket = RequestGate.Ticket(priority)
        }
    }

    private let gate: RequestGate
    private let partition: (Key) -> String
    private let ttl: (Value) -> TimeInterval
    private let fetch: Fetch
    private let clock: () -> TimeInterval
    private var cache: BoundedCache<Key, Stored>
    private var flights: [Key: Flight] = [:]
    private var epoch = 0
    private var nextWaiter: UInt64 = 0
    public private(set) var stats = FetchStats()

    public init(gate: RequestGate, capacity: Int, partition: @escaping (Key) -> String,
                ttl: @escaping (Value) -> TimeInterval, clock: @escaping () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
                fetch: @escaping Fetch) {
        self.gate = gate
        self.partition = partition
        self.ttl = ttl
        self.clock = clock
        self.fetch = fetch
        cache = BoundedCache(capacity: capacity)
    }

    public var cachedCount: Int { cache.count }
    public var runningCount: Int { flights.count }

    /// The value for `key`: from the cache if it is at most `maxAge` seconds
    /// old (and within its own ttl), else from the fetch running for it,
    /// else from a new fetch.
    public func value(for key: Key, priority: RequestGate.Priority = .background,
                      maxAge: TimeInterval = .infinity) async -> FetchResult<Value> {
        let now = clock()
        if let stored = cache.get(key), now - stored.at <= min(stored.ttl, maxAge) {
            stats.cacheHits += 1
            return .value(stored.value)
        }
        if let flight = flights[key] {
            stats.coalesced += 1
            // A user joining a queued background fetch lifts it to the front.
            if priority > flight.ticket.priority { flight.ticket.priority = priority }
            return await wait(for: flight, key: key)
        }
        if let backoff = gate.backoff(partition(key), now: now), priority == .background || backoff.rateLimited {
            stats.backoffSkips += 1
            return .failed(.backingOff)
        }
        if Task.isCancelled { return .failed(.cancelled) }
        let flight = Flight(key: key, epoch: epoch, priority: priority)
        flights[key] = flight
        flight.task = Task { await self.run(flight, key: key) }
        return await wait(for: flight, key: key)
    }

    /// The cached value without fetching, however old (to show while a
    /// refresh runs, or after it failed).
    public func cached(_ key: Key) -> Value? {
        cache.peek(key)?.value
    }

    /// Drops the cache and every answer on its way; waiting callers get
    /// `.cancelled`. Used when the integration goes dormant.
    public func reset() {
        epoch += 1
        cache.removeAll()
        let running = flights
        flights.removeAll()
        for (_, flight) in running {
            if !flight.started { flight.task?.cancel() }
            for (_, waiter) in flight.waiters { waiter.resume(returning: .failed(.cancelled)) }
            flight.waiters.removeAll()
        }
    }

    private func run(_ flight: Flight, key: Key) async {
        guard await gate.acquire(flight.ticket) else {
            finish(flight, key: key, .failed(.cancelled))
            return
        }
        // Everyone left while it queued, or it was reset.
        if flight.waiters.isEmpty || flight.epoch != epoch {
            gate.release()
            finish(flight, key: key, .failed(.cancelled))
            return
        }
        // The identity started backing off while this request queued (the
        // network went away): background requests queued behind stay unsent.
        if let backoff = gate.backoff(partition(key), now: clock()),
           flight.ticket.priority == .background || backoff.rateLimited {
            gate.release()
            stats.backoffSkips += 1
            finish(flight, key: key, .failed(.backingOff))
            return
        }
        flight.started = true
        stats.started += 1
        let result = await fetch(key)
        gate.release()
        guard flight.epoch == epoch else {
            stats.staleDropped += 1
            finish(flight, key: key, .failed(.cancelled))
            return
        }
        gate.record(partition(key), failure: result.failure, now: clock())
        if case .value(let value) = result {
            cache.set(key, Stored(value: value, at: clock(), ttl: ttl(value)))
        }
        finish(flight, key: key, result)
    }

    private func finish(_ flight: Flight, key: Key, _ result: FetchResult<Value>) {
        if flights[key] === flight { flights[key] = nil }
        let waiters = flight.waiters
        flight.waiters.removeAll()
        for (_, waiter) in waiters { waiter.resume(returning: result) }
    }

    private func wait(for flight: Flight, key: Key) async -> FetchResult<Value> {
        nextWaiter += 1
        let id = nextWaiter
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failed(.cancelled))
                    stats.cancelledWaiters += 1
                    leave(flight)
                    return
                }
                flight.waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.drop(id, from: flight) }
        }
    }

    private func drop(_ id: UInt64, from flight: Flight) {
        guard let waiter = flight.waiters.removeValue(forKey: id) else { return }
        stats.cancelledWaiters += 1
        waiter.resume(returning: .failed(.cancelled))
        leave(flight)
    }

    /// A flight nobody waits for and that has not started is not started.
    private func leave(_ flight: Flight) {
        guard flight.waiters.isEmpty, !flight.started else { return }
        stats.droppedBeforeStart += 1
        // New callers start a new fetch instead of joining a cancelled one.
        if flights[flight.key] === flight { flights[flight.key] = nil }
        flight.task?.cancel()
    }
}
