import AppKit
import Darwin
import OpenArchCore
import SydoraRuntime

/// Sydora Resource Governor (sydora/docs/RESOURCE-GOVERNOR.md): one
/// coordinator for the pages of every window. It measures what Sydora and
/// its helper processes hold, asks the deterministic policy in
/// sydora/runtime what to do (GovernorPolicy), and applies it: background
/// pages are frozen, then hibernated (their renderer released, their
/// history kept), least valuable first, a few at a time, never one that is
/// shown, plays, calls, shares, is held by a lease (an agent, DevTools) or
/// has unsaved input. It also bounds background loads (LoadQueue) and the
/// tab switcher's pictures (ByteBudgetLRU).
///
/// Rollback: `defaults write <bundle id> SydoraResourceGovernor -bool NO`
/// (or SYDORA_GOVERNOR=off) brings back the sleeping tabs as they were:
/// by age only, no freezing, no load limit, no picture budget.
@MainActor
final class ResourceGovernor {
    static let shared = ResourceGovernor()

    let isEnabled: Bool
    /// The browsers whose tabs are governed (AppDelegate's windows).
    var browsers: () -> [BrowserWindowController] = { [] }
    /// For the self-test and the benchmark: replaces the configuration the
    /// settings give, and the machine's memory.
    var configOverride: GovernorConfig?
    var physicalMemoryOverride: UInt64?
    /// Benchmark only (artificial): every duration of the configuration
    /// divided by this, to show a working day's effect in minutes.
    var timeScale: Double = 1
    /// How often a round runs while nothing urges it.
    var interval: TimeInterval = 30

    private(set) var pressure = PressureState()
    private(set) var leases = LeaseRegistry()
    private(set) var loads = LoadQueue()
    private var loadsByPage: [UUID: QueuedLoad] = [:]
    /// About 15 full-height Retina pictures (a tall page's picture is
    /// ~9 MB decoded): the switcher keeps the recent ones, and 300 tabs no
    /// longer mean 300 pictures in memory.
    private var pictures = ByteBudgetLRU<UUID>(capacity: 128 << 20)
    private var picturedItems: [UUID: WeakItem] = [:]
    /// Panes frozen by the governor (weakly: a closed pane's slot can never
    /// be mistaken for a new pane at the same address).
    private var frozen = FrozenPanes()
    private var shownAt: [UUID: Date] = [:]
    private var activations: [UUID: [Date]] = [:]
    private var wokeAt: [UUID: Date] = [:]
    /// Pages with a hibernation under way (probing for unsaved work).
    private var pending: Set<UUID> = []
    /// Pages found holding work (unsaved input, asks before leaving, no
    /// answer): not probed again until then, so they neither take the
    /// budget's few places per round nor get thawed every round.
    private var keptUntil: [UUID: Date] = [:]
    /// Last time an agent's tool worked on a page: counts as use.
    private var agentUsedAt: [UUID: Date] = [:]
    private var timer: Timer?
    private var followUp = false
    private var lastRound = Date.distantPast
    private(set) var lastPlan: Plan?
    private(set) var lastFootprint: UInt64?
    /// A round's footprint is being measured (off the main thread).
    private var measuring = false
    /// Main-thread time of each round's plan, in ms (the last 200).
    private(set) var roundTimes = LatencyStats()
    /// Processes below Sydora that are not its own (agent runs: claude,
    /// node): measured and reported, but not part of the budget, since
    /// hibernating pages cannot give their memory back.
    private(set) var lastOutsideBytes: UInt64 = 0
    /// What the governor did, newest last (at most 300): Sydora Pulse's log.
    private(set) var events: [Event] = []
    /// Space switches as the user made them: how long the switch itself
    /// took on the main thread (Sydora Pulse).
    private(set) var spaceSwitches = LatencyStats()

    struct Event: CustomStringConvertible {
        var time: Date
        var tab: String
        var action: String
        var reason: String
        var description: String { "\(tab) \(action) (\(reason))" }
    }

    /// Frozen panes, held weakly.
    /// True the first time only.
    private final class OnceFlag {
        private var done = false
        func claim() -> Bool {
            defer { done = true }
            return !done
        }
    }

