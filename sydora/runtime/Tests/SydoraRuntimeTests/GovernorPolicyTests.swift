import Foundation
import Testing
@testable import SydoraRuntime

private let gb: UInt64 = 1 << 30
private let mb: UInt64 = 1 << 20
private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

private func page(_ n: Int, _ residency: PageResidency = .warm, idle: TimeInterval, protections: Set<Protection> = [],
                  activations: Int = 0, shown: Bool = false, pinned: Bool = false, woke: TimeInterval? = nil,
                  canFreeze: Bool = true) -> PageSnapshot {
    PageSnapshot(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!, residency: residency,
                 protections: protections, lastActiveAt: t0.addingTimeInterval(-idle), loadedAt: nil,
                 lastWokeAt: woke.map { t0.addingTimeInterval(-$0) }, recentActivations: activations,
                 canFreeze: canFreeze, inShownSpace: shown, isPinned: pinned)
}

@Suite struct GovernorPolicyTests {
    let config = GovernorConfig(hibernateAfter: 120 * 60, freezeAfter: nil)

    @Test func ageRuleMatchesTheOldSleepingTabs() {
        let pages = [page(1, idle: 121 * 60), page(2, idle: 119 * 60), page(3, .active, idle: 500 * 60, protections: [.visible])]
        let plan = GovernorPolicy.plan(pages: pages, footprint: nil, physicalMemory: 16 * gb, pressure: .normal, now: t0, config: config)
        #expect(plan.decisions == [Decision(pageID: pages[0].id, action: .hibernate, reason: .idleTimeout)])
    }

    @Test func protectedPagesNeverGo() {
        var pages: [PageSnapshot] = []
        for (index, protection) in Protection.allCases.enumerated() {
            pages.append(page(index + 1, idle: 999 * 60, protections: [protection]))
        }
        for pressure in MemoryPressure.allCases {
            let plan = GovernorPolicy.plan(pages: pages, footprint: 64 * gb, physicalMemory: 16 * gb,
                                           pressure: pressure, now: t0, config: config)
            #expect(plan.hibernations.isEmpty, "pressure \(pressure)")
            #expect(plan.freezes.isEmpty)
        }
    }

    @Test func pressureTightensTheAgeRule() {
        let pages = [page(1, idle: 16 * 60), page(2, idle: 5 * 60), page(3, idle: 2 * 60)]
        let warning = GovernorPolicy.plan(pages: pages, footprint: nil, physicalMemory: 16 * gb, pressure: .warning, now: t0, config: config)
        #expect(warning.hibernations.map(\.pageID) == [pages[0].id])
        #expect(warning.hibernations.first?.reason == .pressureWarning)
        let critical = GovernorPolicy.plan(pages: pages, footprint: nil, physicalMemory: 16 * gb, pressure: .critical, now: t0, config: config)
        #expect(Set(critical.hibernations.map(\.pageID)) == Set(pages.map(\.id)))
    }

    @Test func sleepingOffIsRespectedExceptUnderCriticalPressure() {
        let off = GovernorConfig(hibernateAfter: nil, freezeAfter: nil)
        let pages = (1...20).map { page($0, idle: 30 * 60) }
        for pressure in [MemoryPressure.normal, .warning] {
            let plan = GovernorPolicy.plan(pages: pages, footprint: 64 * gb, physicalMemory: 16 * gb, pressure: pressure, now: t0, config: off)
            #expect(plan.hibernations.isEmpty)
        }
        let critical = GovernorPolicy.plan(pages: pages, footprint: 64 * gb, physicalMemory: 16 * gb, pressure: .critical, now: t0, config: off)
        #expect(!critical.hibernations.isEmpty)
    }

    @Test func underBudgetNothingHappens() {
        let pages = (1...50).map { page($0, idle: 10 * 60) }
        let plan = GovernorPolicy.plan(pages: pages, footprint: 3 * gb, physicalMemory: 16 * gb, pressure: .normal, now: t0, config: config)
        #expect(plan.budget.highWater == UInt64(Double(16 * gb) * 0.30))
        #expect(plan.decisions.isEmpty)
    }

    @Test func overBudgetTakesTheLeastValuableFirstAndOnlyAFew() {
        // 16 GB → high 4.8 GB, low 4.08 GB. Footprint 6 GB → ~1.9 GB excess
        // ≈ 24 pages at 80 MB, capped at 4 per round.
        let pages = [
            page(1, idle: 10 * 60, activations: 8, shown: true),   // valuable
            page(2, idle: 90 * 60),                                // oldest, unused
            page(3, idle: 60 * 60, pinned: true),
            page(4, idle: 60 * 60),
            page(5, idle: 30 * 60),
            page(6, idle: 1 * 60),                                 // too recent
            page(7, idle: 100 * 60, protections: [.lease]),        // held
        ]
        let plan = GovernorPolicy.plan(pages: pages, footprint: 6 * gb, physicalMemory: 16 * gb, pressure: .normal, now: t0, config: config)
        #expect(plan.excessBytes > 0)
        #expect(plan.hibernations.map(\.pageID) == [pages[1].id, pages[3].id, pages[2].id, pages[4].id])
        #expect(plan.hibernations.allSatisfy { $0.reason == .overBudget })
    }

