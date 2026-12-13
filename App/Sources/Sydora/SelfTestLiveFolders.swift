import AppKit
import SydoraLocalization
import Darwin
import SydoraCore
import SydoraIntegrations

/// `--selftest --livefolders-test`: Live Folders under the performance
/// constitution, in the real app with a fake github.com (no network, no
/// login): dormant without folders, only shown spaces refresh, equivalent
/// requests shared, profiles kept apart, stale answers dropped, limits and
/// incremental memory. See sydora/docs/LIVE-FOLDERS.md.
extension SelfTest {
    func liveFoldersPerformance(then done: @escaping () -> Void) {
        Task { @MainActor in
            // The Mac as the checks assume it: the app in front, no Low
            // Power Mode, no memory pressure, no heat. The real signals
            // (the self-test's window stays behind; a laptop on battery)
            // would give the cached state, which has no timer.
            LiveFolders.shared.testConditions = { signals in
                signals.appActive = true
                signals.lowPower = false
                signals.pressure = .normal
                signals.thermal = .nominal
            }
            defer { LiveFolders.shared.testConditions = nil }
            if let mode = CommandLine.arguments.first(where: { $0.hasPrefix("--livefolders-memory=") }) {
                await self.liveFoldersMemory(live: mode.hasSuffix("=live"))
            } else {
                await self.runLiveFolders()
            }
            done()
        }
    }

    /// One process per sample: the same 20 spaces × 5 folders × 4 tabs,
    /// either live (fake GitHub, every space visited) or static (the same
    /// tabs, no live source, every space visited). The difference of the two
    /// footprints is what Live Folders itself costs; the sidebar and items
    /// are in both. `sydora/dev/livefolders-memory.sh` runs and compares them.
    private func liveFoldersMemory(live: Bool) async {
        let github = FakeGitHubWeb(library: library)
        LiveFolders.shared.useFetch { url, profile, _ in await github.fetch(url, profile: profile) }
        let before = Self.footprintMB()
        let spaces = (0..<20).map { index in
            let name = index.isMultiple(of: 2) ? "work" : "home"
            return SpaceData(id: UUID(), name: "Live \(index)", icon: "circle.fill", colorHex: "#7B6CF6",
                             profileID: index.isMultiple(of: 2) ? "Default" : "Profile 2",
                             pinned: (0..<5).map { folder in
                                 let seed = (index + folder) % 6
                                 let tabs: [ItemData] = live ? [] : (0..<4).map { offset in
                                     let number = (seed * 2 + offset) % 10 + 1
                                     return ItemData(id: UUID(), kind: .tab, title: "PR \(number)",
                                                     url: "https://github.com/acme/\(name)-repo/pull/\(number)")
                                 }
                                 var data = ItemData(id: UUID(), kind: .folder, customTitle: "Folder \(folder)",
                                                     children: tabs, isExpanded: true)
                                 if live { data.live = LiveSource(kind: .pullRequests, query: "is:pr is:open q\(seed)") }
                                 return data
                             },
                             today: [])
        }
        library.replace(with: LibraryData(profiles: [ProfileData(id: "Default", name: "Work", favorites: []),
                                                     ProfileData(id: "Profile 2", name: "Home", favorites: [])],
                                          spaces: spaces))
        browser.libraryWasReplaced()
        LiveFolders.shared.reevaluate()
        for space in library.spaces {
            browser.switchSpace(to: space)
            await waitUntil { LiveFolders.shared.runningTasks == 0 && github.inFlight == 0 }
        }
        browser.switchSpace(to: library.spaces[0])
        try? await Task.sleep(for: .seconds(3))
        let filled = library.spaces.allSatisfy { $0.pinned.allItems.filter { $0.kind == .folder }.allSatisfy { !$0.children.isEmpty } }
        expect(filled, "live folders memory: every folder has its tabs (\(live ? "live" : "static"))")
        Swift.print(String(format: "[selftest] METRIC livefolders_memory mode=%@ footprint_mb=%.2f delta_mb=%.2f requests=%d",
                           live ? "live" : "static", Self.footprintMB(), Self.footprintMB() - before, github.requests))
    }

