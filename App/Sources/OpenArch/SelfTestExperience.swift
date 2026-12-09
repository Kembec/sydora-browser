import AppKit
import Darwin
import OpenArchCore
import QuartzCore

/// Sydora: how the browser *feels*, measured. Two suites:
///
/// - `--selftest --ux-bench [--ux-sizes 100,500,1000]`: the perceptual
///   baseline (sydora/docs/EXPERIENCE.md). Synthetic libraries of 100, 500
///   and 1,000 registered tabs, only a few of them loaded, pages from
///   `data:` URLs so the network never counts. Latencies end at the next
///   display refresh the main thread is free for: what Sydora adds before
///   the screen can change, not what a web site needs.
/// - `--selftest --ux-test`: deterministic checks of transitions (gesture
///   cancel, rapid A→B→C, focus, sleeping tabs, Reduce Motion).
///
/// Nothing here logs URLs, titles or pictures: only counts and times.
extension SelfTest {
    // MARK: Bench

    func experienceBench(sizes: [Int], then done: @escaping () -> Void) {
        Task { @MainActor in
            var report: [String: Any] = ["environment": UXProbe.environment(window: browser.window)]
            var runs: [[String: Any]] = []
            for size in sizes {
                Swift.print("[selftest] STEP ux-bench \(size) tabs")
                runs.append(await benchRun(tabs: size))
            }
            report["runs"] = runs
            let url = AppPaths.support.appendingPathComponent("ux-bench.json")
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) {
                try? data.write(to: url)
            }
            Swift.print("[selftest] ux-bench written to \(url.path)")
            done()
        }
    }

    private func benchLibrary(tabs count: Int) -> LibraryData {
        // 10 % pinned in folders of 10 (every other folder open, one level
        // of nesting), the rest in Today: the shape of a real long session.
        let pinnedCount = count / 10
        var pinned: [ItemData] = []
        var made = 0
        var folderIndex = 0
        while made < pinnedCount {
            let n = min(10, pinnedCount - made)
            var children = (0..<n).map { benchTab(made + $0) }
            made += n
            if folderIndex % 3 == 2, children.count > 4 {
                // A nested folder inside.
                let inner = Array(children.suffix(4))
                children.removeLast(4)
                children.append(ItemData(id: UUID(), kind: .folder, title: "Inner \(folderIndex)", children: inner,
                                         isExpanded: true))
            }
            pinned.append(ItemData(id: UUID(), kind: .folder, title: "Folder \(folderIndex)", children: children,
                                   isExpanded: folderIndex % 2 == 0))
            folderIndex += 1
        }
        // Three resident pages first in Today, then the registered ones.
        let resident = (0..<3).map { ItemData(id: UUID(), kind: .tab, title: "Resident \($0)", url: UXProbe.page($0)) }
        let today = resident + (pinnedCount..<(count - 3)).map { benchTab($0) }
        let small = (0..<20).map { benchTab(100_000 + $0) }
        return LibraryData(
            profiles: [ProfileData(id: "Default", name: "Bench", favorites: (0..<6).map { benchTab(200_000 + $0) })],
            spaces: [
                SpaceData(id: UUID(), name: "Bench A", icon: "gauge.with.dots.needle.33percent", colorHex: "#9C99BA",
                          profileID: "Default", pinned: pinned, today: today),
                SpaceData(id: UUID(), name: "Bench B", icon: "leaf", colorHex: "#7FB38A",
                          profileID: "Default", pinned: [], today: small),
            ])
    }

    /// A registered tab: never loaded by the bench unless it says so.
    private func benchTab(_ index: Int) -> ItemData {
        ItemData(id: UUID(), kind: .tab, title: "Synthetic tab \(index)", url: UXProbe.page(index))
    }

    private func benchRun(tabs count: Int) async -> [String: Any] {
        let probe = UXProbe(window: browser.window)
        UXProbe.missedTicks = 0
        RenderProbe.isOn = true
        defer { RenderProbe.isOn = false }
        var run: [String: Any] = ["registered_tabs": count]

        // First sidebar render of the whole library.
        let footprintBefore = UXProbe.footprint()
        browser.prepareForLibraryReplacement()  // as the importers do
        let firstRender = await probe.measure(probe: "library") {
            library.replace(with: benchLibrary(tabs: count))
            browser.libraryWasReplaced()
        }
        run["library_first_render"] = firstRender.json
        guard let spaceA = library.spaces.first, library.spaces.count >= 2 else { return run }
        let resident = Array(spaceA.today.items.prefix(3))

        // Load the three resident pages (data: URLs, no network).
        for tab in resident {
            browser.select(tab)
            _ = await probe.waitUntil(timeout: 8) { tab.pane != nil && !tab.isLoading }
        }
        try? await Task.sleep(for: .milliseconds(500))
        run["footprint_mb_main"] = Double(UXProbe.footprint() - footprintBefore) / 1_048_576

        // Resident switch A → B → C, 30 times.
        var switchSamples: [UXSample] = []
        for rep in 0..<30 {
            let target = resident[rep % 3]
            switchSamples.append(await probe.measure(probe: "switch") { browser.select(target) })
            try? await Task.sleep(for: .milliseconds(40))
        }
        run["switch_resident"] = UXSample.summary(switchSamples)

        // Rapid A → B → C within one frame: must end on C, with C's pane
        // the only one shown.
        let rapid = await probe.measure(probe: "rapid") {
            browser.select(resident[0]); browser.select(resident[1]); browser.select(resident[2])
        }
        run["switch_rapid_abc"] = rapid.json

        // Space switch, there and back, 10 times.
        var spaceSamples: [UXSample] = []
        for _ in 0..<10 {
            spaceSamples.append(await probe.measure(probe: "space") { browser.switchSpace(by: 1) })
            try? await Task.sleep(for: .milliseconds(60))
            spaceSamples.append(await probe.measure(probe: "space") { browser.switchSpace(by: -1) })
            try? await Task.sleep(for: .milliseconds(60))
        }
        run["switch_space"] = UXSample.summary(spaceSamples)

        // Folder open and close.
        if let folder = spaceA.pinned.items.first(where: { $0.kind == .folder }) {
            var folderSamples: [UXSample] = []
            for _ in 0..<10 {
                folderSamples.append(await probe.measure(probe: "folder") { browser.click(folder, modifiers: []) })
                try? await Task.sleep(for: .milliseconds(40))
            }
            run["folder_toggle"] = UXSample.summary(folderSamples)
        }

        // A page that is not loaded yet (new page): to the first frame, and
        // to interactive (loaded).
        var newPage: [UXSample] = []
        for tab in spaceA.today.items.dropFirst(3).prefix(5) {
            var sample = await probe.measure(probe: "new-page") { browser.select(tab) }
            let start = sample.start
            let ok = await probe.waitUntil(timeout: 8) { tab.pane != nil && !tab.isLoading }
            sample.interactiveMs = ok ? (CACurrentMediaTime() - start) * 1000 : nil
            newPage.append(sample)
            browser.unload(tab)
        }
        run["open_new_page"] = UXSample.summary(newPage)

        // A sleeping tab woken up.
        var wake: [UXSample] = []
        for _ in 0..<5 {
            let tab = resident[1]
            browser.select(resident[0])
            browser.sleep(tab)
            var sample = await probe.measure(probe: "wake") { browser.select(tab) }
            let start = sample.start
            let ok = await probe.waitUntil(timeout: 8) { tab.pane != nil && !tab.isLoading }
            sample.interactiveMs = ok ? (CACurrentMediaTime() - start) * 1000 : nil
            wake.append(sample)
        }
        run["wake_sleeping_tab"] = UXSample.summary(wake)

        // Tab switcher pictures: time to a picture and its size.
        var shots: [Double] = []
        var bytes: [Double] = []
        for rep in 0..<6 {
            let tab = resident[rep % 3]
            tab.snapshot = nil
            let start = CACurrentMediaTime()
            TabSnapshots.capture(tab)
            if await probe.waitUntil(timeout: 4, { tab.snapshot != nil }), let image = tab.snapshot {
                shots.append((CACurrentMediaTime() - start) * 1000)
                let pixels = image.representations.first.map { Double($0.pixelsWide * $0.pixelsHigh) } ?? 0
                bytes.append(pixels * 4)
            }
        }
        run["snapshot_capture_ms"] = UXSample.percentiles(shots)
        run["snapshot_decoded_bytes"] = UXSample.percentiles(bytes)

        // Swipe between spaces and back: the frames of the spring.
        if let swipe = browser.sidebarSwipe {
            var hitches: [[String: Any]] = []
            for distance in [-120.0, 120.0] {
                let frames = await probe.frames(for: 0.5) {
                    swipe.update(began: true, changed: false, ended: false, fingerDelta: 0, verticalDelta: 0, inSidebar: true)
                    for _ in 0..<8 {
                        swipe.update(began: false, changed: true, ended: false, fingerDelta: distance / 8, verticalDelta: 0,
                                     inSidebar: true)
                    }
                    swipe.update(began: false, changed: false, ended: true, fingerDelta: 0, verticalDelta: 0, inSidebar: true)
                }
                hitches.append(frames)
            }
            run["swipe_animation_frames"] = hitches
        }

        // Idle: 5 s with nothing happening (and no display link of ours).
        probe.finish()
        try? await Task.sleep(for: .milliseconds(500))
        run["idle_5s"] = await UXProbe.idle(seconds: 5)
        run["missed_refreshes"] = UXProbe.missedTicks
        return run
    }
}

