import Foundation

/// The system's memory pressure, as macOS reports it.
public enum MemoryPressure: Int, Sendable, Codable, Comparable, CaseIterable, CustomStringConvertible {
    case normal = 0, warning = 1, critical = 2

    public static func < (lhs: MemoryPressure, rhs: MemoryPressure) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .normal: "normal"
        case .warning: "warning"
        case .critical: "critical"
        }
    }
}

/// The pressure the governor acts on, with hysteresis: it rises at once and
/// falls one step at a time, only after the system has reported a lower
/// level for `calmDown` seconds. Brief dips do not make the governor undo
/// what it just did, and a burst of events does not make it oscillate.
public struct PressureState: Sendable, Equatable {
    public private(set) var level: MemoryPressure = .normal
    /// The level the system reported last.
    public private(set) var reported: MemoryPressure = .normal
    /// When the system last reported a level at or above `level`.
    public private(set) var heldSince: Date = .distantPast
    public var calmDown: TimeInterval

    public init(calmDown: TimeInterval = 120) {
        self.calmDown = calmDown
    }

    /// The system reported |pressure| at |now|. Returns whether the
    /// effective level changed.
    @discardableResult
    public mutating func observe(_ pressure: MemoryPressure, at now: Date) -> Bool {
        reported = pressure
        if pressure >= level {
            let changed = pressure != level
            level = pressure
            heldSince = now
            return changed
        }
        return update(at: now)
    }

    /// Lets the level fall when the system has been calmer for long enough.
    @discardableResult
    public mutating func update(at now: Date) -> Bool {
        guard reported < level, now.timeIntervalSince(heldSince) >= calmDown else { return false }
        level = MemoryPressure(rawValue: level.rawValue - 1) ?? .normal
        heldSince = now
        return true
    }
}

/// How much memory Sydora and its helper processes may hold before the
/// governor starts giving pages back: above `highWater` it hibernates the
/// least valuable background pages until the footprint is expected to be
/// under `lowWater`. The gap between the two is the hysteresis.
public struct MemoryBudget: Sendable, Equatable, CustomStringConvertible {
    public var highWater: UInt64
    public var lowWater: UInt64

    public init(highWater: UInt64, lowWater: UInt64) {
        self.highWater = highWater
        self.lowWater = min(lowWater, highWater)
    }

    public var description: String {
        "high=\(highWater / 1_048_576)MB low=\(lowWater / 1_048_576)MB"
    }

    /// The budget for a Mac with |physicalMemory| bytes under |pressure|:
    /// a share of the machine that shrinks as pressure rises, never below
    /// `minimumBytes` (a browser with a few tabs is never squeezed).
    public static func forMachine(physicalMemory: UInt64, pressure: MemoryPressure,
                                  config: GovernorConfig) -> MemoryBudget {
        let fraction: Double
        switch pressure {
        case .normal: fraction = config.budgetFractionNormal
        case .warning: fraction = config.budgetFractionWarning
        case .critical: fraction = config.budgetFractionCritical
        }
        let high = max(UInt64(Double(physicalMemory) * fraction), config.minimumBudgetBytes)
        return MemoryBudget(highWater: high, lowWater: UInt64(Double(high) * config.lowWaterRatio))
    }
}