    private func runLiveFolders() async {
        let live = LiveFolders.shared
        live.reevaluate()
        expect(live.lifecycle.state == .dormant && !live.hasTimer && live.service.stats.cached == 0,
               "live folders: dormant, no timer and no cache without live folders (\(live.lifecycle.state))")

        let github = FakeGitHubWeb(library: library)
        live.useFetch { url, profile, _ in await github.fetch(url, profile: profile) }

        // 20 spaces alternating two profiles, 5 live folders each (100), whose
        // searches repeat across spaces (6 distinct per profile).
        let footprintBefore = Self.footprintMB()
        let spaces = (0..<20).map { index in
            SpaceData(id: UUID(), name: "Live \(index)", icon: "circle.fill", colorHex: "#7B6CF6",
                      profileID: index.isMultiple(of: 2) ? "Default" : "Profile 2",
                      pinned: (0..<5).map { folder in
                          var data = ItemData(id: UUID(), kind: .folder, customTitle: "Folder \(folder)", children: [],
                                              isExpanded: true)
                          data.live = LiveSource(kind: .pullRequests, query: "is:pr is:open q\((index + folder) % 6)")
                          return data
                      },
                      today: [])
        }
        library.replace(with: LibraryData(profiles: [ProfileData(id: "Default", name: "Work", favorites: []),
                                                     ProfileData(id: "Profile 2", name: "Home", favorites: [])],
                                          spaces: spaces))
        browser.libraryWasReplaced()
        browser.switchSpace(to: library.spaces[0])
        live.reevaluate()
        await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }

        let shown = library.spaces[0]
        let shownFolders = shown.pinned.allItems.filter { $0.live != nil }
        let distinctShown = Set(shownFolders.compactMap { $0.live?.query }).count
        expect(shownFolders.allSatisfy { !$0.children.isEmpty && $0.liveStatus == nil },
               "live folders: every folder of the shown space filled")
        expect(github.searches.count == distinctShown,
               "live folders: \(github.searches.count) searches for \(shownFolders.count) folders of the shown space (\(distinctShown) distinct), none for the 19 hidden spaces")
        expect(github.duplicates == 0, "live folders: no equivalent request sent twice (\(github.duplicates))")
        expect(github.peak <= LiveFolders.policy.activeConcurrency,
               "live folders: at most \(LiveFolders.policy.activeConcurrency) requests at once (peak \(github.peak))")
        expect(live.hasTimer, "live folders: after a round where every shown folder refreshed, the next one is scheduled")
        let hidden = library.spaces[1].pinned.allItems.filter { $0.live != nil }
        expect(hidden.allSatisfy { $0.children.isEmpty }, "live folders: hidden spaces are not refreshed in the background")

        // Showing the other profile's space refreshes it, with its own session.
        browser.switchSpace(to: library.spaces[1])
        await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
        expect(hidden.allSatisfy { folder in
            !folder.children.isEmpty && folder.children.allSatisfy { $0.savedURL.contains("/home-") }
        }, "live folders: a space shown later fills from its own profile's session only")
        expect(github.wrongProfile == 0, "live folders: no request crossed profiles")