// MARK: - Probes

/// Counts SwiftUI body evaluations of the sidebar's views while the bench
/// runs; a static flag check otherwise.
@MainActor
enum RenderProbe {
    static var isOn = false
    private(set) static var counts: [String: Int] = [:]

    static func hit(_ name: String) {
        guard isOn else { return }
        counts[name, default: 0] += 1
    }

    static func take() -> [String: Int] {
        defer { counts = [:] }
        return counts
    }
}

struct UXSample {
    var start: CFTimeInterval
    /// Main thread busy with the action itself.
    var syncMs: Double
    /// From the action to the next display refresh the main thread served.
    var visualMs: Double
    var interactiveMs: Double?
    var bodies: [String: Int]

    var json: [String: Any] {
        var out: [String: Any] = ["sync_ms": syncMs, "visual_ms": visualMs, "bodies": bodies]
        if let interactiveMs { out["interactive_ms"] = interactiveMs }
        return out
    }

    static func percentiles(_ values: [Double]) -> [String: Any] {
        guard !values.isEmpty else { return ["n": 0] }
        let sorted = values.sorted()
        func p(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))] }
        return ["n": sorted.count, "p50": p(0.5), "p95": p(0.95), "max": sorted.last!, "min": sorted.first!]
    }

    static func summary(_ samples: [UXSample]) -> [String: Any] {
        var bodies: [String: Int] = [:]
        for sample in samples { bodies.merge(sample.bodies, uniquingKeysWith: +) }
        let perAction = bodies.mapValues { Double($0) / Double(max(samples.count, 1)) }
        var out: [String: Any] = [
            "sync_ms": percentiles(samples.map(\.syncMs)),
            "visual_ms": percentiles(samples.map(\.visualMs)),
            "bodies_per_action": perAction,
        ]
        let interactive = samples.compactMap(\.interactiveMs)
        if !interactive.isEmpty { out["interactive_ms"] = percentiles(interactive) }
        return out
    }
}

