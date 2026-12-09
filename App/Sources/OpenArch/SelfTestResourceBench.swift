import AppKit
import OpenArchCore
import SydoraRuntime

// Sydora: the resource benchmark (RF-005). `--resource-bench <scenario>`
// builds a library of synthetic tabs across spaces, drives it the way a
// working developer would, and prints what it measured inside the app
// (latencies, residency). sydora/dev/resource-bench.sh starts it, serves the
// pages and measures from outside (footprint of every process, CPU, swap,
// pressure) at each phase; the app waits for the script's acknowledgement
// before it goes on, so the two never measure different moments.
// See sydora/docs/BENCHMARKS.md for what each number means and where each
// measurement starts and ends.

/// Hooks the governor fills in; the benchmark builds without it too
/// (the baseline), and then reports what the tabs themselves say.
@MainActor
enum ResourceBenchHooks {
    /// How many pages are frozen right now.
    static var frozenCount: () -> Int = { 0 }
    /// One line about the governor's state, for the log.
    static var governorState: () -> String = { "governor=absent" }
}

/// A benchmark scenario: how many tabs in how many spaces, and how many of
/// them the simulated working day opens.
struct BenchScenario {
    var name: String
    var tabs: Int
    var spaces: Int
    var visits: Int

    static func named(_ name: String) -> BenchScenario? {
        switch name {
        case "developer": return BenchScenario(name: name, tabs: 50, spaces: 3, visits: 50)
        case "power": return BenchScenario(name: name, tabs: 150, spaces: 6, visits: 120)
        case "ai": return BenchScenario(name: name, tabs: 300, spaces: 12, visits: 160)
        case "stress": return BenchScenario(name: name, tabs: 500, spaces: 20, visits: 200)
        default:
            // "custom:<tabs>:<spaces>:<visits>"
            let parts = name.split(separator: ":")
            guard parts.count == 4, parts[0] == "custom", let tabs = Int(parts[1]), let spaces = Int(parts[2]),
                  let visits = Int(parts[3]), tabs > 0, spaces > 0 else { return nil }
            return BenchScenario(name: name, tabs: tabs, spaces: spaces, visits: min(visits, tabs))
        }
    }
}

/// SplitMix64: the same sequence on every run and every build.
struct BenchRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { bound <= 0 ? 0 : Int(next() % UInt64(bound)) }
}

