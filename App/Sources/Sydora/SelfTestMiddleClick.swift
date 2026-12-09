import AppKit

/// Sydora: a middle click (the wheel) on a link in a page opens it in a new
/// background tab, as ⌘-click does; a middle click on a sidebar row closes
/// that row's tab, and only that. Part of `--ux-test`.
///
/// The clicks go through the app's event queue (`NSApp.postEvent`), so they
/// pass the same local event monitors a real click passes.
extension SelfTest {
    private static let middleClickTarget = "about:blank#sydora-middle-click"

    private static var middleClickPage: String {
        let html = "<!doctype html><title>Middle click</title><body style='margin:0'>"
            + "<a href='\(middleClickTarget)' style='display:block;position:fixed;inset:0'>link</a>"
        return "data:text/html;charset=utf-8," + (html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    func middleClickChecks(then done: @escaping () -> Void) {
        let today = browser.state.space.today
        let source = Item.tab(url: Self.middleClickPage, title: "Middle click")
        today.insert(source, at: 0)
        browser.select(source)
        eventually({ source.pane?.window != nil && source.isLoading == false }, timeout: 8) { loaded in
            guard loaded, let page = source.pane?.window else {
                self.expect(false, "the middle-click page loads")
                self.browser.close(source)
                return done()
            }
            // Let the page lay its link out before clicking it.
            after(0.8) {
                self.middleClickOnLink(source, page: page) {
                    self.middleClickWithRowWatching(source, page: page) {
                        self.browser.close(source)
                        done()
                    }
                }
            }
        }
    }

    /// The plain case: nothing in the sidebar is hovered.
    private func middleClickOnLink(_ source: Item, page: NSWindow, then next: @escaping () -> Void) {
        let before = openedTabs()
        postMiddleClick(in: page, at: NSPoint(x: page.frame.width / 2, y: page.frame.height / 2))
        eventually({ self.openedTabs().count > before.count }, timeout: 4) { opened in
            let new = self.openedTabs().filter { tab in !before.contains { $0 === tab } }
            self.expect(opened && new.count == 1, "a middle click on a link opens it in a new tab (\(new.count) opened)")
            self.expect(self.browser.state.activeItem === source,
                        "the tab a middle click opens stays in the background, as with ⌘-click")
            for tab in new { self.browser.close(tab) }
            next()
        }
    }

    /// A sidebar row still watching for the middle button (its pointer-out
    /// never came: a menu, a scroll or a window change in between) must not
    /// take a middle click that lands on the page.
    private func middleClickWithRowWatching(_ source: Item, page: NSWindow, then next: @escaping () -> Void) {
        guard let content = browser.window?.contentView else {
            expect(false, "the window has a content view")
            return next()
        }
        let anchor = NSView(frame: NSRect(x: 8, y: 8, width: 40, height: 20))
        content.addSubview(anchor)
        var rowClicks = 0
        let watcher = MiddleClickWatcher()
        watcher.anchor = anchor
        watcher.action = { rowClicks += 1 }
        watcher.start()
        let finish = {
            watcher.stop()
            anchor.removeFromSuperview()
            next()
        }
        let before = openedTabs()
        postMiddleClick(in: page, at: NSPoint(x: page.frame.width / 2, y: page.frame.height / 2))
        eventually({ self.openedTabs().count > before.count }, timeout: 4) { opened in
            let new = self.openedTabs().filter { tab in !before.contains { $0 === tab } }
            self.expect(opened && rowClicks == 0,
                        "a middle click on a link opens a tab while a sidebar row watches the middle button (row took \(rowClicks))")
            for tab in new { self.browser.close(tab) }
            guard let window = self.browser.window else { return finish() }
            let earlier = rowClicks
            self.postMiddleClick(in: window, at: anchor.convert(NSPoint(x: 20, y: 10), to: nil))
            self.eventually({ rowClicks > earlier }, timeout: 2) { took in
                self.expect(took && rowClicks == earlier + 1, "a middle click on the row itself still reaches the row")
                finish()
            }
        }
    }

    private func openedTabs() -> [Item] {
        browser.state.space.today.allTabs.filter { $0.currentURL.contains("sydora-middle-click") }
    }

    /// A press and release of the middle button at |point| (in |window|'s
    /// coordinates), through the app's event queue.
    private func postMiddleClick(in window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.otherMouseDown, .otherMouseUp] {
            guard var event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .otherMouseDown ? 1 : 0) else { continue }
            if event.buttonNumber != 2, let cg = event.cgEvent {
                cg.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                if let withButton = NSEvent(cgEvent: cg) { event = withButton }
            }
            if event.buttonNumber != 2 || event.windowNumber != window.windowNumber {
                Swift.print("[selftest] note: synthetic middle click has button \(event.buttonNumber), window \(event.windowNumber) (wanted \(window.windowNumber))")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }
}
