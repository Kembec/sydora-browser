import Foundation

/// The governor's knobs. `standard` is what the app runs with; tests and
/// the benchmark's compressed-time mode derive from it.
public struct GovernorConfig: Sendable, Equatable {
    /// The user's "sleep tabs after" setting; nil: never by age. With nil
    /// the budget is only enforced under critical pressure (the user asked
    /// for tabs to stay; only an emergency overrides that, as before).
    public var hibernateAfter: TimeInterval?
    /// A background page this long unused is frozen (Chromium only); nil:
    /// never.
    public var freezeAfter: TimeInterval?
    /// A page must have been unused this long before the budget may
    /// hibernate it (under critical pressure: `criticalMinimumIdle`).
    public var budgetMinimumIdle: TimeInterval = 120
    public var criticalMinimumIdle: TimeInterval = 30
    /// A page that woke up is safe from the budget for this long, except
    /// under critical pressure: no hibernate-wake-hibernate loops.
    public var wakeCooldown: TimeInterval = 600
    /// Under pressure the age rule tightens, as Sydora did before the
    /// governor: warning → min(warningIdle, hibernateAfter), critical →
    /// criticalIdle even when sleeping is off.
    public var warningIdle: TimeInterval = 15 * 60
    public var criticalIdle: TimeInterval = 60
    /// Shares of physical memory the browser may hold (MemoryBudget).
    public var budgetFractionNormal = 0.30
    public var budgetFractionWarning = 0.20
    public var budgetFractionCritical = 0.10
    public var minimumBudgetBytes: UInt64 = 1 << 30
    public var lowWaterRatio = 0.85
    /// Pages hibernated per decision round: memory comes back gradually and
    /// the next round measures again before taking more.
    public var maxHibernationsNormal = 4
    public var maxHibernationsWarning = 8
    public var maxHibernationsCritical = 16
    public var maxFreezesPerRound = 8
    /// When nothing is measured yet: what one background page is assumed to
    /// cost.
    public var defaultPageBytes: UInt64 = 80 * 1_048_576
    /// How fast recency fades in the keep value (seconds to halve it).
    public var recencyHalfLife: TimeInterval = 30 * 60

    public init(hibernateAfter: TimeInterval? = 120 * 60, freezeAfter: TimeInterval? = 30 * 60) {
        self.hibernateAfter = hibernateAfter
        self.freezeAfter = freezeAfter
    }

    public static func standard(hibernateAfterMinutes: Int, freezeAfterMinutes: Int = 30) -> GovernorConfig {
        GovernorConfig(hibernateAfter: hibernateAfterMinutes > 0 ? Double(hibernateAfterMinutes) * 60 : nil,
                       freezeAfter: freezeAfterMinutes > 0 ? Double(freezeAfterMinutes) * 60 : nil)
    }

    /// Every duration divided by |factor|: the benchmark's compressed time,
    /// so that a minute-long run shows what a working day would. Budgets
    /// and counts stay as they are.
    public func compressed(by factor: Double) -> GovernorConfig {
        guard factor > 0 else { return self }
        var config = self
        config.hibernateAfter = hibernateAfter.map { $0 / factor }
        config.freezeAfter = freezeAfter.map { $0 / factor }
        config.budgetMinimumIdle /= factor
        config.criticalMinimumIdle /= factor
        config.wakeCooldown /= factor
        config.warningIdle /= factor
        config.criticalIdle /= factor
        config.recencyHalfLife /= factor
        return config
    }
}

/// One thing the governor wants done to one page, and why.
public struct Decision: Sendable, Equatable, CustomStringConvertible {
    public enum Action: String, Sendable, Codable {
        case hibernate, freeze, thaw
    }

    public enum Reason: String, Sendable, Codable {
        /// Unused for longer than the user's sleep setting.
        case idleTimeout = "idle-timeout"
        /// Unused under memory pressure (the tightened age rule).
        case pressureWarning = "pressure-warning"
        case pressureCritical = "pressure-critical"
        /// Sydora's footprint is above its budget; this page is among the
        /// least likely to be needed.
        case overBudget = "over-budget"
        /// Unused in the background long enough to stop its execution.
        case idleFreeze = "idle-freeze"
        /// A frozen page gained a protection (an agent, sound, a call).
        case needed
    }

    public var pageID: UUID
    public var action: Action
    public var reason: Reason

    public init(pageID: UUID, action: Action, reason: Reason) {
        self.pageID = pageID
        self.action = action
        self.reason = reason
    }

    public var description: String { "\(action.rawValue) \(pageID.uuidString.prefix(8)) (\(reason.rawValue))" }
}

/// One round's decisions and what they were based on.
public struct Plan: Sendable, Equatable {
    public var decisions: [Decision] = []
    public var budget: MemoryBudget
    /// Bytes above the low-water mark when the footprint is over the high
    /// one; 0 otherwise.
    public var excessBytes: UInt64 = 0
    public var pageBytes: UInt64

    public var hibernations: [Decision] { decisions.filter { $0.action == .hibernate } }
    public var freezes: [Decision] { decisions.filter { $0.action == .freeze } }
    public var thaws: [Decision] { decisions.filter { $0.action == .thaw } }
}