extension SelfTest {
    private static func argument(_ name: String) -> String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    func resourceBench(scenarioName: String) {
        guard let scenario = BenchScenario.named(scenarioName) else {
            Swift.print("[selftest] FAIL unknown bench scenario \(scenarioName)")
            return
        }
        let base = Self.argument("--bench-base") ?? "http://127.0.0.1:8000/"
        let ackDir = Self.argument("--bench-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let switches = Int(Self.argument("--bench-switches") ?? "") ?? 60
        let restores = Int(Self.argument("--bench-restores") ?? "") ?? 20
        let cycles = Int(Self.argument("--bench-cycles") ?? "") ?? 3
        let settle = Double(Self.argument("--bench-settle") ?? "") ?? 150
        // Soak runs: idle time after each cycle (the governor's age and
        // freeze rules act in real time while the app sits there).
        let cycleIdle = Double(Self.argument("--bench-cycle-idle") ?? "") ?? 0
        var random = BenchRandom(seed: 0x5D0_7A)

        // N tabs, round-robin over W spaces, all on one profile.
        var spaces: [SpaceData] = []
        for index in 0..<scenario.spaces {
            let today = stride(from: index, to: scenario.tabs, by: scenario.spaces).map { number in
                ItemData(id: UUID(), kind: .tab, title: "Page \(number)", url: "\(base)\(number).html")
            }
            spaces.append(SpaceData(id: UUID(), name: "Space \(index + 1)", icon: "circle.fill", colorHex: "#9C99BA",
                                    profileID: "Default", pinned: [], today: today))
        }
        library.replace(with: LibraryData(profiles: [ProfileData(id: "Default", name: "Bench", favorites: [])],
                                          spaces: spaces))
        browser.libraryWasReplaced()
        let allSpaces = library.spaces
        Swift.print("[selftest] BENCH scenario=\(scenario.name) tabs=\(scenario.tabs) spaces=\(scenario.spaces) visits=\(scenario.visits)")

        var opens = LatencyStats(), tabSwitches = LatencyStats()
        var visited: [Item] = []
        var unvisited = allSpaces.map { $0.today.allTabs }
        let hotSpaces = max(1, (scenario.spaces + 2) / 3)

        func report(_ phase: String) {
            let tabs = allSpaces.flatMap(\.today.allTabs)
            let resident = tabs.filter { $0.pane != nil }.count
            let asleep = tabs.filter(\.isAsleep).count
            let visible = browser.visibleTabs.count
            Swift.print("[selftest] BENCH phase=\(phase) registered=\(tabs.count) resident=\(resident) visible=\(visible) "
                        + "frozen=\(ResourceBenchHooks.frozenCount()) hibernated=\(asleep) "
                        + "cold=\(tabs.count - resident - asleep) \(ResourceBenchHooks.governorState())")
        }

        /// Prints the phase, then waits until the script has measured it.
        func checkpoint(_ phase: String, then next: @escaping () -> Void) {
            report(phase)
            Swift.print("[selftest] STEP bench wait \(phase)")
            guard let ackDir else { return after(1) { next() } }
            let ack = ackDir.appendingPathComponent("\(phase).ack")
            let deadline = Date().addingTimeInterval(180)
            func poll() {
                if FileManager.default.fileExists(atPath: ack.path) || Date() > deadline { return next() }
                after(0.2) { poll() }
            }
            poll()
        }

        // Steps through the working day: mostly new tabs (in the hot spaces
        // more often), every third step back to one of the last eight.
        var step = 0
        func work(then next: @escaping () -> Void) {
            let remaining = unvisited.reduce(0) { $0 + $1.count }
            guard visited.count < scenario.visits, remaining > 0 else { return next() }
            step += 1
            if step % 3 == 0, visited.count > 2 {
                let tab = visited[visited.count - 1 - random.below(min(8, visited.count - 1))]
                measureShow(tab, interactive: false) { content, _ in
                    tabSwitches.add(content)
                    after(0.1) { work(then: next) }
                }
                return
            }
            let preferHot = random.below(10) < 7
            var spaceIndex = preferHot ? random.below(hotSpaces) : random.below(scenario.spaces)
            if unvisited[spaceIndex].isEmpty {
                spaceIndex = unvisited.firstIndex { !$0.isEmpty } ?? spaceIndex
            }
            let tab = unvisited[spaceIndex].removeFirst()
            visited.append(tab)
            measureShow(tab, interactive: false) { content, _ in
                opens.add(content)
                after(0.25) { work(then: next) }
            }
        }

        func switchSpaces(_ count: Int, stats: (LatencyStats, LatencyStats, LatencyStats), then next: @escaping ((LatencyStats, LatencyStats, LatencyStats)) -> Void) {
            guard count > 0 else { return next(stats) }
            var (ui, content, interactive) = stats
            let index = (allSpaces.firstIndex { $0 === browser.state.space } ?? 0) + 1
            let space = allSpaces[index % allSpaces.count]
            let start = Date()
            browser.switchSpace(to: space)
            ui.add(Date().timeIntervalSince(start) * 1000)
            guard let tab = browser.state.activeItem, tab.kind == .tab else {
                return after(0.3) { switchSpaces(count - 1, stats: (ui, content, interactive), then: next) }
            }
            waitForContent(tab, since: start) { contentMs in
                content.add(contentMs)
                self.waitForInteractive(tab, since: start) { interactiveMs in
                    if let interactiveMs { interactive.add(interactiveMs) }
                    after(0.4) { switchSpaces(count - 1, stats: (ui, content, interactive), then: next) }
                }
            }
        }

        func restore(_ tabs: [Item], stats: (LatencyStats, LatencyStats), then next: @escaping ((LatencyStats, LatencyStats)) -> Void) {
            guard let tab = tabs.first else { return next(stats) }
            var (content, interactive) = stats
            measureShow(tab, interactive: true) { contentMs, interactiveMs in
                content.add(contentMs)
                if let interactiveMs { interactive.add(interactiveMs) }
                after(0.3) { restore(Array(tabs.dropFirst()), stats: (content, interactive), then: next) }
            }
        }

        func cycle(_ number: Int, then next: @escaping () -> Void) {
            guard number <= cycles else { return next() }
            var picks: [Item] = []
            for space in allSpaces {
                let tabs = space.today.allTabs
                for _ in 0..<3 where !tabs.isEmpty { picks.append(tabs[random.below(tabs.count)]) }
            }
            func visit(_ rest: ArraySlice<Item>) {
                guard let tab = rest.first else {
                    return after(cycleIdle) { checkpoint("cycle-\(number)") { cycle(number + 1, then: next) } }
                }
                measureShow(tab, interactive: false) { _, _ in after(0.15) { visit(rest.dropFirst()) } }
            }
            visit(picks[...])
        }

        checkpoint("setup") {
            let workStart = Date()
            work {
                Swift.print("[selftest] BENCH result=open-new-tab content_ms \(opens.summary)")
                Swift.print("[selftest] BENCH result=switch-recent-tab content_ms \(tabSwitches.summary)")
                Swift.print("[selftest] BENCH work_seconds=\(Int(Date().timeIntervalSince(workStart)))")
                checkpoint("work") {
                    Swift.print("[selftest] STEP bench settling \(Int(settle)) s")
                    after(settle) {
                        checkpoint("settle") {
                            switchSpaces(switches, stats: (LatencyStats(), LatencyStats(), LatencyStats())) { ui, content, interactive in
                                Swift.print("[selftest] BENCH result=switch-space ui_ms \(ui.summary)")
                                Swift.print("[selftest] BENCH result=switch-space content_ms \(content.summary)")
                                Swift.print("[selftest] BENCH result=switch-space interactive_ms \(interactive.summary)")
                                checkpoint("switch") {
                                    // Forced hibernation of tabs not on screen,
                                    // then each shown again: the cost of a
                                    // restore, the same in every build.
                                    let candidates = visited.filter { tab in
                                        tab.pane != nil && !self.browser.visibleTabs.contains { $0 === tab }
                                    }
                                    let chosen = Array(candidates.suffix(restores))
                                    chosen.forEach { self.browser.sleep($0) }
                                    after(1) {
                                        restore(chosen, stats: (LatencyStats(), LatencyStats())) { content, interactive in
                                            Swift.print("[selftest] BENCH result=restore-hibernated content_ms \(content.summary)")
                                            Swift.print("[selftest] BENCH result=restore-hibernated interactive_ms \(interactive.summary)")
                                            checkpoint("restore") {
                                                cycle(1) {
                                                    checkpoint("done") {
                                                        Swift.print("[selftest] DONE failures=0 []")
                                                        Self.quit()
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Shows |tab| and measures until its page has content (loaded, not
    /// loading) and, with |interactive|, until the page answers a script.
    private func measureShow(_ tab: Item, interactive: Bool, then done: @escaping (Double, Double?) -> Void) {
        let start = Date()
        browser.select(tab, focus: false)
        waitForContent(tab, since: start) { content in
            guard interactive else { return done(content, nil) }
            self.waitForInteractive(tab, since: start) { done(content, $0) }
        }
    }

    /// Milliseconds from |start| until |tab|'s page is loaded and done
    /// loading (polled every 5 ms; 15 s at most).
    func waitForContent(_ tab: Item, since start: Date, then done: @escaping (Double) -> Void) {
        func ready() -> Bool {
            guard let pane = tab.pane else { return false }
            return pane.isLoaded && !tab.isLoading && pane.url.hasPrefix("http")
        }
        func poll() {
            let elapsed = Date().timeIntervalSince(start)
            if ready() || elapsed > 15 { return done(elapsed * 1000) }
            after(0.005) { poll() }
        }
        poll()
    }

    /// Milliseconds from |start| until |tab|'s page runs a script and says
    /// it is complete: its main thread answers. nil if it never did (10 s).
    func waitForInteractive(_ tab: Item, since start: Date, then done: @escaping (Double?) -> Void) {
        func ask() {
            guard Date().timeIntervalSince(start) < 10, let pane = tab.pane else { return done(nil) }
            pane.callDevToolsMethod("Runtime.evaluate", params: ["expression": "document.readyState", "returnByValue": true]) { result in
                MainActor.assumeIsolated {
                    let value = (result?["result"] as? [String: Any])?["value"] as? String
                    if value == "complete" { return done(Date().timeIntervalSince(start) * 1000) }
                    after(0.02) { ask() }
                }
            }
        }
        ask()
    }
}