/// Display refreshes, through the window's own display link (macOS 14+).
@MainActor
final class UXProbe: NSObject {
    private weak var window: NSWindow?
    private var link: CADisplayLink?
    private var ticks: [CFTimeInterval] = []
    private var waiter: CheckedContinuation<CFTimeInterval, Never>?

    init(window: NSWindow?) {
        self.window = window
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        ticks.append(now)
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: now)
        }
    }

    private func start() {
        guard link == nil, let view = window?.contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// One display link for the whole run: a new one per sample sometimes
    /// took a second to deliver its first refresh.
    func finish() {
        link?.invalidate()
        link = nil
    }

    /// Refreshes that never came (window hidden or occluded): the sample is
    /// then worthless, and the report says how many.
    static var missedTicks = 0

    private func nextTick() async -> CFTimeInterval {
        await withCheckedContinuation { continuation in
            waiter = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let waiter = self.waiter else { return }
                    self.waiter = nil
                    Self.missedTicks += 1
                    waiter.resume(returning: CACurrentMediaTime())
                }
            }
        }
    }

    /// Runs |action| and waits for the next refresh after it.
    func measure(probe: String, _ action: () -> Void) async -> UXSample {
        start()
        // Settle on a refresh first, so the action starts at a frame's start.
        _ = await nextTick()
        _ = RenderProbe.take()
        let start = CACurrentMediaTime()
        action()
        let synced = CACurrentMediaTime()
        let shown = await nextTick()
        return UXSample(start: start, syncMs: (synced - start) * 1000, visualMs: (shown - start) * 1000,
                        interactiveMs: nil, bodies: RenderProbe.take())
    }

    /// Frame intervals while |action|'s animation runs.
    func frames(for seconds: Double, _ action: () -> Void) async -> [String: Any] {
        start()
        _ = await nextTick()
        ticks = []
        _ = RenderProbe.take()
        action()
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        let nominal = link.map { $0.targetTimestamp - $0.timestamp } ?? (1.0 / 60)
        let intervals = zip(ticks.dropFirst(), ticks).map { ($0 - $1) * 1000 }
        let budget = nominal * 1000
        return [
            "frames": intervals.count,
            "nominal_ms": budget,
            "interval_ms": UXSample.percentiles(intervals),
            "hitches": intervals.filter { $0 > budget * 1.5 }.count,
            "bodies": RenderProbe.take(),
        ]
    }

    func waitUntil(timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = CACurrentMediaTime() + timeout
        while CACurrentMediaTime() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    // MARK: Process numbers

    static func footprint() -> UInt64 {
        usage(getpid())?.ri_phys_footprint ?? 0
    }

    private static func usage(_ pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info : nil
    }

    private static func children() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return count > 0 ? Array(pids.prefix(Int(count))) : []
    }

    /// CPU time (main process and Chromium's helpers), wake-ups and memory
    /// over |seconds| of doing nothing.
    static func idle(seconds: Double) async -> [String: Any] {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func ns(_ ticks: UInt64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) }
        let pids = [getpid()] + children()
        let before = pids.compactMap { pid in usage(pid).map { (pid, $0) } }
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        var mainCPU = 0.0, helperCPU = 0.0, wakeups = 0.0, footprint = 0.0, energy = 0.0
        for (pid, start) in before {
            guard let end = usage(pid) else { continue }
            let cpu = ns(end.ri_user_time - start.ri_user_time + end.ri_system_time - start.ri_system_time) / 1e6
            if pid == getpid() { mainCPU = cpu } else { helperCPU += cpu }
            wakeups += Double(end.ri_pkg_idle_wkups - start.ri_pkg_idle_wkups + end.ri_interrupt_wkups - start.ri_interrupt_wkups)
            footprint += Double(end.ri_phys_footprint)
            energy += Double(end.ri_billed_energy - start.ri_billed_energy)
        }
        return [
            "seconds": seconds,
            "cpu_ms_main": mainCPU,
            "cpu_ms_helpers": helperCPU,
            "cpu_percent_total": (mainCPU + helperCPU) / (seconds * 10),
            "wakeups_per_s": wakeups / seconds,
            "footprint_mb_all": footprint / 1_048_576,
            "billed_energy_mj": energy / 1e6,
            "processes": before.count,
        ]
    }

    static func environment(window: NSWindow?) -> [String: Any] {
        func sysctl(_ name: String) -> String {
            var size = 0
            sysctlbyname(name, nil, &size, nil, 0)
            var buffer = [UInt8](repeating: 0, count: max(size, 1))
            sysctlbyname(name, &buffer, &size, nil, 0)
            return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        let info = ProcessInfo.processInfo
        let screen = window?.screen ?? NSScreen.main
        return [
            "model": sysctl("hw.model"),
            "cpu": sysctl("machdep.cpu.brand_string"),
            "cores": info.activeProcessorCount,
            "memory_gb": Double(info.physicalMemory) / 1_073_741_824,
            "os": info.operatingSystemVersionString,
            "display_max_fps": screen?.maximumFramesPerSecond ?? 0,
            "backing_scale": screen?.backingScaleFactor ?? 0,
            "thermal_state": info.thermalState.rawValue,
            "low_power": info.isLowPowerModeEnabled,
            "commit": Bundle.main.object(forInfoDictionaryKey: "OpenArchCommit") as? String ?? "?",
            "build_config": buildConfig,
            "load_average": loadAverage(),
            "reduce_motion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        ]
    }

    /// Compare runs of one configuration only: with Swift 6.2 a release
    /// build may fall back to debug (sydora/docs/KNOWN-ISSUES.md).
    static var buildConfig: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    private static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        return loads
    }

    /// A small synthetic page, no network.
    static func page(_ index: Int) -> String {
        let html = "<!doctype html><title>Synthetic \(index)</title><body style='font:14px system-ui;margin:40px'>"
            + "<h1>Synthetic page \(index)</h1>" + String(repeating: "<p>Lorem ipsum dolor sit amet.</p>", count: 40)
        return "data:text/html;charset=utf-8," + (html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }
}