    private struct FrozenPanes {
        private final class Entry {
            weak var pane: (any OACPage)?
            init(_ pane: any OACPage) { self.pane = pane }
        }
        private var entries: [ObjectIdentifier: Entry] = [:]
        var count: Int { entries.values.filter { $0.pane != nil }.count }
        func contains(_ pane: any OACPage) -> Bool { entries[ObjectIdentifier(pane)]?.pane === pane }
        mutating func insert(_ pane: any OACPage) {
            entries = entries.filter { $0.value.pane != nil }
            entries[ObjectIdentifier(pane)] = Entry(pane)
        }
        /// Whether it was frozen.
        @discardableResult
        mutating func remove(_ pane: any OACPage) -> Bool {
            let was = contains(pane)
            entries[ObjectIdentifier(pane)] = nil
            return was
        }
    }

    private final class WeakItem {
        weak var item: Item?
        init(_ item: Item) { self.item = item }
    }

    /// A queued load: the tab and the window that asked for it.
    private final class QueuedLoad {
        weak var item: Item?
        weak var browser: BrowserWindowController?
        init(_ item: Item, _ browser: BrowserWindowController) {
            self.item = item
            self.browser = browser
        }
    }

    private init() {
        let environment = ProcessInfo.processInfo.environment["SYDORA_GOVERNOR"]?.lowercased()
        let setting = UserDefaults.standard.object(forKey: "SydoraResourceGovernor") as? Bool
        isEnabled = environment.map { !["off", "0", "no", "false"].contains($0) } ?? setting ?? true
    }

    // MARK: Lifecycle

