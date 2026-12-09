import AppKit
import OpenArchCore
import SwiftUI

/// Arc's ⌃Tab switcher: holding ⌃ and pressing Tab shows the recently used
/// tabs in a row over the page. More Tabs (⇧ for back, or the arrow keys)
/// move along it; letting go of ⌃ goes to the marked tab, Esc stays put.
@MainActor
final class TabSwitcher {
    private unowned let browser: BrowserWindowController
    let model = TabSwitcherModel()
    private var window: TabSwitcherWindow?
    private var monitor: Any?

    init(browser: BrowserWindowController) {
        self.browser = browser
    }

    var isOpen: Bool { monitor != nil }

    /// Opens the switcher on the tab before the current one, or moves along.
    func advance(_ direction: Int) {
        if !isOpen {
            let tabs = browser.orderedTabs.sorted { $0.lastActiveAt > $1.lastActiveAt }
            guard tabs.count > 1 else { return }
            model.tabs = Array(tabs.prefix(8))
            model.selection = 0
            model.theme = browser.theme
            model.fit(model.tabs.count, in: browser.contentRect.size)
            // Fresh pictures of the pages that are open; sleeping ones keep
            // the last one taken.
            model.tabs.forEach(TabSnapshots.capture)
            open()
        }
        let count = model.tabs.count
        model.selection = (model.selection + direction + count) % count
    }

    /// Goes to the marked tab.
    func commit() {
        guard isOpen else { return }
        let tab = model.tabs.indices.contains(model.selection) ? model.tabs[model.selection] : nil
        close()
        if let tab, tab.container != nil || tab.split != nil {
            browser.select(tab)
        }
    }

    func cancel() {
        close()
    }

    private func open() {
        guard let parent = browser.window else { return }
        let window = self.window ?? TabSwitcherWindow(switcher: self)
        self.window = window
        window.show(over: parent.convertToScreen(browser.contentRect), parent: parent)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    private func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window?.hide()
    }

    /// Whether |event| was the switcher's own.
    private func handle(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            if !event.modifierFlags.contains(.control) { commit() }
            return false
        }
        switch event.keyCode {
        case 53: cancel()  // Esc
        case 36, 76: commit()  // Return, Enter
        case 123, 126: advance(-1)  // ← ↑
        case 124, 125: advance(1)  // → ↓
        default: return false  // ⌃Tab itself goes through the menu shortcut.
        }
        return true
    }
}

@MainActor @Observable
final class TabSwitcherModel {
    var tabs: [Item] = []
    var selection = 0
    var theme = SpaceTheme(hex: "#9C99BA")
    /// The previews' size: shaped like the page, as wide as the row allows.
    var cardWidth: CGFloat = 220
    var aspect: CGFloat = 0.625

    func fit(_ count: Int, in area: CGSize) {
        guard count > 0, area.width > 0, area.height > 0 else { return }
        aspect = min(max(area.height / area.width, 0.45), 0.9)
        // Around the pictures: 16 of padding per card, 10 between cards,
        // and on each side 12 in the row, 24 of shadow room and 16 to the
        // window's edge.
        let room = area.width - 2 * (12 + 24 + 16) - CGFloat(count) * 16 - CGFloat(count - 1) * 10
        cardWidth = min(230, max(110, (room / CGFloat(count)).rounded(.down)))
    }
}

/// Small pictures of the tabs for the switcher, taken through the DevTools
/// protocol, which also reaches tabs in the background.
@MainActor
enum TabSnapshots {
    /// Width of a picture in pixels: sharp at the cards' size on Retina.
    static let width = 480.0

    static func capture(_ item: Item) {
        // Sydora: a frozen page draws nothing new; its last picture stays.
        guard let pane = item.pane, !item.isAsleep, !ResourceGovernor.shared.isFrozen(item) else { return }
        // Sydora: one request per tab and page visit at a time, a few at
        // once; more wait their turn (Requests).
        guard let request = Requests.begin(item, pane: pane) else { return }
        pane.callDevToolsMethod("Page.getLayoutMetrics", params: [:]) { metrics in
            guard let viewport = metrics?["cssVisualViewport"] as? [String: Any],
                  let pageWidth = viewport["clientWidth"] as? Double, let pageHeight = viewport["clientHeight"] as? Double,
                  pageWidth > 0, pageHeight > 0 else {
                return MainActor.assumeIsolated { Requests.end(item, request, delivered: false) }
            }
            let clip: [String: Any] = ["x": viewport["pageX"] ?? 0, "y": viewport["pageY"] ?? 0,
                                       "width": pageWidth, "height": pageHeight, "scale": width / pageWidth]
            let params: [String: Any] = ["format": "jpeg", "quality": 75, "clip": clip, "optimizeForSpeed": true]
            pane.callDevToolsMethod("Page.captureScreenshot", params: params) { result in
                MainActor.assumeIsolated {
                    // Sydora: a picture of an older visit (the tab navigated,
                    // slept or closed meanwhile) is not this page: dropped.
                    guard Requests.isCurrent(item, request, pane: pane),
                          let base64 = result?["data"] as? String, let data = Data(base64Encoded: base64),
                          let image = NSImage(data: data) else {
                        return Requests.end(item, request, delivered: false)
                    }
                    item.snapshot = image
                    ResourceGovernor.shared.pictureTaken(image, for: item)  // Sydora: byte budget
                    Requests.end(item, request, delivered: true)
                }
            }
        }
    }

