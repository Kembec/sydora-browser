import AppKit
import SydoraLocalization
import SQLite3
import SydoraIntegrations

/// Sydora: per-profile history, prompt egress and manual tab protection
/// (sydora/docs/IDENTITY-ISOLATION.md). Synthetic profiles and pages only;
/// no network: addresses are under example.* or never loaded.
/// `--selftest --profile-history-test` runs only these.
extension SelfTest {
    func profileHistoryFeatures(then done: @escaping () -> Void) {
        let folder = AppPaths.support.appendingPathComponent("profile-history", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        historyMigration(folder)
        historySingleProfileMigration(folder)
        historyUnreadableProfile(folder)
        historyScopesAndRestart(folder)
        promptsAreNotKept(folder)
        commandBarIsolation()
        commandBarLatency()
        manualTabProtection()
        typingSendsNothing(then: done)
    }

    /// Egress: a prompt typed (not confirmed) in the command bar goes
    /// nowhere while suggestions are off (their own default lives with
    /// sydora/docs/PRIVACY-CONSTITUTION.md). sydora/dev/egress-check.sh runs
    /// this with Chromium's net log and searches it for the marker.
    private func typingSendsNothing(then done: @escaping () -> Void) {
        let marker = "sydora-synthetic-egress-91c2"
        let savedSuggestions = library.settings.searchSuggestions, savedAsk = library.settings.askAI
        library.settings.searchSuggestions = false
        library.settings.askAI = .claude
        browser.commandBar.show(mode: .newTab)
        let model = browser.commandBar.model
        var typed = ""
        for word in ["please", "review", "the", "migration", "plan", marker, "for", "prod?"] {
            typed += (typed.isEmpty ? "" : " ") + word
            model.query = typed
        }
        expect(model.results.first?.id.hasPrefix("search:") == true && model.results.contains { $0.id.hasPrefix("ask:") },
               "egress: a typed prompt offers search first and the chat as its own row, and runs neither")
        Swift.print("[selftest] STEP egress typed")
        after(3) {
            model.reset(mode: .newTab)
            self.browser.commandBar.hide()
            self.library.settings.searchSuggestions = savedSuggestions
            self.library.settings.askAI = savedAsk
            Swift.print("[selftest] STEP egress done")
            done()
        }
    }

    // MARK: Fixtures

    private func sqlite(_ file: URL, _ sql: String) {
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { return expect(false, "fixture \(file.lastPathComponent) opens") }
        defer { sqlite3_close(db) }
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            expect(false, "fixture SQL: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// A Chromium profile folder with a History database holding |urls|.
    private func chromiumProfile(_ data: URL, _ name: String, _ urls: [String]) {
        let dir = data.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rows = urls.enumerated().map { "(\($0.offset + 1), '\($0.element)', 'T', 3, 0, 13300000000000000, 0)" }
        sqlite(dir.appendingPathComponent("History"), """
            CREATE TABLE urls(id INTEGER PRIMARY KEY, url LONGVARCHAR, title LONGVARCHAR, visit_count INTEGER DEFAULT 0 NOT NULL,
              typed_count INTEGER DEFAULT 0 NOT NULL, last_visit_time INTEGER NOT NULL, hidden INTEGER DEFAULT 0 NOT NULL);
            CREATE INDEX urls_url_index ON urls (url);
            \(rows.isEmpty ? "" : "INSERT INTO urls VALUES \(rows.joined(separator: ","));")
            """)
    }

    /// The index as versions before per-profile history wrote it: one table.
    private func legacyIndex(_ file: URL, _ urls: [String]) {
        let now = Date().timeIntervalSince1970
        let rows = urls.map { "('\($0)', 'Legacy', 5, \(now))" }
        sqlite(file, """
            CREATE TABLE visits (url TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', visit_count INTEGER NOT NULL DEFAULT 0,
              last_visit REAL NOT NULL);
            CREATE INDEX visits_last_visit ON visits(last_visit);
            INSERT INTO visits VALUES \(rows.joined(separator: ","));
            """)
    }

    private func urls(_ history: History, _ scope: History.Scope, _ query: String = "example") -> Set<String> {
        Set(history.search(query, in: scope, limit: 50).map(\.url))
    }

    // MARK: Migration

    private func historyMigration(_ folder: URL) {
        let base = folder.appendingPathComponent("multi", isDirectory: true)
        let data = base.appendingPathComponent("Chromium", isDirectory: true)
        let a = "https://a.example/only-a", b = "https://b.example/only-b"
        let shared = "https://shared.example/both", orphan = "https://orphan.example/nobody"
        chromiumProfile(data, "Default", [a, shared])
        chromiumProfile(data, "Profile 2", [b, shared])
        let file = base.appendingPathComponent("History.sqlite")
        legacyIndex(file, [a, b, shared, orphan])

        let history = History(url: file)
        expect(urls(history, .allProfiles).isEmpty,
               "identity: an old shared index is read by no profile before its pages are attributed")
        let report = history.attributeLegacyVisits(chromiumData: data)
        expect(report.unreadable.isEmpty && report.unattributed == 1,
               "identity: pages go to profiles whose own history has them; the rest stays apart (\(report))")
        expect(urls(history, .profile("Default")) == [a, shared] && urls(history, .profile("Profile 2")) == [b, shared],
               "identity: each profile sees its own pages and the ones both visited, never the other's")
        expect(!urls(history, .allProfiles).contains(orphan) && history.unattributedCount == 1,
               "identity: a page no profile can be shown to own is not shown to anyone")
        let again = history.attributeLegacyVisits(chromiumData: data)
        expect(again.attributed == 0 && urls(history, .profile("Default")) == [a, shared],
               "identity: attribution runs once and changes nothing the second time")
        expect(history.adoptUnattributed(into: "Profile 2") == 1 && urls(history, .profile("Profile 2")).contains(orphan)
               && !urls(history, .profile("Default")).contains(orphan) && history.unattributedCount == 0,
               "identity: the user can adopt the pages kept apart into one profile, and only that one")
    }

    private func historySingleProfileMigration(_ folder: URL) {
        let base = folder.appendingPathComponent("single", isDirectory: true)
        let data = base.appendingPathComponent("Chromium", isDirectory: true)
        chromiumProfile(data, "Default", [])
        let file = base.appendingPathComponent("History.sqlite")
        legacyIndex(file, ["https://one.example/1", "https://one.example/2"])
        let history = History(url: file)
        let report = history.attributeLegacyVisits(chromiumData: data)
        expect(report.attributed == 2 && report.unattributed == 0 && urls(history, .profile("Default")).count == 2,
               "identity: with a single profile every old page is certainly its own (\(report))")
    }

    private func historyUnreadableProfile(_ folder: URL) {
        let base = folder.appendingPathComponent("unreadable", isDirectory: true)
        let data = base.appendingPathComponent("Chromium", isDirectory: true)
        chromiumProfile(data, "Default", ["https://ok.example/a"])
        let broken = data.appendingPathComponent("Profile 3", isDirectory: true)
        try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try? Data("not a database".utf8).write(to: broken.appendingPathComponent("History"))
        let file = base.appendingPathComponent("History.sqlite")
        legacyIndex(file, ["https://ok.example/a", "https://unknown.example/b"])
        let history = History(url: file)
        let report = history.attributeLegacyVisits(chromiumData: data)
        expect(report.unreadable == ["Profile 3"] && urls(history, .profile("Default")) == ["https://ok.example/a"]
               && history.unattributedCount == 1,
               "identity: an unreadable profile keeps its possible pages apart and is tried again (\(report))")
        let retry = History(url: file).attributeLegacyVisits(chromiumData: data)
        expect(retry.unreadable == ["Profile 3"], "identity: the attribution is not marked done while a profile is unreadable")
    }

    // MARK: Scopes, private windows, restarts

    private func historyScopesAndRestart(_ folder: URL) {
        let file = folder.appendingPathComponent("scopes.sqlite")
        do {
            let history = History(url: file)
            // Interleaved writes from two profiles, as two windows make them.
            for index in 0..<500 {
                history.recordVisit(url: "https://work.example/\(index % 50)", title: "Work", profile: "Default")
                history.recordVisit(url: "https://home.example/\(index % 50)", title: "Home", profile: "Profile 2")
            }
            history.recordVisit(url: "https://private.example/x", title: "Private", profile: "")
            expect(history.search("private.example", in: .allProfiles).isEmpty && history.search("work", in: .profile("")).isEmpty
                   && history.recent(in: .profile("")).isEmpty && history.inlineCompletion(for: "wo", profile: "") == nil,
                   "identity: a private window records nothing and reads nothing")
            // The search cache never hands one profile another's rows.
            let work = history.search("example", in: .profile("Default"))
            let home = history.search("example", in: .profile("Profile 2"))
            expect(!work.isEmpty && !home.isEmpty && work.allSatisfy { $0.url.contains("work.") }
                   && home.allSatisfy { $0.url.contains("home.") },
                   "identity: the same query in two profiles gets each profile's pages, also from the cache")
            expect(history.inlineCompletion(for: "ho", profile: "Default") == nil
                   && history.inlineCompletion(for: "ho", profile: "Profile 2")?.text == "home.example",
                   "identity: the address completion comes from the current profile only")
            history.recordVisit(url: "https://both.example/", title: "Both", profile: "Default")
            history.recordVisit(url: "https://both.example/", title: "Both", profile: "Profile 2")
            expect(history.search("both.example", in: .allProfiles).count == 1,
                   "identity: across profiles (chosen by the user) a page both visited comes once")
        }
        // A restart: a new connection to the same file keeps the separation.
        let reopened = History(url: file)
        expect(reopened.entry(for: "https://work.example/1", profile: "Default")?.visitCount == 10
               && reopened.entry(for: "https://work.example/1", profile: "Profile 2") == nil,
               "identity: after a restart each profile still has exactly its own pages")
    }

    // MARK: Egress: prompts are not kept

    private func promptsAreNotKept(_ folder: URL) {
        let marker = "sydora-synthetic-prompt-7f3a"
        let file = folder.appendingPathComponent("prompts.sqlite")
        do {
            let history = History(url: file)
            history.recordVisit(url: "https://claude.ai/new?q=\(marker)", title: nil, profile: "Default")
            history.recordVisit(url: "https://chatgpt.com/?q=\(marker)", title: nil, profile: "Default")
            history.updateTitle(url: "https://claude.ai/new?q=\(marker)", title: "New chat", profile: "Default")
            expect(history.entry(for: "https://claude.ai/new", profile: "Default")?.title == "New chat"
                   && history.search(marker, in: .allProfiles).isEmpty,
                   "egress: a chat question in the address is not kept in the history index")
        }
        let bytes = [file, file.appendingPathExtension("wal"), URL(fileURLWithPath: file.path + "-wal")]
            .compactMap { try? Data(contentsOf: $0) }.reduce(Data(), +)
        expect(!bytes.isEmpty && bytes.range(of: Data(marker.utf8)) == nil,
               "egress: the question appears nowhere in the index's files")

        // A today tab, the archive and a sleeping tab keep the chat without it.
        let item = Item(kind: .tab, title: "Chat", url: "https://claude.ai/new?q=\(marker)")
        browser.state.space.today.insert(item)
        expect(item.data.url == "https://claude.ai/new", "egress: a saved tab keeps the chat's address without the question")
        browser.sleep(item)
        expect(item.currentURL == "https://claude.ai/new" && item.session == nil,
               "egress: a tab that sleeps wakes up at the chat without sending the question again")
        item.liveURL = "https://claude.ai/new?q=\(marker)"
        library.archive(item)
        expect(library.archive.first?.url == "https://claude.ai/new" && library.archive.first?.sessionID == nil,
               "egress: a closed tab is kept without the question and without its page history")
        if let archived = library.archive.first { library.deleteArchived(archived) }
        item.detach()
    }

    // MARK: Command bar

    private func commandBarIsolation() {
        guard let work = library.spaces.first(where: { $0.profileID == "Default" }),
              let home = library.spaces.first(where: { $0.profileID == "Profile 2" }) else {
            return expect(false, "identity: two spaces with different profiles (populate)")
        }
        let saved = library.settings.historyAcrossProfiles
        library.settings.historyAcrossProfiles = false
        browser.history.recordVisit(url: "https://home-only.example/secret-b", title: "Home secret", profile: home.profileID)
        browser.switchSpace(to: work)
        browser.commandBar.show(mode: .newTab)
        let model = browser.commandBar.model
        model.query = "home-only"
        expect(!model.results.contains { $0.id.hasPrefix("history:") } && model.completion == nil,
               "identity: another profile's pages are neither results nor completions")
        model.query = "privat"
        expect(!model.results.contains { $0.id.hasPrefix("tab:") && $0.subtitle?.contains(home.name) == true },
               "identity: another profile's tabs are not offered")
        library.settings.historyAcrossProfiles = true
        model.query = "home-only"
        let row = model.results.first { $0.id == "history:https://home-only.example/secret-b" }
        expect(row?.subtitle?.contains(home.name) == true,
               "identity: across profiles (the user's choice) a page shows which profile's space it opens in")
        library.settings.historyAcrossProfiles = saved
        model.reset(mode: .newTab)
        browser.commandBar.hide()
        expect(Settings().historyAcrossProfiles == false, "identity: searching across profiles is off by default")
    }

    /// p50/p95/p99 of a command bar keystroke over a large history (local
    /// work only: the suggestions request is asynchronous and off).
    private func commandBarLatency() {
        let profile = browser.state.space.profileID
        let other = library.spaces.first { $0.profileID != profile }?.profileID ?? "Profile 2"
        let now = Date()
        for target in [profile, other] {
            let visits = (0..<20_000).map {
                ImportedVisit(url: "https://site\($0 % 400).example/path/\($0)?ref=\(target.hashValue & 0xffff)",
                              title: "Page \($0) of site \($0 % 400)", visitCount: 1 + $0 % 7,
                              lastVisit: now.addingTimeInterval(-Double($0) * 60))
            }
            browser.history.importVisits(visits, profile: target)
        }
        let saved = library.settings.searchSuggestions
        library.settings.searchSuggestions = false
        browser.commandBar.show(mode: .newTab)
        let model = browser.commandBar.model
        let words = ["s", "si", "sit", "site", "site1", "site12", "page", "page 1", "path", "exa", "example/p", "nothing-here"]
        var samples: [Double] = []
        for round in 0..<20 {
            for word in words {
                let started = DispatchTime.now().uptimeNanoseconds
                model.query = word + (round.isMultiple(of: 2) ? "" : " ")
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            }
        }
        model.reset(mode: .newTab)
        browser.commandBar.hide()
        library.settings.searchSuggestions = saved
        samples.sort()
        func percentile(_ p: Double) -> Double { samples[min(samples.count - 1, Int(Double(samples.count) * p))] }
        let line = String(format: "p50=%.1f p95=%.1f p99=%.1f n=%d rows=40000", percentile(0.5), percentile(0.95), percentile(0.99), samples.count)
        Swift.print("[selftest] METRIC command_bar_keystroke_ms \(line)")
        expect(percentile(0.95) <= 50, "performance: a command bar keystroke stays within 50 ms at p95 over 2×20 000 pages (\(line))")
    }

    // MARK: Manual protection (RF-003)

    private func manualTabProtection() {
        let tabs = (0..<(BrowserWindowController.keepAwakeLimit + 1)).map { _ in
            Item(kind: .tab, title: "Work", url: "about:blank")
        }
        for tab in tabs { browser.state.space.today.insert(tab) }
        let first = tabs[0]
        expect(!browser.keepsAwake(first), "protection: a plain tab is not kept awake")
        browser.toggleKeepAwake(first)
        expect(first.keptAwakeByUser && browser.keepsAwake(first),
               "protection: the user keeps a tab awake; every sleep path asks keepsAwake")
        for tab in tabs.dropFirst() { browser.toggleKeepAwake(tab) }
        expect(tabs.filter(\.keptAwakeByUser).count == BrowserWindowController.keepAwakeLimit && !tabs.last!.keptAwakeByUser,
               "protection: at most \(BrowserWindowController.keepAwakeLimit) tabs at once; the next one is refused with guidance")
        browser.toggleKeepAwake(first)
        expect(!first.keptAwakeByUser && !browser.keepsAwake(first), "protection: the user takes it back")
        expect(first.data.url == "about:blank" && !String(describing: first.data).contains("keptAwake"),
               "protection: it is not saved; it ends with the session")
        for tab in tabs {
            tab.keptAwakeByUser = false
            tab.detach()
        }
    }
}
