import AppKit
import OpenArchCore

/// Sydora (RF-003): tab identity and contextual isolation. Tabs Chromium or
/// an extension opens by themselves keep their profile and space; the launch
/// never adds copies of a restored session; opening the same address twice
/// later is still possible. Deterministic and focus-free: made-up spaces and
/// addresses (pages may load, no check depends on them), no window focus.
/// `--selftest --identity-test` runs only these.
extension SelfTest {
    func identityFeatures(then done: @escaping () -> Void) {
        identityLibrary()
        identityPolicy()
        identityThroughApp()
        identityEngineBridge()
        done()
    }

    /// Two profiles, three spaces: "Work" and "Docs" share Default,
    /// "Home" uses Profile 2. The same address is open in Work and Home.
    private func identityLibrary() {
        func tab(_ url: String) -> ItemData { ItemData(id: UUID(), kind: .tab, title: url, url: url) }
        library.replace(with: LibraryData(
            profiles: [
                ProfileData(id: "Default", name: "Work", favorites: [tab("https://example.com/fav")]),
                ProfileData(id: "Profile 2", name: "Home", favorites: []),
                ProfileData(id: "Profile 3", name: "Unused", favorites: []),
            ],
            spaces: [
                SpaceData(id: UUID(), name: "Work", icon: "briefcase.fill", colorHex: "#9A95B5", profileID: "Default",
                          pinned: [tab("https://example.com/pinned")], today: [tab("https://example.com/same")]),
                SpaceData(id: UUID(), name: "Home", icon: "house.fill", colorHex: "#E5A33B", profileID: "Profile 2",
                          pinned: [], today: [tab("https://example.com/same"), tab("https://example.com/home-only")]),
                SpaceData(id: UUID(), name: "Docs", icon: "book.fill", colorHex: "#5B8DEF", profileID: "Default",
                          pinned: [], today: []),
            ]))
        browser.libraryWasReplaced()
        if let work = library.spaces.first { browser.switchSpace(to: work, restoring: false) }
    }

    private var identitySpaces: (work: Space, home: Space, docs: Space)? {
        let spaces = library.spaces
        guard spaces.count == 3 else { return nil }
        return (spaces[0], spaces[1], spaces[2])
    }

    /// ExternalOpenPolicy, rule by rule.
    private func identityPolicy() {
        guard case let (work, home, docs)? = identitySpaces else { return expect(false, "identity: the test library") }
        let same = "https://example.com/same"
        func decide(_ source: ExternalOpenRequest.Source, _ url: String = same, current: Space? = nil,
                    restoring: Bool) -> ExternalOpenPolicy.Decision {
            ExternalOpenPolicy.decide(ExternalOpenRequest(url: url, source: source), library: library,
                                      current: current ?? work, restoring: restoring)
        }
        func selected(_ decision: ExternalOpenPolicy.Decision) -> Item? {
            if case .select(let item) = decision { return item }
            return nil
        }
        func opened(_ decision: ExternalOpenPolicy.Decision) -> Space? {
            if case .open(let space) = decision { return space }
            return nil
        }

        // Two profiles keep exactly the same address open, each its own.
        let workTab = selected(decide(.profile("Default"), restoring: true))
        let homeTab = selected(decide(.profile("Profile 2"), restoring: true))
        expect(workTab != nil && workTab?.container === work.today,
               "identity: a restored tab of Default reuses Default's open tab, not another profile's")
        expect(homeTab != nil && homeTab?.container === home.today,
               "identity: a restored tab of Profile 2 reuses Profile 2's open tab, though Default shows the same address")
        expect(workTab !== homeTab, "identity: the same address in two profiles is two tabs")

        // Restarting adds no copies: during the launch an open address is selected.
        expect(selected(decide(.unknown, restoring: true)) === work.today.allTabs.first,
               "identity: with no context, a restored tab reuses the current space's tab (no copies at launch)")
        expect(selected(decide(.profile("Default"), "https://example.com/pinned", restoring: true))?.container === work.pinned,
               "identity: a restored tab can reuse a pinned tab of its space")
        expect(selected(decide(.profile("Default"), "https://example.com/fav", restoring: true)) != nil,
               "identity: a restored tab can reuse a favorite of its own profile")
        expect(selected(decide(.profile("Profile 2"), "https://example.com/fav", restoring: true)) == nil,
               "identity: another profile's favorite is never reused")

        // Never another context: an address open only in Home is not selected
        // from Work, nor copied into Work with Work's profile, at launch.
        if case .refuse(.restoredElsewhere) = decide(.unknown, "https://example.com/home-only", restoring: true) {
            expect(true, "identity: at launch, with no context, an address open in another profile's space is neither selected nor copied")
        } else {
            expect(false, "identity: at launch, with no context, an address open in another profile's space is neither selected nor copied")
        }
        expect(opened(decide(.unknown, "https://example.com/home-only", restoring: false)) === work,
               "identity: after the launch, with no context, an address open elsewhere opens here (the user asked for it)")
        expect(opened(decide(.profile("Profile 2"), "https://example.com/brand-new", restoring: true)) === home,
               "identity: at launch, a new address with a known profile still opens in that profile's space")

        // Legitimate duplicates after the launch.
        expect(opened(decide(.profile("Default"), restoring: false)) === work,
               "identity: after the launch, opening an open address again adds a tab")
        expect(opened(decide(.unknown, restoring: false)) === work,
               "identity: after the launch, with no context, a duplicate is a new tab in the current space")

        // The profile decides the space.
        expect(opened(decide(.profile("Profile 2"), "https://example.com/new", restoring: false)) === home,
               "identity: an extension of Profile 2 opens in a space of Profile 2, not the current one")
        expect(opened(decide(.profile("Default"), "https://example.com/new", current: docs, restoring: false)) === docs,
               "identity: of two spaces with the profile, the current one is used")
        expect(opened(decide(.profile("Default"), "https://example.com/new", current: home, restoring: false)) === work,
               "identity: from another profile's space, the first space of the tab's profile is used")

        // When the context can't be honoured: refuse, never guess.
        if case .refuse(.noSpaceForProfile("Profile 3")) = decide(.profile("Profile 3"), restoring: false) {
            expect(true, "identity: a profile no space uses is refused, not opened with another profile")
        } else {
            expect(false, "identity: a profile no space uses is refused, not opened with another profile")
        }
        if case .refuse(.privateSource) = decide(.privateProfile, restoring: true) {
            expect(true, "identity: a private profile's tab never enters the library")
        } else {
            expect(false, "identity: a private profile's tab never enters the library")
        }

        // The launch window.
        let now = Date()
        expect(ExternalOpenPolicy.isRestoring(restoredAt: nil, now: now),
               "identity: before the session is restored, external tabs may be restored ones")
        expect(ExternalOpenPolicy.isRestoring(restoredAt: now.addingTimeInterval(-5), now: now),
               "identity: just after the restore, still the launch")
        expect(!ExternalOpenPolicy.isRestoring(restoredAt: now.addingTimeInterval(-ExternalOpenPolicy.restoreGrace - 1), now: now),
               "identity: after the grace, external tabs are new ones")
    }