    /// Sydora: the page changed under the tab's picture. Another site: the
    /// picture goes (it would show something else). Another path on the
    /// same site: it stays as the last view of the tab, but a capture still
    /// on its way is of the old page and is dropped.
    static func pageChanged(_ item: Item, from old: String?, to new: String) {
        guard let change = PageChange(from: old, to: new) else {
            // The tab's first page: a capture taken while it loaded is of
            // nothing yet.
            if old == nil { Requests.invalidate(item) }
            return
        }
        Requests.invalidate(item)
        if change == .site { item.snapshot = nil }
    }

    enum PageChange { case site, path }

    /// Sydora: the tab's picture no longer shows its page at all.
    static func invalidate(_ item: Item) {
        Requests.invalidate(item)
        item.snapshot = nil
    }

    /// Captures of |item| on their way (0 or 1), for the self-test.
    static func inFlight(_ item: Item) -> Int {
        Requests.isInFlight(item) ? 1 : 0
    }

    /// Captures started since launch, for the self-test.
    static var started: Int { Requests.started }

    /// Sydora: pictures in flight. In memory only; nothing about pages or
    /// pictures is logged.
    @MainActor
    private enum Requests {
        /// At most this many captures at once, the ⌃Tab switcher's cards
        /// (it asks for all of them when it opens); more wait in `waiting`,
        /// the most recent first out.
        static let limit = 8
        /// Tabs waiting for a capture, oldest first; at most `limit * 4`.
        private static var waiting: [WeakTab] = []
        private struct WeakTab { weak var item: Item? }
        /// A request whose answer never came stops blocking after this.
        static let expiry: CFTimeInterval = 3
        private struct Pending {
            let request: Int
            let visit: Int
            let since: CFTimeInterval
            weak var item: Item?
            let pane: ObjectIdentifier
            /// Asked for again while on its way: if no picture comes of
            /// it, the tab gets another try.
            var again = false
        }
        private static var pending: [UUID: Pending] = [:]
        private(set) static var started = 0
        /// One drain is scheduled while tabs wait, never a repeating timer.
        private static var drainScheduled = false

        /// The request's number, or nil when one for this page is already on
        /// its way or too many are.
        static func begin(_ item: Item, pane: any OACPage) -> Int? {
            prune()
            if pending[item.id]?.visit == item.pictureVisit {
                pending[item.id]?.again = true
                scheduleDrain()
                return nil
            }
            guard pending.count < limit else {
                enqueue(item)
                return nil
            }
            started += 1
            pending[item.id] = Pending(request: started, visit: item.pictureVisit, since: CACurrentMediaTime(),
                                       item: item, pane: ObjectIdentifier(pane))
            return started
        }

        /// |delivered|: the tab got its picture from this request.
        static func end(_ item: Item, _ request: Int, delivered: Bool) {
            if let entry = pending[item.id], entry.request == request {
                pending[item.id] = nil
                if entry.again && !delivered { enqueue(item) }
            }
            drain()
        }

        private static func enqueue(_ item: Item) {
            waiting.removeAll { $0.item == nil || $0.item === item }
            waiting.append(WeakTab(item: item))
            if waiting.count > limit * 4 { waiting.removeFirst(waiting.count - limit * 4) }
            scheduleDrain()
        }

        /// Frees the slots of requests that will never answer usefully: too
        /// old, or the tab closed, slept, navigated or got another page
        /// meanwhile (a new document may never answer the old request).
        private static func prune() {
            let now = CACurrentMediaTime()
            var retry: [Item] = []
            pending = pending.filter { _, entry in
                guard let item = entry.item else { return false }
                let live = now - entry.since < expiry && !item.isAsleep && entry.visit == item.pictureVisit
                    && item.pane.map { ObjectIdentifier($0) == entry.pane } == true
                if !live, entry.again, item.pane != nil, !item.isAsleep { retry.append(item) }
                return live
            }
            retry.forEach(enqueue)
        }

