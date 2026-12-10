import AppKit
import SydoraCore

/// Sydora: `--selftest --ux-test`, deterministic checks of transitions and
/// motion (sydora/docs/EXPERIENCE.md): a cancelled gesture, rapid A → B → C,
/// the rows' own states, a sleeping tab waking, Reduce Motion, and tab
/// pictures that arrive late. No timing thresholds: those are --ux-bench's.
extension SelfTest {
    func experienceChecks(then done: @escaping () -> Void) {
        let spaces = library.spaces
        guard spaces.count >= 2 else {
            expect(false, "the ux test needs two spaces")
            return done()
        }
        browser.switchSpace(to: spaces[0])
        browser.switchSpace(to: spaces[1])
        expect(browser.reveal.isFadingSpace, "a space switch fades the window from one space to the next, no cut (\(browser.reveal.diagnosis))")
        browser.switchSpace(to: spaces[0])
        swipeChecks(spaces)
        let tabs = rapidSwitchChecks(spaces)
        rowStateChecks(tabs)
        motionChecks()
        crossfadeChecks(tabs, spaces) {
        self.wakeChecks(tabs) {
            self.snapshotChecks(tabs) {
                for tab in tabs { self.browser.close(tab) }
                self.middleClickChecks(then: done)
            }
        }
        }
    }

    /// A space switch fades the window from one space to the next: a
    /// space with no page (the second one here) hides the page left within
    /// the fade, and leaves the window itself visible and opaque (a fade of
    /// Sydora's window once left it invisible). Switching back mid-fade
    /// leaves the page shown.
    private func crossfadeChecks(_ tabs: [Item], _ spaces: [Space], then next: @escaping () -> Void) {
        let tab = tabs[2]
        browser.select(tab)
        eventually({ tab.pane?.isVisible == true }, timeout: 8) { _ in
            let window = self.browser.window
            self.expect(spaces[1].activeItemID == nil, "the second space shows no page")
            self.browser.switchSpace(to: spaces[1])
            self.expect(self.browser.reveal.isFadingSpace && window?.alphaValue == 1,
                        "a switch to a space with no page fades within the window, not the window itself")
            after(0.5) {
                // A hidden page may give its window up; one it keeps is opaque.
                self.expect(tab.pane?.isVisible != true && (tab.pane?.window?.alphaValue ?? 1) == 1,
                            "the page left is hidden, and opaque for when it shows next")
                self.expect(window?.isVisible == true && window?.alphaValue == 1,
                            "after the switch the window is visible and opaque")
                self.browser.switchSpace(to: spaces[0])
                self.browser.switchSpace(to: spaces[1])
                self.browser.switchSpace(to: spaces[0])
                after(0.5) {
                    self.expect(self.browser.state.activeItem === tab && tab.pane?.isVisible == true
                                && (tab.pane?.window?.alphaValue ?? 0) == 1 && window?.alphaValue == 1,
                                "switching back mid-fade leaves the page shown and the window opaque")
                    next()
                }
            }
        }
    }

    private func drag(_ swipe: SidebarSwipe, by distance: CGFloat, end: Bool, cancel: Bool = false) {
        swipe.update(began: true, changed: false, ended: false, fingerDelta: 0, verticalDelta: 0, inSidebar: true)
        for _ in 0..<8 {
            swipe.update(began: false, changed: true, ended: false, fingerDelta: distance / 8, verticalDelta: 0,
                         inSidebar: true)
        }
        if end || cancel {
            swipe.update(began: false, changed: false, ended: end, cancelled: cancel, fingerDelta: 0, verticalDelta: 0,
                         inSidebar: true)
        }
    }

    /// A cancelled gesture never switches spaces, however far it went; a new
    /// gesture takes over from the last one's spring.
    private func swipeChecks(_ spaces: [Space]) {
        guard let swipe = browser.sidebarSwipe else { return expect(false, "the window has a sidebar swipe") }
        drag(swipe, by: -160, end: false, cancel: true)
        expect(browser.state.space === spaces[0] && !browser.state.libraryVisible,
               "a cancelled swipe past the threshold (160 pt) leaves the space as it was")
        drag(swipe, by: 160, end: false, cancel: true)
        expect(browser.state.space === spaces[0] && !browser.state.libraryVisible,
               "a cancelled swipe towards the library does not open it")
        drag(swipe, by: -30, end: false)
        expect(browser.state.swipeOffset < 0,
               "a new swipe takes the sidebar over at once, from the last one's spring (\(browser.state.swipeOffset))")
        swipe.update(began: false, changed: false, ended: true, fingerDelta: 0, verticalDelta: 0, inSidebar: true)
        expect(browser.state.space === spaces[0], "a short swipe after a cancelled one changes nothing")
        drag(swipe, by: -160, end: true)
        expect(browser.state.space === spaces[1], "an ended swipe past the threshold still moves to the next space")
        browser.switchSpace(to: spaces[0])
    }

