import AppKit
import QuartzCore
import SydoraIntegrations

/// Sydora: two browser windows on two displays, measured.
/// `--selftest --two-window-bench` (sydora/dev/two-window-bench.sh).
///
/// Every number is main-thread CPU time, not wall time: the time the main
/// thread cannot draw either window. It includes the work an action leaves
/// for later (delayed layouts, SwiftUI updates), and other apps on a busy Mac
/// hardly move it. Synthetic pages only; nothing here logs an address.
extension SelfTest {
    func twoWindowBench(then done: @escaping () -> Void) {
        Task { @MainActor in
            guard let app = NSApp.delegate as? AppDelegate else { return done() }
            let started = ProcessInfo.processInfo.systemUptime
            library.replace(with: Self.twoWindowLibrary())
            browser.libraryWasReplaced()
            let first = browser
            let second = app.openWindow(isPrivate: false, showingCommandBar: false)
            let screens = NSScreen.screens
            first.window?.setFrame(screens[0].visibleFrame, display: true)
            second.window?.setFrame(screens[screens.count > 1 ? 1 : 0].visibleFrame, display: true)
            first.switchSpace(to: library.spaces[0])
            second.switchSpace(to: library.spaces[1])
            for (window, space) in [(first, library.spaces[0]), (second, library.spaces[1])] {
                for tab in space.today.items.prefix(3).reversed() {
                    window.select(tab)
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }
            try? await Task.sleep(for: .seconds(1))
            var report: [String: Any] = ["displays": screens.count, "build": UXProbe.buildConfig]

            // Focus moves from one display to the other, as a click does.
            report["focus_flip"] = await cost(times: 40) { index in
                let (from, to) = index.isMultiple(of: 2) ? (first, second) : (second, first)
                from.selfTestInBack = true
                to.selfTestInBack = false
                NotificationCenter.default.post(name: NSWindow.didResignMainNotification, object: from.window)
                NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: to.window)
            }
            (first.selfTestInBack, second.selfTestInBack) = (false, false)
            // A window dragged: one event per frame.
            report["window_move"] = await cost(times: 90) { _ in
                NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: second.window)
            }
            let width = library.settings.sidebarWidth
            first.beginSidebarResize()
            report["sidebar_drag"] = await cost(times: 60) { index in
                first.resizeSidebar(to: 240 + CGFloat(index % 30) * 3)
            }
            first.endSidebarResize()
            library.settings.sidebarWidth = width
            first.layoutContent()
            second.layoutContent()
            // Tabs switched in one window while the other shows its own page.
            let tabs = Array(library.spaces[0].today.items.prefix(3))
            report["tab_switch"] = await cost(times: 45) { index in first.select(tabs[index % 3]) }

            // The command bar's index at the size of a long-lived profile.
            let profile = first.state.space.profileID
            first.history.importVisits(Self.syntheticVisits(35_000), profile: profile)
            // A page that counts in its title (mail, a timer).
            if let pane = tabs[0].pane {
                let title = tabs[0].liveTitle ?? ""
                report["title_change"] = await cost(times: 200, pause: 4) { index in
                    first.pane(pane, titleDidChange: "(\(index)) Inbox")
                }
                first.pane(pane, titleDidChange: title)
            }
            report["page_visit"] = await cost(times: 200, pause: 4) { index in
                first.history.recordVisit(url: "https://visit.example/\(index)", title: "Visit \(index)", profile: profile)
            }
            let suggestions = library.settings.searchSuggestions
            library.settings.searchSuggestions = false
            first.commandBar.show(mode: .newTab)
            let model = first.commandBar.model
            let words = ["s", "si", "sit", "site", "site1", "site12", "page", "page 1", "path", "exa", "example/p", "nothing-here"]
            var round = 0
            report["keystroke"] = await cost(times: words.count * 8) { index in
                // A page visited between keystrokes: nothing is answered from a cache.
                if index % words.count == 0 {
                    round += 1
                    first.history.recordVisit(url: "https://typing.example/\(round)", title: nil, profile: profile)
                }
                model.query = words[index % words.count]
            }
            // The history part alone: what moves out of the interface's way.
            report["history_query"] = await cost(times: words.count * 8, pause: 2) { index in
                first.history.recordVisit(url: "https://typing.example/q", title: nil, profile: profile)
                _ = first.history.search(words[index % words.count], in: .profile(profile), limit: 8)
                _ = first.history.inlineCompletion(for: words[index % words.count], profile: profile)
            }
            model.reset(mode: .newTab)
            first.commandBar.hide()
            library.settings.searchSuggestions = suggestions
            // Music from a tab in the background, shown by both sidebars.
            let player = tabs[1]
            first.select(tabs[0])
            var media = MediaState()
            (media.playing, media.audible, media.title) = (true, true, "Synthetic song")
            player.media = media
            report["media_playing"] = await cost(times: 120) { _ in }
            player.media = nil
            // The same time after launch in every build, however fast the
            // steps above were: Chromium still starts services meanwhile.
            while ProcessInfo.processInfo.systemUptime < started + 45 { try? await Task.sleep(for: .milliseconds(200)) }
            report["idle_5s"] = await UXProbe.idle(seconds: 5)

            let url = AppPaths.support.appendingPathComponent("two-window-bench.json")
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) {
                try? data.write(to: url)
            }
            Swift.print("[selftest] two-window-bench written to \(url.path)")
            second.window?.performClose(nil)
            done()
        }
    }

    /// Runs |action| |times| times, a frame apart, then lets delayed work
    /// finish. `sync_ms`: the main thread's CPU inside the action;
    /// `total_ms_per_action`: all of it, with what the action left for later.
    private func cost(times: Int, pause: Int = 16, _ action: (Int) -> Void) async -> [String: Any] {
        func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }
        try? await Task.sleep(for: .milliseconds(300))
        var samples: [Double] = []
        let before = cpu()
        for index in 0..<times {
            let start = cpu()
            action(index)
            samples.append(cpu() - start)
            try? await Task.sleep(for: .milliseconds(pause))
        }
        try? await Task.sleep(for: .milliseconds(500))
        return ["sync_ms": UXSample.percentiles(samples), "total_ms_per_action": (cpu() - before) / Double(times)]
    }

    static func syntheticVisits(_ count: Int) -> [ImportedVisit] {
        let now = Date()
        let filler = String(repeating: "abcdef0123456789", count: 14)  // addresses average ~300 characters
        return (0..<count).map {
            ImportedVisit(url: "https://site\($0 % 900).example/path/\($0)?ref=\(filler)&n=\($0)",
                          title: "Page \($0) of site \($0 % 900)", visitCount: 1 + $0 % 7,
                          lastVisit: now.addingTimeInterval(-Double($0) * 60))
        }
    }

    private static func twoWindowLibrary() -> LibraryData {
        func tab(_ index: Int) -> ItemData {
            ItemData(id: UUID(), kind: .tab, title: "Synthetic tab \(index)", url: UXProbe.page(index))
        }
        func space(_ name: String, _ color: String, from start: Int) -> SpaceData {
            SpaceData(id: UUID(), name: name, icon: "leaf", colorHex: color, profileID: "Default",
                      pinned: (0..<20).map { tab(start + $0) }, today: (20..<150).map { tab(start + $0) })
        }
        return LibraryData(profiles: [ProfileData(id: "Default", name: "Bench", favorites: (0..<6).map { tab(9_000 + $0) })],
                           spaces: [space("Left", "#9C99BA", from: 0), space("Right", "#7FB38A", from: 1_000)])
    }
}