        // A space moved to another profile refreshes with that profile's
        // session; the old profile's tabs are replaced.
        let moved = library.spaces[2]
        browser.switchSpace(to: moved)
        await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
        browser.setProfile("Profile 2", for: moved)
        await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
        let movedFolders = moved.pinned.allItems.filter { $0.live != nil }
        expect(movedFolders.allSatisfy { folder in
            !folder.children.isEmpty && folder.children.allSatisfy { $0.savedURL.contains("/home-") }
        }, "live folders: a space moved to another profile shows that profile's results")
        browser.setProfile("Default", for: moved)
        await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }

        // Every space once (100 folders), then the incremental memory.
        for space in library.spaces.dropFirst(2) {
            browser.switchSpace(to: space)
            await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
        }
        let all = library.spaces.flatMap { $0.pinned.allItems.filter { $0.live != nil } }
        expect(all.allSatisfy { !$0.children.isEmpty }, "live folders: all 100 folders filled after visiting their spaces")
        let stats = live.service.stats
        let footprintAfter = Self.footprintMB()
        Swift.print(String(format: "[selftest] METRIC livefolders folders=100 requests=%d search=%d head=%d checks=%d coalesced=%d cache_hits=%d peak=%d cached=%d footprint_delta_mb=%.1f",
                           github.requests, stats.searches.started, stats.heads.started, stats.checks.started,
                           stats.searches.coalesced + stats.heads.coalesced + stats.checks.coalesced,
                           stats.searches.cacheHits + stats.heads.cacheHits + stats.checks.cacheHits,
                           github.peak, stats.cached, footprintAfter - footprintBefore))
        expect(github.requests < 1700, "live folders: \(github.requests) requests for 100 folders (the old loop: 1,700 per round)")

        // Unchanged answers touch nothing (no redraw, no save).
        if let folder = shownFolders.first {
            let entries = folder.children.map { LiveFolders.Entry(url: $0.savedURL, title: $0.savedTitle) }
            expect(!LiveFolders.apply(entries, to: folder), "live folders: an unchanged answer changes nothing")
        }

        // A folder whose search changed while its refresh ran ignores the old answer.
        if let folder = shownFolders.last {
            let before = folder.children.map(\.savedURL)
            folder.live = LiveSource(kind: .pullRequests, query: "is:pr is:open q7")  // not cached, other results
            github.hold = true
            live.refresh(folder)
            await waitUntil { github.inFlight > 0 }
            expect(github.inFlight > 0, "live folders: the refresh is held by the fake server")
            folder.live = LiveSource(kind: .pullRequests, query: "is:pr is:open changed")
            github.hold = false
            github.releaseHeld()
            await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
            expect(folder.children.map(\.savedURL) == before, "live folders: a late answer for an old search is dropped")
        }

        // Signing in shows at once: when a GitHub page of the folder's
        // profile finishes loading, a signed-out folder refreshes past the
        // cache, not at the next round 5–15 minutes later.
        if let folder = shownFolders.first {
            folder.live = LiveSource(kind: .pullRequests, query: "is:pr is:open q8")  // not cached
            github.loggedIn = false
            live.refresh(folder)
            await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
            expect(folder.liveStatus == .signedOut, "live folders: without a session the folder asks to sign in")
            github.loggedIn = true
            try? await Task.sleep(for: .seconds(LiveFolders.signInRetry + 0.2))
            let before = github.searches.count
            live.pageFinishedLoading("https://example.com/", profileID: shown.profileID)
            live.pageFinishedLoading("https://github.com/", profileID: library.spaces[1].profileID)
            await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
            expect(github.searches.count == before && folder.liveStatus == .signedOut,
                   "live folders: a page elsewhere, or GitHub in another profile, asks nothing")
            live.pageFinishedLoading("https://github.com/", profileID: shown.profileID)
            live.pageFinishedLoading("https://github.com/notifications", profileID: shown.profileID)
            await waitUntil { live.runningTasks == 0 && github.inFlight == 0 }
            expect(folder.liveStatus == nil && !folder.children.isEmpty,
                   "live folders: after signing in, the next GitHub page fills the folder at once")
            expect(github.searches.count == before + 1,
                   "live folders: two GitHub pages in a row ask once (\(github.searches.count - before))")
            expect(LiveFolders.isGitHub("https://gist.github.com/x") && !LiveFolders.isGitHub("https://github.community.example/"),
                   "live folders: github.com and its subdomains count as GitHub, look-alikes do not")
        }

        // Default names show in the user's language, also for folders made
        // before they were translated.
        if let folder = shownFolders.dropFirst().first {
            let custom = folder.customTitle
            folder.customTitle = "Meine Pull Requests"
            expect(folder.displayTitle == L("Meine Pull Requests"), "live folders: a default name shows translated (\(folder.displayTitle))")
            folder.customTitle = "Meine Sachen"
            expect(folder.displayTitle == "Meine Sachen", "live folders: a name the user chose stays as typed")
            folder.customTitle = custom
        }

        // No live folders left: dormant, everything released.
        for item in all { item.live = nil }
        live.reevaluate()
        expect(live.lifecycle.state == .dormant && !live.hasTimer && live.service.stats.cached == 0
               && live.runningTasks == 0 && live.service.gate.maxConcurrent == 0,
               "live folders: removing the last live folder stops timer, tasks and cache")
        let requestsAtStop = github.requests
        try? await Task.sleep(for: .seconds(1))
        expect(github.requests == requestsAtStop, "live folders: no request after going dormant")
        live.useFetch { url, profile, headers in await ChromiumFetch.authenticated(url, as: profile, headers: headers) }
    }

    private func waitUntil(timeout: Double = 15, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        try? await Task.sleep(for: .milliseconds(50))
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}

