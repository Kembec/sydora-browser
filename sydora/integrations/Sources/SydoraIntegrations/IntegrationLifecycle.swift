import Foundation

/// How much an integration (an internal tool: Live Folders, the agent
/// inspector, later the Git client) is allowed to do right now.
///
/// | State | Does |
/// |---|---|
/// | dormant | disabled or nothing to show: no timers, no tasks, no cache |
/// | cached | keeps what it last fetched; works only when asked (shown, clicked) |
/// | background | the strictly necessary periodic work, at a slow cadence |
/// | active | visible and in use: normal cadence |
/// | busy | an explicit operation the user started is running |
public enum IntegrationState: Int, Comparable, Sendable, CaseIterable, CustomStringConvertible {
    case dormant, cached, background, active, busy

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var description: String {
        switch self {
        case .dormant: "dormant"
        case .cached: "cached"
        case .background: "background"
        case .active: "active"
        case .busy: "busy"
        }
    }
}

/// macOS memory pressure, as `DispatchSource.makeMemoryPressureSource` reports it.
public enum PressureLevel: Int, Comparable, Sendable {
    case normal, warning, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// `ProcessInfo.ThermalState`, without Foundation's type so tests can build it.
public enum ThermalLevel: Int, Comparable, Sendable {
    case nominal, fair, serious, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What the app knows when it asks an integration's lifecycle to decide.
public struct IntegrationSignals: Equatable, Sendable {
    /// The user has it on (a setting, or the feature exists at all).
    public var enabled = true
    /// It has something to do: at least one consumer (a live folder, an
    /// open inspector). Without consumers an enabled integration is dormant.
    public var hasWork = false
    /// Something of it is on screen (a live folder in a shown space).
    public var visible = false
    /// The app is frontmost (the user is here).
    public var appActive = false
    /// User-started operations in flight (a click on "refresh").
    public var explicitOperations = 0
    public var pressure = PressureLevel.normal
    public var thermal = ThermalLevel.nominal
    public var lowPower = false

    public init(enabled: Bool = true, hasWork: Bool = false, visible: Bool = false, appActive: Bool = false,
                explicitOperations: Int = 0, pressure: PressureLevel = .normal, thermal: ThermalLevel = .nominal,
                lowPower: Bool = false) {
        self.enabled = enabled
        self.hasWork = hasWork
        self.visible = visible
        self.appActive = appActive
        self.explicitOperations = explicitOperations
        self.pressure = pressure
        self.thermal = thermal
        self.lowPower = lowPower
    }

    /// The Mac asks for less work: memory warning, hot, or Low Power Mode.
    var constrained: Bool { pressure >= .warning || thermal >= .serious || lowPower }
    /// The Mac needs every resource back: only explicit work runs.
    var severe: Bool { pressure == .critical || thermal == .critical }
}

/// An integration's cadence and limits per state. Intervals in seconds.
public struct IntegrationPolicy: Equatable, Sendable {
    /// Periodic refresh while active; nil = only on demand.
    public var activeInterval: TimeInterval?
    /// Periodic refresh in the background; nil = no background work at all
    /// (the integration goes to `cached` instead).
    public var backgroundInterval: TimeInterval?
    /// Hysteresis: how long an integration that was visible stays active
    /// after it is hidden, so quick space switches don't flap its state.
    public var demoteAfter: TimeInterval
    /// Hysteresis: how long the Mac must be unconstrained again before
    /// background work resumes after pressure, heat or Low Power Mode.
    public var recoverAfter: TimeInterval
    /// Concurrent requests while active / busy, and in the background or cached.
    public var activeConcurrency: Int
    public var backgroundConcurrency: Int
    /// Factor applied to the active interval while the Mac is constrained.
    public var constrainedStretch: Double