/// The governor's decisions: a pure function of the pages, the measured
/// footprint, the machine and the time. Same input, same plan.
public enum GovernorPolicy {
    /// How much a page is worth keeping, 0…~2: recently and often used,
    /// pinned, and in a space on screen count for it.
    public static func keepValue(_ page: PageSnapshot, now: Date, config: GovernorConfig) -> Double {
        let idle = max(0, now.timeIntervalSince(page.lastUsedAt))
        let recency = pow(0.5, idle / max(config.recencyHalfLife, 1))
        let frequency = min(Double(page.recentActivations), 10) / 10 * 0.5
        return recency + frequency + (page.inShownSpace ? 0.3 : 0) + (page.isPinned ? 0.2 : 0)
    }

    /// - Parameters:
    ///   - footprint: Sydora's measured physical footprint (app and every
    ///     helper process), nil when it could not be measured (then only
    ///     the age rules apply).
    ///   - pageBytes: what one resident page costs on average now, measured
    ///     (renderers' footprint over resident pages), nil for the default.
    public static func plan(pages: [PageSnapshot], footprint: UInt64?, pageBytes: UInt64? = nil,
                            physicalMemory: UInt64, pressure: MemoryPressure, now: Date,
                            config: GovernorConfig) -> Plan {
        let budget = MemoryBudget.forMachine(physicalMemory: physicalMemory, pressure: pressure, config: config)
        let perPage = max(pageBytes ?? config.defaultPageBytes, 1)
        var plan = Plan(budget: budget, pageBytes: perPage)
        var chosen = Set<UUID>()

        // Frozen pages that are needed again.
        for page in pages where page.residency == .frozen && !page.protections.isEmpty {
            plan.decisions.append(Decision(pageID: page.id, action: .thaw, reason: .needed))
            chosen.insert(page.id)
        }

        // Background pages nothing protects, in a stable order.
        let candidates = pages
            .filter { ($0.residency == .warm || $0.residency == .frozen) && $0.protections.isEmpty }
            .sorted { lhs, rhs in
                lhs.lastUsedAt != rhs.lastUsedAt ? lhs.lastUsedAt < rhs.lastUsedAt : lhs.id.uuidString < rhs.id.uuidString
            }

        // 1. Age, as Sydora's sleeping tabs always worked, tightened under
        //    pressure.
        let ageLimit: TimeInterval? = switch pressure {
        case .normal: config.hibernateAfter
        case .warning: config.hibernateAfter.map { min($0, config.warningIdle) }
        case .critical: config.criticalIdle
        }
        let ageReason: Decision.Reason = switch pressure {
        case .normal: .idleTimeout
        case .warning: .pressureWarning
        case .critical: .pressureCritical
        }
        if let ageLimit {
            for page in candidates where now.timeIntervalSince(page.lastUsedAt) >= ageLimit {
                plan.decisions.append(Decision(pageID: page.id, action: .hibernate, reason: ageReason))
                chosen.insert(page.id)
            }
        }

        // 2. Budget: over the high-water mark, the least valuable pages go
        //    until the footprint should be under the low one, a few per
        //    round. Off when the user turned sleeping off, unless critical.
        let budgetApplies = config.hibernateAfter != nil || pressure == .critical
        if budgetApplies, let footprint, footprint > budget.highWater {
            plan.excessBytes = footprint - budget.lowWater
            let alreadyFreed = UInt64(plan.hibernations.count) * perPage
            let stillExcess = plan.excessBytes > alreadyFreed ? plan.excessBytes - alreadyFreed : 0
            let needed = Int((stillExcess + perPage - 1) / perPage)
            let cap: Int = switch pressure {
            case .normal: config.maxHibernationsNormal
            case .warning: config.maxHibernationsWarning
            case .critical: config.maxHibernationsCritical
            }
            let minimumIdle = pressure == .critical ? config.criticalMinimumIdle : config.budgetMinimumIdle
            let eligible = candidates
                .filter { !chosen.contains($0.id) && now.timeIntervalSince($0.lastUsedAt) >= minimumIdle }
                .filter { page in
                    pressure == .critical || page.lastWokeAt.map { now.timeIntervalSince($0) >= config.wakeCooldown } ?? true
                }
                .sorted { lhs, rhs in
                    let left = keepValue(lhs, now: now, config: config), right = keepValue(rhs, now: now, config: config)
                    return left != right ? left < right : lhs.id.uuidString < rhs.id.uuidString
                }
            for page in eligible.prefix(min(needed, cap)) {
                plan.decisions.append(Decision(pageID: page.id, action: .hibernate, reason: .overBudget))
                chosen.insert(page.id)
            }
        }

        // 3. Freeze what has idled in the background for a while.
        if let freezeAfter = config.freezeAfter {
            var freezes = 0
            for page in candidates where freezes < config.maxFreezesPerRound && page.residency == .warm
                && page.canFreeze && !chosen.contains(page.id) && now.timeIntervalSince(page.lastUsedAt) >= freezeAfter {
                plan.decisions.append(Decision(pageID: page.id, action: .freeze, reason: .idleFreeze))
                chosen.insert(page.id)
                freezes += 1
            }
        }
        return plan
    }
}