/// github.com's live-folder endpoints, answered from memory after 30 ms.
/// Each profile sees its own repositories ("work-…", "home-…").
@MainActor
private final class FakeGitHubWeb {
    private weak var library: Library?
    var searches: [String] = []
    var requests = 0
    var inFlight = 0
    var peak = 0
    var wrongProfile = 0
    var hold = false
    /// Whether the session is signed in (github.com's logged_in).
    var loggedIn = true
    private var seen: [String: Int] = [:]
    private var held: [CheckedContinuation<Void, Never>] = []

    init(library: Library) {
        self.library = library
    }

    var duplicates: Int { seen.values.reduce(0) { $0 + max(0, $1 - 1) } }

    func releaseHeld() {
        let all = held
        held.removeAll()
        all.forEach { $0.resume() }
    }

    func fetch(_ url: URL, profile: OACProfile) async -> (Data?, Int) {
        let name = library?.profiles.first { $0.chromium === profile }?.id == "Profile 2" ? "home" : "work"
        requests += 1
        seen[name + url.absoluteString, default: 0] += 1
        inFlight += 1
        peak = max(peak, inFlight)
        defer { inFlight -= 1 }
        if hold { await withCheckedContinuation { held.append($0) } }
        try? await Task.sleep(for: .milliseconds(30))
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if components?.path == "/search" {
            let query = components?.queryItems?.first { $0.name == "q" }?.value ?? ""
            searches.append(name + query)
            if !loggedIn {
                return (Data(#"{"payload":{"blackbirdSearchRoute":{"logged_in":false,"results":[]}}}"#.utf8), 200)
            }
            let seed = Int(query.split(separator: "q").last ?? "") ?? 0
            let results = (0..<4).map { offset in
                let number = (seed * 2 + offset) % 10 + 1
                return #"{"number":\#(number),"hl_title":"PR \#(number)","repo":{"repository":{"name":"\#(name)-repo","owner_login":"acme"}}}"#
            }
            return (Data(#"{"payload":{"blackbirdSearchRoute":{"logged_in":true,"results":[\#(results.joined(separator: ","))]}}}"#.utf8), 200)
        }
        if url.path.hasSuffix("/commits") {
            if !url.path.contains("/\(name)-repo/") { wrongProfile += 1 }
            let sha = String(repeating: "c", count: 40)
            return (Data(#"{"payload":{"pullRequestsCommitsRoute":{"commitGroups":[{"commits":[{"oid":"\#(sha)"}]}]}}}"#.utf8), 200)
        }
        if url.path.hasSuffix("/partials/commit_status_icon") {
            if !url.path.contains("/\(name)-repo/") { wrongProfile += 1 }
            return (Data(#"<svg class="octicon-check" aria-label="3 / 3 checks OK"></svg>"#.utf8), 200)
        }
        return (nil, 404)
    }
}