    func start() {
        guard isEnabled, timer == nil else { return }
        // Benchmark and self-test only: a smaller Mac's budget, compressed time.
        if AppPaths.isSelfTest {
            let arguments = CommandLine.arguments
            func value(_ name: String) -> Double? {
                arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil }
            }
            if let gigabytes = value("--governor-memory-gb"), gigabytes > 0 { physicalMemoryOverride = UInt64(gigabytes * 1_073_741_824) }
            if let scale = value("--governor-time-scale"), scale > 0 {
                timeScale = scale
                interval = max(2, interval / scale)
            }
        }
        log("resource governor on (\(physicalMemory >> 30) GB, time scale \(timeScale))")
        // One coalesced timer, at the round's interval (memory has no
        // "grew" event; pressure events start a round at once). Loads are
        // pumped by events while any are queued, not by this timer.
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                let governor = ResourceGovernor.shared
                if Date().timeIntervalSince(governor.lastRound) >= governor.interval * 0.8 { governor.round() }
            }
        }
        timer.tolerance = interval * 0.2
        self.timer = timer
        // Heat and Low Power Mode narrow background loads (events, no polling).
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ResourceGovernor.shared.deviceStateChanged() }
            }
        }
        applyLoadLimits()
        ResourceBenchHooks.frozenCount = { ResourceGovernor.shared.frozen.count }
        ResourceBenchHooks.governorState = { ResourceGovernor.shared.statusLine }
    }

    var config: GovernorConfig {
        if let configOverride { return configOverride }
        let sleep = (NSApp.delegate as? AppDelegate)?.library?.settings.sleepAfterMinutes ?? 120
        let freeze = UserDefaults.standard.object(forKey: "SydoraFreezeAfterMinutes") as? Int ?? 30
        return GovernorConfig.standard(hibernateAfterMinutes: sleep, freezeAfterMinutes: freeze).compressed(by: timeScale)
    }

    var physicalMemory: UInt64 { physicalMemoryOverride ?? ProcessInfo.processInfo.physicalMemory }

    /// macOS reported memory pressure: the next round runs now.
    func systemPressure(_ level: MemoryPressure) {
        let changed = pressure.observe(level, at: Date())
        log("resource governor: system pressure \(level), acting on \(pressure.level)")
        applyLoadLimits()
        if changed || level > .normal { round() }
    }

    var statusLine: String {
        let footprint = lastFootprint.map { "\($0 >> 20)MB" } ?? "?"
        let budget = lastPlan.map { "\($0.budget)" } ?? "?"
        return "governor=on pressure=\(pressure.level) thermal=\(thermal) lowPower=\(lowPower) footprint=\(footprint) outside=\(lastOutsideBytes >> 20)MB budget=[\(budget)] scale=\(timeScale) "
            + "leases=\(leases.heldPages(now: Date()).count) loads=\(loads.running.count)+\(loads.pending.count) "
            + "pictures=\(pictures.totalBytes >> 20)MB/\(pictures.count) "
            + "round_ms=[p50=\(String(format: "%.1f", roundTimes.p50 ?? 0)) max=\(String(format: "%.1f", roundTimes.maximum ?? 0)) n=\(roundTimes.count)]"
    }

    // MARK: Rounds

    /// Measures, plans and acts. Cheap: a few hundred syscalls and a sort.
    func round() {
        guard isEnabled, !measuring else { return }
        lastRound = Date()
        // Sydora: the footprint (every process's rusage and path) is read
        // off the main thread; only the plan runs on it.
        measuring = true
        DispatchQueue.global(qos: .utility).async {
            let measured = Self.footprint()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ResourceGovernor.shared.measuring = false
                    ResourceGovernor.shared.plan(measured)
                }
            }
        }
    }

    /// Self-test only: a whole round now, measured on this thread, so a
    /// test can act while the round's probes are under way.
    func roundNow() {
        guard isEnabled else { return }
        lastRound = Date()
        plan(Self.footprint())
    }

    /// The main thread's part of a round: snapshots, plan, actions.
    private func plan(_ measured: (total: UInt64?, own: UInt64, outside: UInt64)) {
        guard isEnabled else { return }
        let started = CACurrentMediaTime()
        defer {
            roundTimes.add((CACurrentMediaTime() - started) * 1000)
            if roundTimes.count > 400 { roundTimes = LatencyStats(Array(roundTimes.samples.suffix(200))) }
        }
        let now = Date()
        leases.expire(now: now)
        if pressure.update(at: now) { applyLoadLimits() }
        let tabs = governedTabs()
        prune(keeping: Set(tabs.map(\.tab.id)), now: now)
        let shownSpaces = Set(browsers().map { ObjectIdentifier($0.state.space) })
        let snapshots = tabs.map { entry in
            let space = entry.browser.isStandalone ? entry.browser.state.space : entry.browser.library.space(containing: entry.tab)
            return snapshot(of: entry.tab, in: entry.browser, now: now,
                            inShownSpace: space.map { shownSpaces.contains(ObjectIdentifier($0)) } ?? false)
        }
        let (total, own, outside) = measured
        lastOutsideBytes = outside
        lastFootprint = total
        let resident = snapshots.filter { $0.residency.isResident }.count
        let perPage = total.map { max(($0 - own) / UInt64(max(resident, 1)), 20 << 20) }
        let plan = GovernorPolicy.plan(pages: snapshots, footprint: total, pageBytes: perPage,
                                       physicalMemory: physicalMemory, pressure: pressure.level, now: now, config: config)
        lastPlan = plan
        let byID = Dictionary(tabs.map { ($0.tab.id, $0) }, uniquingKeysWith: { first, _ in first })
        for decision in plan.decisions {
            guard let (tab, browser) = byID[decision.pageID].map({ ($0.tab, $0.browser) }) else { continue }
            switch decision.action {
            case .thaw: thaw(tab, reason: decision.reason.rawValue)
            case .freeze: freeze(tab, reason: decision.reason.rawValue)
            case .hibernate: hibernate(tab, in: browser, reason: decision.reason.rawValue)
            }
        }
        // Still over budget after the few it may take per round: look
        // again soon, after measuring what this round gave back.
        if !plan.hibernations.isEmpty, plan.excessBytes > 0, !followUp {
            followUp = true
            after(10 / timeScale) {
                ResourceGovernor.shared.followUp = false
                ResourceGovernor.shared.round()
            }
        }
    }

    /// Forgets tabs that are gone (closed, archived, in a closed window).
    private func prune(keeping ids: Set<UUID>, now: Date) {
        activations = activations.filter { ids.contains($0.key) }
        wokeAt = wokeAt.filter { ids.contains($0.key) }
        shownAt = shownAt.filter { ids.contains($0.key) }
        agentUsedAt = agentUsedAt.filter { ids.contains($0.key) }
        keptUntil = keptUntil.filter { ids.contains($0.key) && $0.value > now }
        pending = pending.filter { ids.contains($0) }
        loadsByPage = loadsByPage.filter { $0.value.item != nil || loads.isRunning($0.key) || loads.isQueued($0.key) }
    }

    private func governedTabs() -> [(tab: Item, browser: BrowserWindowController)] {
        var seen = Set<UUID>()
        var result: [(Item, BrowserWindowController)] = []
        for browser in browsers() {
            for tab in browser.allTabs where seen.insert(tab.id).inserted {
                let owner = (tab.pane?.delegate as? BrowserWindowController) ?? browser
                result.append((tab, owner))
            }
        }
        return result
    }

    private func snapshot(of tab: Item, in browser: BrowserWindowController, now: Date, inShownSpace: Bool) -> PageSnapshot {
        let visible = browser.visibleTabs.contains { $0 === tab } || tab.pane?.isVisible == true
        let residency: PageResidency
        if let pane = tab.pane {
            residency = visible ? .active : frozen.contains(pane) ? .frozen : .warm
        } else {
            residency = tab.isAsleep ? .hibernated : .cold
        }
        var protections = Set<Protection>()
        if visible { protections.insert(.visible) }
        if tab.isAudible { protections.insert(.audible) }
        if tab.media?.playing == true || tab.media?.pip == true { protections.insert(.media) }
        if tab.isInCall || tab.call?.pip.isEmpty == false { protections.insert(.call) }
        if tab.screenShare != nil { protections.insert(.screenShare) }
        if browser.keepsAwake(tab) { protections.insert(.keepAwakeSite) }
        if leases.isHeld(tab.id, now: now) { protections.insert(.lease) }
        if tab.isLoading || loads.isRunning(tab.id) { protections.insert(.loading) }
        if pending.contains(tab.id) || (keptUntil[tab.id].map { $0 > now } ?? false) { protections.insert(.unsavedWork) }
        let window = now.addingTimeInterval(-4 * 3600)
        return PageSnapshot(id: tab.id, residency: residency, protections: protections,
                            lastActiveAt: max(tab.lastActiveAt, agentUsedAt[tab.id] ?? .distantPast),
                            loadedAt: tab.loadedAt, lastWokeAt: wokeAt[tab.id],
                            recentActivations: activations[tab.id]?.filter { $0 > window }.count ?? 0,
                            canFreeze: tab.pane?.engine == .chromium,
                            inShownSpace: inShownSpace,
                            isPinned: tab.role == .pinned || tab.role == .favorites)
    }

    // MARK: Acting

    /// Hibernates |tab| unless it turns out to hold work: the page is
    /// thawed, asked whether it would ask before leaving and whether a
    /// field holds unsaved text, and checked again against everything that
    /// could have changed meanwhile (shown, a lease, sound).
    private func hibernate(_ tab: Item, in browser: BrowserWindowController, reason: String) {
        guard let pane = tab.pane, !pending.contains(tab.id) else { return }
        let id = tab.id
        pending.insert(id)
        thaw(tab, reason: "probe")
        // Holding work: kept, and not asked again for a while.
        func keep(_ why: String) {
            pending.remove(id)
            keptUntil[id] = Date().addingTimeInterval(600 / timeScale)
            if let tab = tabs(id) { record(tab, "kept", why) }
        }
        // The page may close or never answer: every step has a deadline,
        // and silence counts as work to keep.
        let asked = OnceFlag()
        pane.checkAsksBeforeLeaving { [weak browser] asks in
            MainActor.assumeIsolated {
                guard asked.claim() else { return }
                guard !asks else { return keep("asks-before-leaving") }
                Self.call(pane, "Runtime.evaluate", ["expression": Self.unsavedWorkScript, "returnByValue": true], timeout: 3) { result in
                    let value = (result?["result"] as? [String: Any])?["value"] as? Bool
                    guard value == false else { return keep(value == true ? "unsaved-input" : "no-answer") }
                    self.pending.remove(id)
                    let now = Date()
                    guard let browser, let tab = self.tabs(id), tab.pane === pane, pane.delegate === browser, !pane.isVisible,
                          !browser.visibleTabs.contains(where: { $0 === tab }), !self.leases.isHeld(id, now: now),
                          !tab.isAudible, tab.media?.playing != true, tab.media?.pip != true, !tab.isInCall,
                          tab.screenShare == nil, !browser.keepsAwake(tab) else {
                        if let tab = self.tabs(id) { self.record(tab, "kept", "needed-meanwhile") }
                        return
                    }
                    self.frozen.remove(pane)
                    browser.sleep(tab)
                    self.record(tab, "hibernated", reason)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated {
                guard asked.claim() else { return }
                keep("no-answer")
            }
        }
    }

    /// The tab with |id| among the governed ones, if it still exists.
    private func tabs(_ id: UUID) -> Item? {
        for browser in browsers() {
            if let tab = browser.allTabs.first(where: { $0.id == id }) { return tab }
        }
        return nil
    }

    private func freeze(_ tab: Item, reason: String) {
        guard let pane = tab.pane, pane.engine == .chromium, !pane.isVisible else { return }
        guard !frozen.contains(pane) else { return }
        frozen.insert(pane)
        Self.call(pane, "Page.setWebLifecycleState", ["state": "frozen"], timeout: 3) { [weak self, weak tab, weak pane] result in
            guard let self else { return }
            if result == nil {
                // No answer: it may still have frozen. It stays marked, so
                // it is thawed before it is shown (harmless if it runs).
                if let tab { self.record(tab, "freeze-unconfirmed", reason) }
            } else if let tab {
                // Shown while the message was on its way: back to active.
                if let pane, tab.pane === pane, pane.isVisible { self.thaw(tab, reason: "shown") }
                self.record(tab, "frozen", reason)
            }
        }
    }

    /// Lets a frozen page run again (before it is shown, read or probed).
    func thaw(_ tab: Item, reason: String) {
        guard let pane = tab.pane, frozen.remove(pane) else { return }
        pane.callDevToolsMethod("Page.setWebLifecycleState", params: ["state": "active"], completion: nil)
        record(tab, "thawed", reason)
    }

    func isFrozen(_ tab: Item) -> Bool {
        tab.pane.map { frozen.contains($0) } ?? false
    }

    private func record(_ tab: Item, _ action: String, _ reason: String) {
        let event = Event(time: Date(), tab: BrowserTools.shortID(tab), action: action, reason: reason)
        events.append(event)
        if events.count > 300 { events.removeFirst(events.count - 300) }
        if ["hibernated", "frozen", "freeze-unconfirmed"].contains(action) { log("resource governor: \(event)") }
    }

    // MARK: Hooks from the browser

    /// |tab| is about to be shown: it runs again, and counts as used.
    func willShow(_ tab: Item) {
        guard isEnabled else { return }
        let now = Date()
        if tab.isAsleep { wokeAt[tab.id] = now }
        thaw(tab, reason: "shown")
        shownAt[tab.id] = now
        var times = activations[tab.id, default: []].filter { now.timeIntervalSince($0) < 4 * 3600 }
        times.append(now)
        activations[tab.id] = Array(times.suffix(20))
        if loads.cancel(page: tab.id) { loadsByPage[tab.id] = nil }
    }

    /// The user went from one space to another: loads only that space
    /// wanted speculatively are dropped.
    func spaceChanged(from old: Space, duration: TimeInterval) {
        guard isEnabled else { return }
        spaceSwitches.add(duration * 1000)
        if spaceSwitches.count > 500 { spaceSwitches = LatencyStats(Array(spaceSwitches.samples.suffix(250))) }
        for id in loads.cancel(group: old.id.uuidString) { loadsByPage[id] = nil }
    }

    /// The tab closed for good: everything held for it goes.
    func closed(_ tab: Item) {
        leases.releaseAll(page: tab.id)
        if loads.cancel(page: tab.id) || loads.finished(tab.id) != nil { loadsByPage[tab.id] = nil }
        if let pane = tab.pane { frozen.remove(pane) }
        pictures.remove(tab.id)
        picturedItems[tab.id] = nil
        activations[tab.id] = nil
        wokeAt[tab.id] = nil
        shownAt[tab.id] = nil
        pending.remove(tab.id)
        keptUntil[tab.id] = nil
        agentUsedAt[tab.id] = nil
    }

    /// Its page closed (slept or unloaded): not frozen, not loading.
    func pageClosed(_ tab: Item, pane: any OACPage) {
        frozen.remove(pane)
        pending.remove(tab.id)
        if loads.finished(tab.id) != nil { loadsByPage[tab.id] = nil }
    }

    // MARK: Leases

    /// Holds |tab|'s page for |owner| for |duration| seconds (renewing a
    /// lease the owner already has). A frozen page runs again. false when
    /// the owner holds too many already.
    @discardableResult
    func hold(_ tab: Item, owner: String, reason: LeaseReason, for duration: TimeInterval) -> Bool {
        guard isEnabled else { return true }
        thaw(tab, reason: reason.rawValue)
        keptUntil[tab.id] = nil
        if reason == .agent { agentUsedAt[tab.id] = Date() }
        guard leases.acquire(page: tab.id, owner: owner, reason: reason, duration: duration, now: Date()) != nil else {
            log("resource governor: lease refused for \(owner) (too many)")
            return false
        }
        return true
    }

    func releaseAll(owner: String) {
        leases.releaseAll(owner: owner)
    }

    func releaseLeases(on tab: Item, owner: String) {
        for lease in leases.leases(on: tab.id, now: Date()) where lease.owner == owner { leases.release(lease.id) }
    }

    func isHeld(_ tab: Item) -> Bool { leases.isHeld(tab.id, now: Date()) }

    // MARK: Background loads

    /// Loads |tabs| in the background through the queue: at most a few at
    /// once (fewer under pressure), the user's own before agents', agents'
    /// before a folder's. Returns false when the governor is off (the
    /// caller loads them itself).
    func queueLoads(_ tabs: [Item], priority: LoadPriority, in browser: BrowserWindowController) -> Bool {
        guard isEnabled else { return false }
        let now = Date()
        for tab in tabs where tab.pane == nil {
            let group = browser.library.space(containing: tab)?.id.uuidString ?? "none"
            if loads.enqueue(LoadRequest(pageID: tab.id, priority: priority, group: group, enqueuedAt: now)) {
                loadsByPage[tab.id] = QueuedLoad(tab, browser)
            }
        }
        pumpLoads()
        return true
    }

    /// Fewer background loads at once under memory pressure, heat or Low
    /// Power Mode (LoadLimits).
    private func applyLoadLimits() {
        let total = LoadLimits.maxConcurrent(pressure: pressure.level, thermal: thermal, lowPower: lowPower)
        loads.maxConcurrent = total
        loads.maxAgentConcurrent = LoadLimits.maxAgentConcurrent(total: total)
    }

    /// The Mac's heat and power state; tests set them.
    var thermalOverride: ThermalState?
    var lowPowerOverride: Bool?
    var thermal: ThermalState {
        if let thermalOverride { return thermalOverride }
        return switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
    }
    var lowPower: Bool { lowPowerOverride ?? ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// Heat or Low Power Mode changed (or a test changed them).
    func deviceStateChanged() {
        applyLoadLimits()
        pumpLoads()
    }

    /// Ends the loads that finished and starts what fits.
    func pumpLoads() {
        guard isEnabled else { return }
        for (id, request) in loads.running {
            guard let tab = loadsByPage[id]?.item else {
                loads.finished(id)
                loadsByPage[id] = nil
                continue
            }
            if let pane = tab.pane, pane.isLoaded, !tab.isLoading, request.startedAt.map({ Date().timeIntervalSince($0) > 0.3 }) ?? true {
                loads.finished(id)
                loadsByPage[id] = nil
            }
        }
        for request in loads.next(now: Date()) {
            let queued = loadsByPage[request.pageID]
            guard let tab = queued?.item, tab.container != nil, tab.pane == nil,
                  let owner = queued?.browser.flatMap({ $0.allTabs.contains { $0 === tab } ? $0 : nil })
                    ?? browsers().first(where: { $0.allTabs.contains { $0 === tab } }) else {
                loads.finished(request.pageID)
                loadsByPage[request.pageID] = nil
                continue
            }
            owner.startBackgroundLoad(tab)
        }
        if !loads.running.isEmpty || !loads.pending.isEmpty { schedulePump() }
    }

    /// One pending pump at a time, however often loads change.
    private var pumpScheduled = false
    private func schedulePump() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        after(0.5) {
            ResourceGovernor.shared.pumpScheduled = false
            ResourceGovernor.shared.pumpLoads()
        }
    }

    // MARK: Pictures for the tab switcher

    /// Whether a picture of |tab| is worth taking as it leaves the screen:
    /// not for a page shown only for a moment (⌃Tab through many tabs), nor
    /// for a frozen one.
    func shouldPicture(_ tab: Item) -> Bool {
        guard isEnabled else { return true }
        guard !isFrozen(tab) else { return false }
        // The first picture is always taken; a page only glanced at while
        // flipping through tabs is not pictured again.
        guard tab.snapshot != nil, let shown = shownAt[tab.id] else { return true }
        return Date().timeIntervalSince(shown) >= 0.4
    }

    /// A picture was taken: it counts against the pictures' byte budget,
    /// and the oldest ones go.
    func pictureTaken(_ image: NSImage, for tab: Item) {
        guard isEnabled else { return }
        let pixels = image.representations.first.map { UInt64($0.pixelsWide * $0.pixelsHigh) }
            ?? UInt64(image.size.width * image.size.height * 4)
        picturedItems[tab.id] = WeakItem(tab)
        for id in pictures.insert(tab.id, cost: max(pixels, 1) * 4) {
            picturedItems[id]?.item?.snapshot = nil
            picturedItems[id] = nil
        }
    }

    // MARK: Measuring

    /// Physical footprint of this process and every process below it (the
    /// engine's helpers: renderers, GPU, network, and any agent runs), and
    /// of this process alone. nil when it cannot be read.
    nonisolated static func footprint() -> (total: UInt64?, own: UInt64, outside: UInt64) {
        var total: UInt64 = 0
        var own: UInt64 = 0
        var outside: UInt64 = 0
        let bundle = Bundle.main.bundlePath + "/"
        var stack = [getpid()]
        var seen = Set<pid_t>()
        var readAny = false
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted else { continue }
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if status == 0 {
                readAny = true
                if pid == getpid() {
                    own = info.ri_phys_footprint
                    total += info.ri_phys_footprint
                } else if executablePath(of: pid)?.hasPrefix(bundle) ?? true {
                    total += info.ri_phys_footprint
                } else {
                    outside += info.ri_phys_footprint
                }
            }
            let estimate = proc_listchildpids(pid, nil, 0)
            guard estimate > 0 else { continue }
            var children = [pid_t](repeating: 0, count: Int(estimate) + 16)
            let count = children.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
            if count > 0 { stack.append(contentsOf: children.prefix(Int(count)).filter { $0 > 0 }) }
        }
        return (readAny ? total : nil, own, outside)
    }

    nonisolated private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: Pages

    /// A DevTools call with a deadline: |done| gets the result, or nil when
    /// it failed or did not answer in time (a frozen or hung page).
    static func call(_ pane: any OACPage, _ method: String, _ params: [String: Any], timeout: Double,
                     done: @escaping @MainActor ([String: Any]?) -> Void) {
        let once = OnceAnswer(done)
        pane.callDevToolsMethod(method, params: params) { result in
            let answer = DevToolsAnswer(result)
            MainActor.assumeIsolated { once.resume(answer.value) }
        }
        after(timeout) { once.resume(nil) }
    }

    /// A DevTools answer, handed from Chromium's callback to the main actor.
    private final class DevToolsAnswer: @unchecked Sendable {
        let value: [String: Any]?
        init(_ value: [String: Any]?) { self.value = value }
    }

    /// Calls |done| once: with the answer, or with nil at the deadline.
    @MainActor
    private final class OnceAnswer {
        private var done: (@MainActor ([String: Any]?) -> Void)?
        init(_ done: @escaping @MainActor ([String: Any]?) -> Void) { self.done = done }
        func resume(_ value: [String: Any]?) {
            let done = self.done
            self.done = nil
            done?(value)
        }
    }

    /// true when a field holds something the page did not load with (text
    /// typed, a box ticked, a file chosen), in the page or a same-origin
    /// frame; beforeunload alone misses most of these.
    static let unsavedWorkScript = """
        (() => {
          const changed = el => {
            if (el.isContentEditable) return el === el.ownerDocument.activeElement && el.textContent.trim().length > 0;
            const tag = el.tagName;
            if (tag === 'TEXTAREA') return el.value !== el.defaultValue;
            if (tag === 'SELECT') return [...el.options].some(o => o.selected !== o.defaultSelected);
            if (tag === 'INPUT') {
              const type = (el.type || 'text').toLowerCase();
              if (type === 'checkbox' || type === 'radio') return el.checked !== el.defaultChecked;
              if (type === 'file') return el.files && el.files.length > 0;
              if (['hidden', 'submit', 'button', 'reset', 'image'].includes(type)) return false;
              return el.value !== el.defaultValue;
            }
            return false;
          };
          const scan = doc => {
            for (const el of doc.querySelectorAll('input, textarea, select, [contenteditable]')) if (changed(el)) return true;
            for (const frame of doc.querySelectorAll('iframe')) {
              try { if (frame.contentDocument && scan(frame.contentDocument)) return true; } catch (e) {}
            }
            return false;
          };
          return scan(document);
        })()
        """
}
