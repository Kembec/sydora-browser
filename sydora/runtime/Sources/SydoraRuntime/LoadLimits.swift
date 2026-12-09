// How many background loads may run at once, from the Mac's state: memory
// pressure, heat and Low Power Mode (the performance constitution's rule 10:
// behaviour follows the Mac's real state).

/// The Mac's thermal state, as `ProcessInfo.thermalState` reports it.
public enum ThermalState: Int, Comparable, Sendable {
    case nominal, fair, serious, critical

    public static func < (lhs: ThermalState, rhs: ThermalState) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum LoadLimits {
    /// At most 4 loads; 2 under a pressure warning, a serious thermal state
    /// or Low Power Mode; 1 under critical pressure or a critical thermal
    /// state. The strictest signal wins.
    public static func maxConcurrent(pressure: MemoryPressure, thermal: ThermalState, lowPower: Bool) -> Int {
        var limit = 4
        switch pressure {
        case .normal: break
        case .warning: limit = min(limit, 2)
        case .critical: limit = 1
        }
        if thermal >= .critical { limit = 1 } else if thermal >= .serious { limit = min(limit, 2) }
        if lowPower { limit = min(limit, 2) }
        return limit
    }

    /// Agent loads at once: never more than all loads, at most 2.
    public static func maxAgentConcurrent(total: Int) -> Int { min(2, total) }
}