    public init(activeInterval: TimeInterval?, backgroundInterval: TimeInterval?, demoteAfter: TimeInterval,
                recoverAfter: TimeInterval, activeConcurrency: Int, backgroundConcurrency: Int,
                constrainedStretch: Double = 2) {
        self.activeInterval = activeInterval
        self.backgroundInterval = backgroundInterval
        self.demoteAfter = demoteAfter
        self.recoverAfter = recoverAfter
        self.activeConcurrency = activeConcurrency
        self.backgroundConcurrency = backgroundConcurrency
        self.constrainedStretch = constrainedStretch
    }
}

/// What the integration may do in its current state.
public struct IntegrationSchedule: Equatable, Sendable {
    public var state: IntegrationState
    /// Seconds between periodic refreshes; nil = no timer.
    public var refreshInterval: TimeInterval?
    /// Requests at once; 0 = none.
    public var maxConcurrency: Int
    /// Whether it keeps its cache (false only when dormant: everything is released).
    public var keepsCache: Bool
}

/// The deterministic state machine behind every integration. Same signals
/// and time in, same state out; time is always passed in. A value type:
/// the integration owns it and applies the schedule it returns.
public struct IntegrationLifecycle: Sendable {
    public let id: String
    public var policy: IntegrationPolicy
    public private(set) var state = IntegrationState.dormant
    /// State changes so far (for tests and the log: flapping shows here).
    public private(set) var transitions = 0
    private var lastVisibleAt: TimeInterval?
    private var lastConstrainedAt: TimeInterval?
    private var lastSignals = IntegrationSignals()
    private var lastNow: TimeInterval = 0

    public init(id: String, policy: IntegrationPolicy) {
        self.id = id
        self.policy = policy
    }

    /// Decides the state for these signals at `now` and returns it.
    @discardableResult
    public mutating func update(_ signals: IntegrationSignals, now: TimeInterval) -> IntegrationState {
        // The previous signals held until now: if the integration was shown
        // until this moment, it was visible now (hysteresis counts from
        // when it was hidden, not from the last update).
        if lastSignals.visible && lastSignals.appActive { lastVisibleAt = now }
        if lastSignals.constrained { lastConstrainedAt = now }
        lastSignals = signals
        lastNow = now
        if signals.constrained { lastConstrainedAt = now }
        let next = decide(signals, now: now)
        if signals.visible && signals.appActive { lastVisibleAt = now }
        if next != state {
            state = next
            transitions += 1
        }
        return state
    }

    /// Still recovering from pressure, heat or Low Power Mode.
    private func constrained(_ signals: IntegrationSignals, now: TimeInterval) -> Bool {
        if signals.constrained { return true }
        guard let last = lastConstrainedAt else { return false }
        return now - last < policy.recoverAfter
    }

    private func decide(_ signals: IntegrationSignals, now: TimeInterval) -> IntegrationState {
        guard signals.enabled, signals.hasWork else { return .dormant }
        if signals.explicitOperations > 0 { return .busy }
        // Critical pressure or heat: nothing periodic, only what is asked.
        if signals.severe { return .cached }
        if signals.visible && signals.appActive { return .active }
        // Just hidden (a quick space switch, ⌘Tab away and back): stay active.
        if state >= .active, let seen = lastVisibleAt, now - seen < policy.demoteAfter { return .active }
        if policy.backgroundInterval == nil || constrained(signals, now: now) { return .cached }
        return .background
    }

    /// When a hysteresis window ends and the state may change without any
    /// new signal: the owner must call `update` again then (a timer).
    /// Nil when nothing is pending.
    public var reconsiderAt: TimeInterval? {
        var times: [TimeInterval] = []
        if state == .active, !(lastSignals.visible && lastSignals.appActive), let seen = lastVisibleAt {
            times.append(seen + policy.demoteAfter)
        }
        if !lastSignals.constrained, let last = lastConstrainedAt, lastNow - last < policy.recoverAfter {
            times.append(last + policy.recoverAfter)
        }
        return times.min()
    }

    public var schedule: IntegrationSchedule {
        let stretched = constrained(lastSignals, now: lastNow) ? policy.constrainedStretch : 1
        switch state {
        case .dormant:
            return IntegrationSchedule(state: state, refreshInterval: nil, maxConcurrency: 0, keepsCache: false)
        case .cached:
            return IntegrationSchedule(state: state, refreshInterval: nil,
                                       maxConcurrency: policy.backgroundConcurrency, keepsCache: true)
        case .background:
            return IntegrationSchedule(state: state, refreshInterval: policy.backgroundInterval,
                                       maxConcurrency: policy.backgroundConcurrency, keepsCache: true)
        case .active, .busy:
            return IntegrationSchedule(state: state, refreshInterval: policy.activeInterval.map { $0 * stretched },
                                       maxConcurrency: policy.activeConcurrency, keepsCache: true)
        }
    }
}