        /// Starts the tabs waiting, most recent first, while slots are free.
        private static func drain() {
            prune()
            while pending.count < limit, let next = waiting.popLast() {
                guard let tab = next.item, tab.pane != nil, !tab.isAsleep else { continue }
                if pending[tab.id] != nil {
                    // On its way already: tried again if no picture comes.
                    pending[tab.id]?.again = true
                } else {
                    TabSnapshots.capture(tab)
                }
            }
        }

        /// Runs once when the oldest request on its way expires, not on a
        /// repeating timer, and only while tabs wait or want another try.
        private static func scheduleDrain() {
            guard !drainScheduled else { return }
            drainScheduled = true
            let oldest = pending.values.map(\.since).min() ?? CACurrentMediaTime()
            let delay = max(0.05, oldest + expiry - CACurrentMediaTime())
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    drainScheduled = false
                    drain()
                    if !waiting.isEmpty || pending.values.contains(where: \.again) { scheduleDrain() }
                }
            }
        }

        /// The answer to |request| is of the page the tab still shows.
        static func isCurrent(_ item: Item, _ request: Int, pane: any OACPage) -> Bool {
            pending[item.id]?.request == request && pending[item.id]?.visit == item.pictureVisit
                && item.pane === pane && !item.isAsleep
        }

        static func isInFlight(_ item: Item) -> Bool {
            pending[item.id].map { CACurrentMediaTime() - $0.since < expiry } ?? false
        }

        static func invalidate(_ item: Item) {
            item.pictureVisit += 1
        }
    }
}

extension TabSnapshots.PageChange {
    /// nil: the same page (a fragment, a query, a reload).
    nonisolated init?(from old: String?, to new: String) {
        guard let old, let a = URLComponents(string: old), let b = URLComponents(string: new) else { return nil }
        if a.scheme != b.scheme || a.host != b.host {
            self = .site
        } else if a.path != b.path {
            self = .path
        } else {
            return nil
        }
    }
}

/// The row of tabs, centered over the page, above the tabs' own windows.
final class TabSwitcherWindow: NSWindow {
    private let host: NSHostingView<TabSwitcherView>

    @MainActor
    init(switcher: TabSwitcher) {
        host = NSHostingView(rootView: TabSwitcherView(switcher: switcher, model: switcher.model))
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        host.sizingOptions = []
        contentView = host
    }

    @MainActor
    func show(over area: NSRect, parent: NSWindow) {
        let size = host.idealSize
        let width = min(size.width, area.width - 32)
        setFrame(NSRect(x: area.midX - width / 2, y: area.midY - size.height / 2, width: width, height: size.height),
                 display: true)
        parent.removeChildWindow(self)
        parent.addChildWindow(self, ordered: .above)
        let top = parent.childWindows?.filter { $0 !== self && $0.isVisible }.min { $0.orderedIndex < $1.orderedIndex }
        order(.above, relativeTo: (top ?? parent).windowNumber)
    }

    @MainActor
    func hide() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

struct TabSwitcherView: View {
    let switcher: TabSwitcher
    let model: TabSwitcherModel

    var body: some View {
        let theme = model.theme
        HStack(alignment: .top, spacing: 10) {
            ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                TabSwitcherCard(tab: tab, selected: index == model.selection, width: model.cardWidth,
                                aspect: model.aspect, theme: theme)
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture {
                        model.selection = index
                        switcher.commit()
                    }
            }
        }
        .padding(12)
        .foregroundStyle(theme.foreground)
        .background(RoundedRectangle(cornerRadius: 18).fill(theme.gradient).shadow(color: .black.opacity(0.3), radius: 18, y: 6))
        .padding(24)
        .environment(\.colorScheme, theme.colorScheme)
    }
}

/// One tab: a picture of its page, like the macOS window switcher, and
/// its icon and title below.
private struct TabSwitcherCard: View {
    let tab: Item
    let selected: Bool
    let width: CGFloat
    let aspect: CGFloat
    let theme: SpaceTheme

    var body: some View {
        let height = (width * aspect).rounded()
        VStack(alignment: .leading, spacing: 8) {
            preview(height: height)
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.foreground.opacity(0.12), lineWidth: 1))
            HStack(spacing: 6) {
                FaviconView(item: tab, size: 16)
                Text(tab.displayTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12).fill(selected ? theme.selection : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.foreground.opacity(selected ? 0.55 : 0), lineWidth: 2))
    }

    /// The page as it was last seen, or its icon until there is a picture.
    @ViewBuilder
    private func preview(height: CGFloat) -> some View {
        if let snapshot = tab.snapshot {
            Image(nsImage: snapshot)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height, alignment: .top)
        } else {
            ZStack {
                theme.tile
                FaviconView(item: tab, size: 32)
            }
        }
    }
}