    /// A → B → C in one go ends on C, alone, with A's and B's pages hidden;
    /// a space switch there and back restores C, not an older tab.
    private func rapidSwitchChecks(_ spaces: [Space]) -> [Item] {
        let today = browser.state.space.today
        let tabs = (0..<3).map { Item.tab(url: UXProbe.page(900 + $0), title: "ABC \($0)") }
        for tab in tabs.reversed() { today.insert(tab, at: 0) }
        browser.select(tabs[0]); browser.select(tabs[1]); browser.select(tabs[2])
        expect(browser.state.activeItem === tabs[2] && browser.visibleTabs.count == 1 && browser.visibleTabs.first === tabs[2],
               "A → B → C in one go ends on C, and only C's page is in the content area")
        expect(tabs[0].pane?.isVisible != true && tabs[1].pane?.isVisible != true,
               "A's and B's pages are hidden after A → B → C")
        browser.switchSpace(by: 1)
        browser.switchSpace(by: -1)
        expect(browser.state.space === spaces[0] && browser.state.activeItem === tabs[2],
               "a space switch there and back restores the last tab (C), not an older one")
        return tabs
    }

    /// The rows' own states follow the window's selection exactly.
    private func rowStateChecks(_ tabs: [Item]) {
        let rows = browser.state.rows
        let states = tabs.map { rows.state(for: $0) }
        expect(browser.state.activeRowIDs == [tabs[2].id] && states[2].isActive && !states[0].isActive,
               "exactly one sidebar row is marked active, the active tab's")
        browser.select(tabs[0])
        expect(states[0].isActive && !states[2].isActive && browser.state.activeRowIDs == [tabs[0].id],
               "a switch moves the active mark from one row to the other, nothing else")
        browser.state.selection = [tabs[1].id, tabs[2].id]
        // On failure: each row's mark, whether the registry still hands out
        // the same state, and which of the three rows the selection holds.
        let marks = states.map { $0.isSelected ? "1" : "0" }.joined()
        let same = zip(tabs, states).map { rows.state(for: $0) === $1 ? "=" : "≠" }.joined()
        let held = tabs.map { browser.state.selection.contains($0.id) ? "1" : "0" }.joined()
        expect(states[1].isSelected && states[2].isSelected && !states[0].isSelected,
               "rows selected with ⇧-click are marked selected (marks \(marks), states \(same), selection \(held))")
        browser.clearSelection()
        expect(!states[1].isSelected && !states[2].isSelected, "clearing the selection unmarks the rows")
        let late = Item.tab(url: UXProbe.page(950), title: "Late")
        browser.state.space.today.insert(late, at: 0)
        browser.select(late)
        expect(rows.state(for: late).isActive, "a row appearing after it became active is marked active")
        browser.close(late)
        browser.select(tabs[2])
    }

    private func motionChecks() {
        typealias Token = Motion.Token
        expect(Token.selection.duration <= 0.12 && Token.hover.duration <= 0.15 && Token.popover.duration <= 0.18
               && Token.sidebar.duration <= 0.24 && Token.workspace.duration <= 0.28 && Token.progress.duration <= 0.3,
               "motion tokens stay within the documented ranges")
        Motion.reduceMotionOverride = true
        expect(Motion.animation(.sidebar) == nil && Motion.animation(.workspace) == nil && Motion.animation(.popover) == nil,
               "with Reduce Motion, nothing moves")
        expect(Motion.animation(.hover) != nil && Motion.animation(.progress) != nil,
               "with Reduce Motion, fades and progress stay")
        if let swipe = browser.sidebarSwipe {
            drag(swipe, by: -60, end: false, cancel: true)
            expect(browser.state.swipeOffset == 0, "with Reduce Motion a cancelled swipe is back in place at once")
        }
        Motion.reduceMotionOverride = nil
    }

