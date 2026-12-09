import AppKit
import OpenArchCore
import SydoraRuntime

// Sydora: `--governor-test`, the resource governor in the real browser
// (ResourceGovernor.swift): leases, unsaved work, freezing with Chromium's
// page lifecycle, races between hibernation, selection and agents, profile
// isolation under fast space switches, the load queue and the pictures'
// byte budget. Pages are data: URLs, so nothing depends on the network.
extension SelfTest {
    private static func page(_ body: String, title: String) -> String {
        let html = "<!doctype html><title>\(title)</title>\(body)"
        return "data:text/html," + (html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    private func evaluate(_ expression: String, in tab: Item, timeout: Double = 2, then done: @escaping (Any?) -> Void) {
        guard let pane = tab.pane else { return done(nil) }
        ResourceGovernor.call(pane, "Runtime.evaluate", ["expression": expression, "returnByValue": true], timeout: timeout) { result in
            done((result?["result"] as? [String: Any])?["value"])
        }
    }

    /// Opens |count| background tabs on |url(i)| and waits until they loaded.
    private func openLoaded(_ urls: [String], then done: @escaping ([Item]) -> Void) {
        let tabs = urls.map { browser.openInNewTab($0, select: false) }
        tabs.forEach { browser.startBackgroundLoad($0) }
        eventually({ tabs.allSatisfy { $0.pane?.isLoaded == true && !$0.isLoading } }, timeout: 8) { _ in
            after(0.5) { done(tabs) }
        }
    }

    private func makeOld(_ tabs: [Item]) {
        for tab in tabs {
            tab.lastActiveAt = Date().addingTimeInterval(-3 * 3600)
            tab.loadedAt = tab.lastActiveAt
        }
    }

    func governorFeatures(then done: @escaping () -> Void) {
        let governor = ResourceGovernor.shared
        guard governor.isEnabled else {
            expect(false, "the resource governor is on by default")
            return done()
        }
        governor.interval = 3600
        let previous = governor.configOverride
        var ageOnly = GovernorConfig(hibernateAfter: 60, freezeAfter: nil)
        ageOnly.wakeCooldown = 0
        governor.configOverride = ageOnly

        let (total, own, _) = ResourceGovernor.footprint()
        expect((total ?? 0) > own && own > 0,
               "the governor measures the app and its helper processes (\((total ?? 0) >> 20) MB, own \(own >> 20) MB)")

        let plain = Self.page("<h1>plain</h1><input id=f value=''>", title: "Plain")
        openLoaded([plain, plain, plain, plain, plain]) { tabs in
            let (leased, unsaved, probedThenShown, probedThenHeld, idle) = (tabs[0], tabs[1], tabs[2], tabs[3], tabs[4])
            self.evaluate("document.getElementById('f').value = 'a draft'; 'ok'", in: unsaved) { _ in
                self.makeOld(tabs)
                governor.hold(leased, owner: "selftest", reason: .test, for: 60)
                governor.roundNow()
                // While its probe is under way: shown, or held by an agent.
                self.browser.select(probedThenShown, focus: false)
                governor.hold(probedThenHeld, owner: "agent:selftest", reason: .agent, for: 60)
                after(2.5) {
                    self.expect(idle.isAsleep && idle.pane == nil, "an idle tab past the sleep setting hibernates")
                    self.expect(!leased.isAsleep && leased.pane != nil, "a tab under a lease stays (\(leased.isAsleep))")
                    self.expect(!unsaved.isAsleep && unsaved.pane != nil, "a tab with typed, unsaved text stays")
                    self.expect(!probedThenShown.isAsleep && probedThenShown.pane?.isVisible == true,
                                "a tab shown while its hibernation was checked stays awake and shown")
                    self.expect(!probedThenHeld.isAsleep, "a tab an agent took while its hibernation was checked stays")
                    let reasons = governor.events.suffix(20).map(\.description).joined(separator: "; ")
                    self.expect(reasons.contains("unsaved-input") && reasons.contains("hibernated (idle-timeout)"),
                                "each decision is logged with its reason (\(reasons))")
                    governor.releaseAll(owner: "selftest")
                    self.makeOld([leased])
                    governor.roundNow()
                    after(2.5) {
                        self.expect(leased.isAsleep, "once the lease is released the idle tab hibernates")
                        self.select(back: idle) {
                            self.expect(!idle.isAsleep && idle.pane?.url.hasPrefix("data:") == true,
                                        "a hibernated tab comes back on its page")
                            tabs.forEach { self.browser.close($0) }
                            self.freezing {
                                self.raceAndIsolation {
                                    self.loadQueueAndPictures { self.lowPowerNarrowsLoads { self.agentOverMCP {
                                        governor.configOverride = previous
                                        governor.releaseAll(owner: "agent:selftest")
                                        governor.interval = 30
                                        self.pressureReachesEveryone()
                                        done()
                                    } } }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func select(back tab: Item, then done: @escaping () -> Void) {
        browser.select(tab, focus: false)
        eventually({ tab.pane?.isLoaded == true && !tab.isLoading }, timeout: 8) { _ in after(0.3) { done() } }
    }

    /// Freezing is Chromium's page lifecycle state: the page gets "freeze",
    /// runs no script while frozen, and has its state when it resumes.
    private func freezing(then done: @escaping () -> Void) {
        let governor = ResourceGovernor.shared
        governor.configOverride = GovernorConfig(hibernateAfter: nil, freezeAfter: 1)
        let script = "<script>window.froze = 0; window.resumed = 0; window.ticks = 0; setInterval(() => ticks++, 100);"
            + "document.addEventListener('freeze', () => froze++); document.addEventListener('resume', () => resumed++);</script>"
        let shown = browser.state.activeItem
        openLoaded([Self.page("<input id=f value=''>" + script, title: "Freeze")]) { tabs in
            let tab = tabs[0]
            self.evaluate("document.getElementById('f').value = 'kept'; 'ok'", in: tab) { _ in
                self.makeOld([tab])
                governor.roundNow()
                after(0.5) {
                    self.expect(governor.isFrozen(tab) && tab.pane != nil, "an idle background page is frozen, not closed")
                    // Its 100 ms timer stands still while frozen: read the
                    // count (DevTools may answer even while frozen, or only
                    // after it resumes), wait 2 s, thaw, read it again.
                    self.evaluate("ticks", in: tab, timeout: 1) { before in
                        after(2) {
                            self.browser.select(tab, focus: false)
                            self.expect(!governor.isFrozen(tab), "showing a frozen page thaws it first")
                            self.evaluate("[froze, resumed, document.getElementById('f').value, ticks].join()", in: tab) { value in
                                let parts = (value as? String)?.split(separator: ",").map(String.init) ?? []
                                let ticksBefore = (before as? Int) ?? (before as? Double).map(Int.init)
                                let ticksAfter = parts.count == 4 ? Int(parts[3]) : nil
                                let advanced = ticksBefore.flatMap { b in ticksAfter.map { $0 - b } }
                                self.expect(advanced == nil || advanced! < 8,
                                            "a frozen page runs no timers (\(advanced.map(String.init) ?? "no answer while frozen") ticks in 2 s, 20 if running)")
                                self.expect(parts.prefix(3) == ["1", "1", "kept"],
                                            "it was frozen and resumed with its state (\(String(describing: value)))")
                                // A lease thaws a frozen page (an agent wants it).
                                if let shown { self.browser.select(shown, focus: false) }
                                self.makeOld([tab])
                                governor.roundNow()
                                after(1.5) {
                                    let wasFrozen = governor.isFrozen(tab)
                                    governor.hold(tab, owner: "agent:selftest", reason: .agent, for: 30)
                                    self.expect(wasFrozen && !governor.isFrozen(tab), "an agent's lease thaws a frozen page")
                                    self.evaluate("document.getElementById('f').value", in: tab) { value in
                                        self.expect((value as? String) == "kept", "and the agent reads it as it was")
                                        governor.releaseAll(owner: "agent:selftest")
                                        self.browser.close(tab)
                                        done()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Fast space switches (with a folder loading in the background) end on
    /// the last space, and every page belongs to its own space's profile.
    private func raceAndIsolation(then done: @escaping () -> Void) {
        guard library.spaces.count >= 2 else { return done() }
        let work = library.spaces[0], home = library.spaces[1]
        let folderTabs = (0..<6).map { ItemData(id: UUID(), kind: .tab, title: "F\($0)", url: Self.page("<p>\($0)</p>", title: "F\($0)")) }
        let folderData = ItemData(id: UUID(), kind: .folder, title: "Race", children: folderTabs)
        let folder = Item(data: folderData)
        work.today.insert(folder, at: 0)
        browser.switchSpace(to: work)
        browser.loadInBackground(folder)
        for index in 0..<21 { browser.switchSpace(to: index.isMultiple(of: 2) ? home : work) }
        after(4) {
            self.expect(self.browser.state.space === home, "after fast switches the last space is shown")
            let shownOK = self.browser.visibleTabs.allSatisfy { self.library.space(containing: $0) === home || $0.role == .favorites }
            self.expect(shownOK, "no page of the other space is left on screen")
            let tabs = self.library.spaces.flatMap(\.today.allTabs) + self.library.spaces.flatMap(\.pinned.allTabs)
            let mismatched = tabs.filter { tab in
                guard let pane = tab.pane, let space = self.library.space(containing: tab) else { return false }
                return pane.profile.cachePath != self.library.profile(id: space.profileID).chromium.cachePath
            }
            self.expect(mismatched.isEmpty, "every page runs in its own space's profile (\(mismatched.map(\.displayTitle)))")
            let loaded = folder.children.filter { $0.pane != nil }.count
            self.expect(loaded == folder.children.count, "the folder loaded completely while the spaces changed (\(loaded)/6)")
            folder.children.forEach { self.browser.close($0) }
            folder.detach()
            self.browser.switchSpace(to: work)
            done()
        }
    }

    /// With the governor on, macOS's pressure events still reach the
    /// integrations (Live Folders), not only the governor. Last: it leaves
    /// both under pressure for a while.
    private func pressureReachesEveryone() {
        guard let delegate = NSApp.delegate as? AppDelegate else { return expect(false, "the app delegate") }
        delegate.memoryPressureEvent(.normal, governed: true)
        expect(LiveFolders.shared.pressure == .normal, "pressure's end is not taken for pressure by Live Folders")
        delegate.memoryPressureEvent(.critical, governed: true)
        expect(LiveFolders.shared.pressure == .critical && ResourceGovernor.shared.pressure.level == .critical,
               "a critical pressure event reaches Live Folders and the governor (\(LiveFolders.shared.pressure), \(ResourceGovernor.shared.pressure.level))")
    }

    /// An agent over MCP, end to end: the real server on 127.0.0.1, a
    /// scripted client in place of a model. Reading a hibernated page loads
    /// it and leases it; the lease keeps it across a space switch; closing
    /// the chat releases it; a wrong token gets nothing.
    private func agentOverMCP(then done: @escaping () -> Void) {
        let governor = ResourceGovernor.shared
        let marker = "agent-target-\(Int.random(in: 1000...9999))"
        openLoaded([Self.page("<p>chat</p>", title: "Chat"), Self.page("<p>\(marker)</p>", title: "Target")]) { tabs in
            let chat = tabs[0], target = tabs[1]
            self.browser.sleep(target)
            Task { @MainActor in
                await BrowserTools.shared.start()
                guard let config = BrowserTools.shared.mcpConfig(for: chat), let url = Self.mcpURL(config) else {
                    self.expect(false, "the agent tools' server is up")
                    return done()
                }
                let listed = await Self.mcpCall(url, "list_tabs", [:])
                self.expect(listed.text.contains("asleep"), "an agent sees which tabs are asleep (list_tabs)")
                let read = await Self.mcpCall(url, "read_page", ["tab": BrowserTools.shortID(target)])
                self.expect(!read.isError && read.text.contains(marker) && !target.isAsleep,
                            "an agent's read_page wakes a hibernated tab and reads it over MCP")
                self.expect(governor.isHeld(target), "and the agent holds the page (lease)")
                let spaces = self.library.spaces
                let home = self.browser.state.space
                if let other = spaces.first(where: { $0 !== home }) { self.browser.switchSpace(to: other) }
                self.makeOld([target])
                governor.roundNow()
                after(2.5) {
                    self.expect(!target.isAsleep && target.pane != nil,
                                "the agent's page stays awake after the user switches spaces")
                    self.browser.switchSpace(to: home)
                    BrowserTools.shared.revoke(chat)
                    self.expect(!governor.isHeld(target), "closing the chat releases the agent's leases")
                    Task { @MainActor in
                        var wrong = url
                        wrong.deleteLastPathComponent()
                        wrong.appendPathComponent("0000")
                        let status = await Self.mcpStatus(wrong)
                        self.expect(status == 401, "an address without the chat's token gets nothing (\(status))")
                        tabs.forEach { self.browser.close($0) }
                        done()
                    }
                }
            }
        }
    }

    private static func mcpURL(_ config: String) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any],
              let servers = object["mcpServers"] as? [String: Any],
              let server = servers[BrowserTools.server] as? [String: Any],
              let address = server["url"] as? String else { return nil }
        return URL(string: address)
    }

    private static func mcpCall(_ url: URL, _ tool: String, _ arguments: [String: Any]) async -> (text: String, isError: Bool) {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        var request = URLRequest(url: url, timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: message)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = answer["result"] as? [String: Any] else { return ("(no answer)", true) }
        let text = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    private static func mcpStatus(_ url: URL) async -> Int {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let response = try? await URLSession.shared.data(for: request).1
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// Low Power Mode (here simulated) halves background loads; leaving it
    /// gives them back.
    private func lowPowerNarrowsLoads(then done: @escaping () -> Void) {
        guard let space = library.spaces.first else { return done() }
        let governor = ResourceGovernor.shared
        governor.lowPowerOverride = true
        governor.deviceStateChanged()
        let children = (0..<6).map { ItemData(id: UUID(), kind: .tab, title: "L\($0)", url: Self.page("<p>l\($0)</p>", title: "L\($0)")) }
        let folder = Item(data: ItemData(id: UUID(), kind: .folder, title: "Low power", children: children))
        space.today.insert(folder, at: 0)
        browser.loadInBackground(folder)
        let atOnce = folder.children.filter { $0.pane != nil }.count
        expect(atOnce > 0 && atOnce <= 2, "in Low Power Mode a folder loads at most two tabs at once (\(atOnce) started)")
        eventually({ folder.children.allSatisfy { $0.pane?.isLoaded == true && !$0.isLoading } }, timeout: 15) { all in
            self.expect(all, "and in Low Power Mode every tab still loads in the end")
            governor.lowPowerOverride = nil
            governor.deviceStateChanged()
            folder.children.forEach { self.browser.close($0) }
            folder.detach()
            done()
        }
    }

    /// A folder of twelve loads a few tabs at a time; the tab switcher's
    /// pictures stay within their byte budget.
    private func loadQueueAndPictures(then done: @escaping () -> Void) {
        guard let space = library.spaces.first else { return done() }
        let children = (0..<12).map { ItemData(id: UUID(), kind: .tab, title: "Q\($0)", url: Self.page("<p>q\($0)</p>", title: "Q\($0)")) }
        let folder = Item(data: ItemData(id: UUID(), kind: .folder, title: "Queue", children: children))
        space.today.insert(folder, at: 0)
        browser.loadInBackground(folder)
        let atOnce = folder.children.filter { $0.pane != nil }.count
        expect(atOnce > 0 && atOnce <= 4, "a folder loads at most four tabs at once (\(atOnce) started)")
        eventually({ folder.children.allSatisfy { $0.pane?.isLoaded == true && !$0.isLoading } }, timeout: 15) { all in
            self.expect(all, "and every tab of the folder loads in the end")
            // Five 4096×2048 pictures (32 MB each) against a 128 MB budget.
            let tabs = Array(folder.children.prefix(5))
            for tab in tabs {
                let image = NSImage(size: NSSize(width: 4096, height: 2048))
                image.addRepresentation(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4096, pixelsHigh: 2048, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!)
                tab.snapshot = image
                ResourceGovernor.shared.pictureTaken(image, for: tab)
            }
            let kept = tabs.filter { $0.snapshot != nil }.count
            self.expect(kept == 4 && tabs.suffix(4).allSatisfy { $0.snapshot != nil },
                        "the switcher's pictures stay within their byte budget, newest kept (\(kept) of 5)")
            folder.children.forEach { self.browser.close($0) }
            folder.detach()
            done()
        }
    }
}