    @Test func hibernatesOnlyWhatTheExcessNeeds() {
        let pages = (1...10).map { page($0, idle: 30 * 60 + Double($0)) }
        // 200 MB over the low-water mark at 80 MB a page: 3 pages.
        let budget = MemoryBudget.forMachine(physicalMemory: 16 * gb, pressure: .normal, config: config)
        let footprint = max(budget.highWater + 1, budget.lowWater + 200 * mb)
        let plan = GovernorPolicy.plan(pages: pages, footprint: footprint, pageBytes: 80 * mb, physicalMemory: 16 * gb,
                                       pressure: .normal, now: t0, config: config)
        let expected = Int((footprint - budget.lowWater + 80 * mb - 1) / (80 * mb))
        #expect(plan.hibernations.count == min(expected, config.maxHibernationsNormal))
    }

    @Test func aPageThatJustWokeIsLeftAloneUnlessCritical() {
        let pages = [page(1, idle: 30 * 60, woke: 60), page(2, idle: 30 * 60, woke: 3600)]
        let normal = GovernorPolicy.plan(pages: pages, footprint: 64 * gb, physicalMemory: 16 * gb, pressure: .normal, now: t0, config: config)
        #expect(normal.hibernations.map(\.pageID) == [pages[1].id])
        let critical = GovernorPolicy.plan(pages: pages, footprint: 64 * gb, physicalMemory: 16 * gb, pressure: .critical, now: t0, config: config)
        #expect(critical.hibernations.count == 2)
    }

    @Test func freezesIdleChromiumPagesAndThawsNeededOnes() {
        let freezing = GovernorConfig(hibernateAfter: 120 * 60, freezeAfter: 30 * 60)
        let pages = [
            page(1, idle: 40 * 60),
            page(2, idle: 40 * 60, canFreeze: false),               // WebKit
            page(3, idle: 10 * 60),
            page(4, .frozen, idle: 50 * 60, protections: [.lease]), // an agent needs it
            page(5, .frozen, idle: 50 * 60),
        ]
        let plan = GovernorPolicy.plan(pages: pages, footprint: nil, physicalMemory: 16 * gb, pressure: .normal, now: t0, config: freezing)
        #expect(plan.freezes.map(\.pageID) == [pages[0].id])
        #expect(plan.thaws == [Decision(pageID: pages[3].id, action: .thaw, reason: .needed)])
    }

    @Test func samePlanForSameInput() {
        let pages = (1...200).map { page($0, idle: Double(($0 * 37) % 240) * 60, activations: $0 % 7, shown: $0 % 3 == 0) }
        let first = GovernorPolicy.plan(pages: pages, footprint: 9 * gb, physicalMemory: 16 * gb, pressure: .warning, now: t0, config: config)
        let second = GovernorPolicy.plan(pages: pages.reversed(), footprint: 9 * gb, physicalMemory: 16 * gb, pressure: .warning, now: t0, config: config)
        #expect(first == second)
    }

    @Test func compressedTimeScalesDurationsOnly() {
        let fast = config.compressed(by: 60)
        #expect(fast.hibernateAfter == 120)
        #expect(fast.budgetMinimumIdle == 2)
        #expect(fast.maxHibernationsNormal == config.maxHibernationsNormal)
        #expect(fast.budgetFractionNormal == config.budgetFractionNormal)
    }

    @Test func budgetNeverBelowTheMinimum() {
        let small = MemoryBudget.forMachine(physicalMemory: 4 * gb, pressure: .critical, config: config)
        #expect(small.highWater == config.minimumBudgetBytes)
        #expect(small.lowWater < small.highWater)
    }

    @Test func countsByResidency() {
        let counts = ResidencyCounts([page(1, .active, idle: 0, protections: [.visible]), page(2, idle: 0),
                                      page(3, .frozen, idle: 0), page(4, .hibernated, idle: 0), page(5, .cold, idle: 0),
                                      page(6, idle: 0, protections: [.lease])])
        #expect(counts.registered == 6 && counts.resident == 4 && counts.hibernated == 1 && counts.cold == 1)
        #expect(counts.protected == 1)
    }
}

@Suite struct PressureStateTests {
    @Test func risesAtOnceFallsSlowly() {
        var state = PressureState(calmDown: 120)
        let r1 = state.observe(.critical, at: t0)
        #expect(r1)
        #expect(state.level == .critical)
        state.observe(.normal, at: t0.addingTimeInterval(10))
        #expect(state.level == .critical)
        state.update(at: t0.addingTimeInterval(119))
        #expect(state.level == .critical)
        state.update(at: t0.addingTimeInterval(121))
        #expect(state.level == .warning)
        state.update(at: t0.addingTimeInterval(200))
        #expect(state.level == .warning)
        state.update(at: t0.addingTimeInterval(242))
        #expect(state.level == .normal)
    }

    @Test func aNewWarningRestartsTheCalmDown() {
        var state = PressureState(calmDown: 120)
        state.observe(.warning, at: t0)
        state.observe(.normal, at: t0.addingTimeInterval(100))
        state.observe(.warning, at: t0.addingTimeInterval(110))
        state.observe(.normal, at: t0.addingTimeInterval(115))
        state.update(at: t0.addingTimeInterval(200))
        #expect(state.level == .warning)
        state.update(at: t0.addingTimeInterval(231))
        #expect(state.level == .normal)
    }
}