    /// Through AppDelegate.openExternalTab: what the engine's handler calls.
    private func identityThroughApp() {
        guard let app = NSApp.delegate as? AppDelegate, case let (work, home, _)? = identitySpaces else {
            return expect(false, "identity: the app delegate")
        }
        let same = "https://example.com/same"
        let count = { (space: Space) in space.today.allTabs.filter { $0.currentURL == same }.count }
        let before = (count(work), count(home))

        // A restored session twice: no copies.
        app.openExternalTab(ExternalOpenRequest(url: same, source: .profile("Default")), restoring: true)
        app.openExternalTab(ExternalOpenRequest(url: same, source: .profile("Default")), restoring: true)
        expect(count(work) == before.0 && count(home) == before.1,
               "identity: a restored session opened twice adds no copies in either profile")

        // A legitimate duplicate later: one more tab, in its own space.
        app.openExternalTab(ExternalOpenRequest(url: same, source: .profile("Default")), restoring: false)
        expect(count(work) == before.0 + 1 && count(home) == before.1,
               "identity: opening an open address again later adds exactly one tab, in its profile's space")

        // An extension of the other profile: its space, in the background.
        let shown = browser.state.space
        let address = "https://example.com/from-extension"
        app.openExternalTab(ExternalOpenRequest(url: address, source: .profile("Profile 2")), restoring: false)
        let added = home.today.allTabs.first { $0.currentURL == address }
        expect(added != nil && work.today.allTabs.allSatisfy { $0.currentURL != address },
               "identity: an extension's tab of Profile 2 goes to Profile 2's space only")
        expect(added.map { library.profile(for: $0, in: shown).id } == "Profile 2",
               "identity: that tab is shown with Profile 2 (its cookies and accounts), not Default")
        expect(browser.state.space === shown, "identity: the user stays in the space they were in")

        // Private and unknown profiles change nothing.
        let total = library.allContainers.flatMap(\.allTabs).count
        app.openExternalTab(ExternalOpenRequest(url: "https://example.com/private", source: .privateProfile), restoring: false)
        app.openExternalTab(ExternalOpenRequest(url: "https://example.com/orphan", source: .profile("Profile 3")), restoring: false)
        expect(library.allContainers.flatMap(\.allTabs).count == total,
               "identity: tabs of a private profile or of a profile with no space are not added to the library")
    }

    /// Which bridge the engine binary in use really has (not the source).
    private func identityEngineBridge() {
        let context = AppDelegate.engineHasExternalTabContext
        Swift.print("[selftest] info engine external-tab context bridge: \(context ? "present" : "absent (address only)")")
        expect(OACPane.externalTabHandler != nil, "identity: the address-only handler is set (works with every engine)")
        if context {
            expect(OACPane.externalTabContextHandler != nil, "identity: with a context-aware engine, the context handler is set")
        }
    }
}
