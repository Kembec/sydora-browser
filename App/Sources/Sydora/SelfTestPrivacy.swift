import AppKit
import SydoraIntegrations
import SydoraCore

/// `--selftest --privacy-test`: the runtime half of the privacy regression
/// gate (sydora/docs/PRIVACY-CONSTITUTION.md, RF-007). It drives the
/// scenarios whose network traffic `sydora/dev/privacy-gate.sh` records
/// (Chromium's net log, `--netlog <file>`) and checks against a local
/// server (`--privacy-server <port>`, sydora/tools/privacy_server.py):
///
///   startup and idle, typing in the command bar (an unconfirmed query),
///   switching spaces, the profile card over a space's name.
///
/// The library uses only local addresses, so every request the log shows
/// beyond the local server is one the browser made by itself. Nothing here
/// signs in anywhere or touches a real account.
extension SelfTest {
    /// Typed into the command bar and never confirmed: it must not appear
    /// in any request (the gate searches the net log for it).
    static let privacySentinel = "sydora-sentinel-q7f3a"

    var privacyServer: String? {
        guard let index = CommandLine.arguments.firstIndex(of: "--privacy-server"),
              index + 1 < CommandLine.arguments.count, let port = Int(CommandLine.arguments[index + 1]) else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    func privacy(then done: @escaping () -> Void) {
        let base = privacyServer
        func page(_ path: String) -> String { base.map { $0 + path } ?? "about:blank" }
        let data = LibraryData(
            profiles: [
                ProfileData(id: "Default", name: "Org A", favorites: []),
                ProfileData(id: "Profile 2", name: "Org B", favorites: []),
            ],
            spaces: [
                SpaceData(id: UUID(), name: "Org A", icon: "briefcase.fill", colorHex: "#9A95B5", profileID: "Default",
                          pinned: [], today: [ItemData(id: UUID(), kind: .tab, title: "A", url: page("/page/a"))]),
                SpaceData(id: UUID(), name: "Org B", icon: "house.fill", colorHex: "#E5A33B", profileID: "Profile 2",
                          pinned: [], today: [ItemData(id: UUID(), kind: .tab, title: "B", url: page("/page/b"))]),
            ])
        library.replace(with: data)
        browser.libraryWasReplaced()
        Swift.print("[privacy] PHASE startup")
        // Startup and idle: whatever the browser sends by itself.
        after(Self.privacyIdleSeconds) {
            Swift.print("[privacy] PHASE commandbar")
            self.privacyTypeUnconfirmed {
                Swift.print("[privacy] PHASE spaces")
                self.privacySwitchSpaces {
                    Swift.print("[privacy] PHASE checks")
                    self.privacyChecks {
                        Swift.print("[privacy] PHASE end")
                        // Let the last requests reach the log.
                        after(2) { done() }
                    }
                }
            }
        }
    }

    static var privacyIdleSeconds: Double {
        CommandLine.arguments.first { $0.hasPrefix("--privacy-idle=") }
            .flatMap { Double($0.dropFirst("--privacy-idle=".count)) } ?? 20
    }

    /// Types the sentinel one character at a time, as a person would, waits
    /// long enough for any suggestion request, and closes without confirming.
    private func privacyTypeUnconfirmed(then next: @escaping () -> Void) {
        let bar = browser.commandBar
        bar.show(mode: .newTab)
        let text = Self.privacySentinel
        func type(_ count: Int) {
            guard count <= text.count else {
                after(3) {
                    bar.hide()
                    next()
                }
                return
            }
            bar.model.query = String(text.prefix(count))
            after(0.15) { type(count + 1) }
        }
        type(1)
    }

    private func privacySwitchSpaces(then next: @escaping () -> Void) {
        guard library.spaces.count >= 2 else { return next() }
        let first = library.spaces[0], second = library.spaces[1]
        browser.switchSpace(to: second)
        after(2) {
            self.browser.switchSpace(to: first)
            after(2) { next() }
        }
    }
}

extension SelfTest {
    /// In-process checks of the privacy invariants that a net log alone
    /// cannot show: which identity a request carried, and the defaults.
    func privacyChecks(then next: @escaping () -> Void) {
        privacyDefaultsCheck()
        privacyDataFolderCheck()
        let accounts = GoogleAccounts.shared
        expect(accounts.requests == 0 && library.profiles.allSatisfy { accounts.state(for: $0.id) == nil },
               "PRIV-ID-1 startup, idle, typing and space switches asked Google about no account")
        guard let base = privacyServer else {
            expect(false, "PRIV-NET-1 needs the local server (--privacy-server, sydora/dev/privacy-gate.sh)")
            return next()
        }
        Task { @MainActor in
            await self.privacyIdentityChecks(base: base)
            next()
        }
    }

    /// PRIV-GATE-1: a self-test data folder from the environment is never
    /// the everyday folder, inside it, above it, or someone else's folder.
    private func privacyDataFolderCheck() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let home = FileManager.default.homeDirectoryForCurrentUser
        let refused = [support.appendingPathComponent(Brand.name),
                       support.appendingPathComponent(Brand.name.lowercased()),
                       support.appendingPathComponent(Brand.name + "/Chromium"),
                       support, home, URL(fileURLWithPath: "/"),
                       support.appendingPathComponent("../Application Support/" + Brand.name)]
        expect(refused.allSatisfy { AppPaths.selfTestFolder($0, outside: support) == nil },
               "PRIV-GATE-1 SYDORA_SELFTEST_DATA refuses the everyday folder, its parents and its content")
        let fresh = FileManager.default.temporaryDirectory.appendingPathComponent("sydora-gate-\(UUID().uuidString)")
        expect(AppPaths.selfTestFolder(fresh, outside: support) == fresh,
               "PRIV-GATE-1 SYDORA_SELFTEST_DATA accepts a new folder of its own")
    }