    /// A sleeping tab looks asleep until its page has loaded again.
    private func wakeChecks(_ tabs: [Item], then next: @escaping () -> Void) {
        let tab = tabs[1]
        browser.select(tab)
        eventually({ tab.pane != nil && !tab.isLoading }, timeout: 8) { _ in
            self.browser.select(tabs[0])
            self.browser.sleep(tab)
            self.expect(tab.isAsleep && tab.pane == nil && !tab.isWaking, "a slept tab keeps no page")
            tab.snapshot = NSImage(size: NSSize(width: 48, height: 32), flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                return true
            }
            self.browser.select(tab)
            self.expect(tab.isWaking && !tab.isAsleep, "a tab woken from sleep is marked waking while its page loads")
            self.expect(self.browser.reveal.isCovering(tab) && self.browser.window?.alphaValue == 1,
                        "a waking tab shows its last picture at once over its page, the window staying opaque")
            self.eventually({ !tab.isWaking }, timeout: 8) { ok in
                self.expect(ok && tab.pane != nil, "the waking mark goes once the page has loaded")
                self.expect(!self.browser.reveal.isCovering(tab) && self.browser.window?.alphaValue == 1,
                            "and the live page takes its picture's place")
                self.browser.unload(tab)
                self.expect(!tab.isWaking, "an unloaded tab is not waking")
                next()
            }
        }
    }

    /// Tab pictures: one capture per tab at a time, late pictures of a page
    /// the tab has left are dropped.
    private func snapshotChecks(_ tabs: [Item], then next: @escaping () -> Void) {
        let tab = tabs[0]
        browser.select(tab)
        eventually({ tab.pane != nil && !tab.isLoading }, timeout: 8) { _ in
            typealias Change = TabSnapshots.PageChange
            self.expect(Change(from: "https://a.example/x?q=1", to: "https://b.example/x") == .site
                        && Change(from: "https://a.example/x", to: "https://a.example/y") == .path
                        && Change(from: "https://a.example/x#top", to: "https://a.example/x?page=2") == nil,
                        "a picture belongs to a page: another host is another site, another path another page, a fragment or query neither")
            // Same site, another path: the picture stays as the tab's last view.
            let kept = NSImage(size: NSSize(width: 4, height: 4))
            tab.snapshot = kept
            TabSnapshots.pageChanged(tab, from: "https://a.example/x", to: "https://a.example/y")
            self.expect(tab.snapshot === kept, "another path on the same site keeps the tab's last picture")
            TabSnapshots.pageChanged(tab, from: "https://a.example/y", to: "https://b.example/")
            self.expect(tab.snapshot == nil, "another site drops it")
            tab.snapshot = nil
            let before = TabSnapshots.started
            TabSnapshots.capture(tab)
            TabSnapshots.capture(tab)
            TabSnapshots.capture(tab)
            self.expect(TabSnapshots.started - before == 1 && TabSnapshots.inFlight(tab) == 1,
                        "three requests for one tab's picture make one capture (\(TabSnapshots.started - before))")
            self.eventually({ TabSnapshots.inFlight(tab) == 0 && tab.snapshot != nil }, timeout: 4) { ok in
                self.expect(ok && TabSnapshots.started - before == 1, "and that one capture brings the picture")
                // The tab goes to another page while its picture is on the way.
                tab.snapshot = nil
                TabSnapshots.capture(tab)
                TabSnapshots.invalidate(tab)
                self.eventually({ TabSnapshots.inFlight(tab) == 0 }, timeout: 4) { _ in
                    self.expect(tab.snapshot == nil, "a picture that arrives after its page changed is dropped")
                    TabSnapshots.capture(tab)
                    self.eventually({ tab.snapshot != nil }, timeout: 4) { ok in
                        self.expect(ok, "a picture of the current page is kept")
                        // Asked for again while the first capture is lost
                        // (its page changed): the tab gets another try.
                        tab.snapshot = nil
                        let lost = TabSnapshots.started
                        TabSnapshots.capture(tab)
                        TabSnapshots.capture(tab)
                        TabSnapshots.invalidate(tab)
                        self.eventually({ tab.snapshot != nil }, timeout: 4) { ok in
                            self.expect(ok && TabSnapshots.started - lost == 2,
                                        "a picture asked for again while the first is lost is taken anew (\(TabSnapshots.started - lost))")
                            next()
                        }
                    }
                }
            }
        }
    }
}