    /// PRIV-SEARCH-1: remote suggestions off and no imposed engine for a new
    /// library; a library from before is moved to the same, once.
    private func privacyDefaultsCheck() {
        let fresh = Settings()
        expect(!fresh.searchSuggestions && fresh.searchEngine != .google,
               "PRIV-SEARCH-1 a new library sends nothing typed before a search and imposes no Google search")
        func decoded(_ json: String) -> Settings? {
            try? JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        }
        let old = decoded(#"{"searchEngine":"google","searchSuggestions":true}"#)
        let chosen = decoded(#"{"searchEngine":"google","searchSuggestions":true,"privacyDefaults":1}"#)
        expect(old?.searchSuggestions == false && old?.searchEngine == .google && old?.privacyDefaults == 1,
               "PRIV-SEARCH-1 a library from before: suggestions off once (never chosen), its engine kept")
        expect(chosen?.searchSuggestions == true,
               "PRIV-SEARCH-1 suggestions the user turned on after that stay on")
    }

    /// PRIV-NET-1 / PRIV-ID-2 against the local server: a public fetch
    /// carries no profile's cookies; a profile's cookie never reaches
    /// another profile.
    private func privacyIdentityChecks(base: String) async {
        func url(_ path: String) -> URL { URL(string: base + path)! }
        func names(_ answer: (Data?, Int)) -> [String]? {
            guard answer.1 == 200, let data = answer.0,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return json["cookies"] as? [String]
        }
        let orgA = library.profile(id: "Default").chromium
        let orgB = library.profile(id: "Profile 2").chromium
        _ = await ChromiumFetch.authenticated(url("/set/orga"), as: orgA)
        _ = await ChromiumFetch.authenticated(url("/set/orgb"), as: orgB)
        let seenByA = names(await ChromiumFetch.authenticated(url("/probe/as-a"), as: orgA))
        let seenByB = names(await ChromiumFetch.authenticated(url("/probe/as-b"), as: orgB))
        // Resource cost of the anonymous identity (sydora/docs/PERFORMANCE.md):
        // the first public fetch creates it on engines without fetchPublicURL.
        let before = SelfTest.footprintMB()
        let started = Date()
        let seenPublic = names(await ChromiumFetch.publicResource(url("/probe/public")))
        let firstPublic = Date().timeIntervalSince(started) * 1000
        try? await Task.sleep(for: .seconds(2))
        Swift.print(String(format: "[privacy] measure first-public-fetch footprint %+.1f MB (%.1f -> %.1f), %.0f ms",
                           SelfTest.footprintMB() - before, before, SelfTest.footprintMB(), firstPublic))
        let ownNames = ["Org A", "Org B"] + (0..<200).map { "Item \($0)" }
        let typed = "how to rotate a swift array"
        let clock = Date()
        for end in 1...typed.count * 100 {
            _ = QueryEgress.mayLeave(String(typed.prefix(end % typed.count + 1)), localNames: ownNames)
        }
        Swift.print(String(format: "[privacy] measure QueryEgress %.1f us per keystroke (202 local names)",
                           Date().timeIntervalSince(clock) * 1_000_000 / Double(typed.count * 100)))
        Swift.print("[privacy] cookies A=\(seenByA ?? ["-"]) B=\(seenByB ?? ["-"]) public=\(seenPublic ?? ["-"])")
        expect(seenByA?.contains("sydora_gate_orga") == true && seenByB?.contains("sydora_gate_orgb") == true,
               "PRIV-ID-2 control: an integration's request carries its own profile's cookie")
        expect(seenByA?.contains("sydora_gate_orgb") == false && seenByB?.contains("sydora_gate_orga") == false,
               "PRIV-ID-2 one profile's cookie never reaches another profile")
        expect(seenPublic == [],
               "PRIV-NET-1 a public fetch (icons, covers, suggestions) carries no profile's cookies")
        let refused = await ChromiumFetch.publicResource(URL(string: "http://example.com/")!)
        expect(refused.0 == nil && refused.1 == 0, "PRIV-NET-1 a public fetch is https only")
        await siteCookieChecks(orgA: orgA, orgB: orgB, url: url, names: names)
    }

    /// An integration's request belongs to the site it asks (GitHub's login
    /// cookie is SameSite=Lax: without it a Live Folder looks signed out),
    /// and still never carries another profile's cookie.
    private func siteCookieChecks(orgA: OACProfile, orgB: OACProfile, url: (String) -> URL,
                                  names: ((Data?, Int)) -> [String]?) async {
        guard orgA.responds(to: ChromiumFetch.siteFetch) else {
            Swift.print("[privacy] site fetch: not in this engine, SameSite=Lax check skipped")
            return
        }
        _ = await ChromiumFetch.authenticated(url("/set-lax/orga"), as: orgA)
        let laxA = names(await ChromiumFetch.authenticated(url("/probe/lax-a"), as: orgA))
        let laxB = names(await ChromiumFetch.authenticated(url("/probe/lax-b"), as: orgB))
        Swift.print("[privacy] SameSite=Lax cookies A=\(laxA ?? ["-"]) B=\(laxB ?? ["-"])")
        expect(laxA?.contains("sydora_lax_orga") == true,
               "PRIV-ID-2 an integration's request carries its site's SameSite=Lax login cookie")
        expect(laxB?.contains("sydora_lax_orga") == false,
               "PRIV-ID-2 a SameSite=Lax cookie never reaches another profile")
    }
}
