import AppKit
import SydoraLocalization
import SydoraCore
import SwiftUI

/// Peek, like Arc's: links from pinned tabs and favorites that lead to
/// another site, and ⇧-clicks on any link, open in a card over the page
/// instead of replacing it. The card can become a tab or a split; Escape or
/// a click beside it closes it, and ⌘Z right after (or ⇧⌘T) opens it again.
/// It can also fill the window, or shrink into a corner like a video and
/// stay there, above the pages, while you go on with other tabs.
@MainActor
final class PeekController: NSObject, OACPaneDelegate {
    private unowned let browser: BrowserWindowController
    private var backdrop: PeekBackdropWindow?
    private(set) var pane: (any OACPage)?
    private var source: Item?
    private var keyMonitor: Any?
    /// After closing: ⌘Z within a few seconds, before any other key, opens
    /// the card again.
    private var undoMonitor: Any?
    let model = PeekModel()
    /// The card closed last, for ⌘Z and ⇧⌘T.
    private(set) var lastClosed: (url: String, source: Item?, date: Date)?
    static let undoWindow: TimeInterval = 10

    init(browser: BrowserWindowController) {
        self.browser = browser
    }

    var isOpen: Bool { pane != nil }
    /// Shrunk into a corner: it stays over the pages, tab switches included.
    var isMini: Bool { isOpen && model.mode == .mini }
    /// The card or its bar has the keyboard.
    var isKey: Bool {
        guard isOpen, let key = NSApp.keyWindow else { return false }
        return key === pane?.window || key === backdrop
    }

    /// Room above the card for its bar (its header).
    static var barRoom: CGFloat { PeekBar.height }
    /// The page's size in a corner (16:10, like a video), and its margin.
    static let miniSize = NSSize(width: 420, height: 262)
    static let miniMargin: CGFloat = 16
    /// How far the corner card has been dragged, while it is.
    private var dragOffset = CGSize.zero
    private var dragStart: NSPoint?

    /// Two addresses on the same site (github.com and gist.github.com are).
    static func sameSite(_ lhs: String, _ rhs: String) -> Bool {
        func site(_ url: String) -> String {
            let labels = (URL(string: url)?.host() ?? "").lowercased().split(separator: ".")
            guard labels.count > 2 else { return labels.joined(separator: ".") }
            // co.uk, com.au and friends need one label more.
            let secondLevel = ["co", "com", "org", "net", "ac", "gov", "edu"]
            let count = labels.last!.count == 2 && secondLevel.contains(String(labels[labels.count - 2])) ? 3 : 2
            return labels.suffix(count).joined(separator: ".")
        }
        return site(lhs) == site(rhs)
    }

    /// Where the page goes, in window coordinates; its bar lies above it.
    var cardFrame: NSRect {
        let content = browser.contentRect
        switch model.mode {
        case .card:
            let width = min(content.width - 80, 1180)
            let height = content.height - 64
            return NSRect(x: content.midX - width / 2, y: content.minY + 16, width: width, height: height)
        case .expanded:
            return NSRect(x: content.minX, y: content.minY, width: content.width, height: content.height - Self.barRoom)
        case .mini:
            let margin = Self.miniMargin
            let width = min(Self.miniSize.width, content.width - 2 * margin)
            let height = min(Self.miniSize.height, content.height - 2 * margin - Self.barRoom)
            let corner = model.corner
            var x = corner.left ? content.minX + margin : content.maxX - margin - width
            var y = corner.top ? content.maxY - margin - Self.barRoom - height : content.minY + margin
            x = min(max(content.minX, x + dragOffset.width), content.maxX - width)
            y = min(max(content.minY, y + dragOffset.height), content.maxY - Self.barRoom - height)
            return NSRect(x: x, y: y, width: width, height: height)
        }
    }

    /// The backdrop's frame, in window coordinates: the whole content area,
    /// or in a corner only the card and its bar, so the pages around it
    /// keep their clicks.
    private var backdropFrame: NSRect {
        guard model.mode == .mini else { return browser.contentRect }
        let card = cardFrame
        return NSRect(x: card.minX, y: card.minY, width: card.width, height: card.height + Self.barRoom)
    }

    /// The backdrop on screen (self-test).
    var backdropScreenFrame: NSRect? { isOpen ? backdrop?.frame : nil }

    /// Card, window-filling or corner. In a corner the keyboard goes back
    /// to the page in front; out of it, to the card.
    func setMode(_ mode: PeekMode) {
        guard isOpen, model.mode != mode else { return }
        model.mode = mode
        dragOffset = .zero
        dragStart = nil
        layout()
        if mode == .mini {
            browser.state.activeItem?.pane?.focus()
        } else {
            pane?.focus()
        }
    }

    /// A double-click on the bar: the window-filling size and back.
    func toggleExpanded() {
        setMode(model.mode == .expanded ? .card : .expanded)
    }

    /// The corner card follows the pointer while its bar is dragged, then
    /// settles in the nearest corner.
    func dragMini(ended: Bool) {
        guard isMini else { return }
        let mouse = NSEvent.mouseLocation
        let start = dragStart ?? mouse
        dragStart = start
        dragOffset = CGSize(width: mouse.x - start.x, height: mouse.y - start.y)
        if ended {
            let card = cardFrame, content = browser.contentRect
            model.corner = PeekCorner(left: card.midX < content.midX, top: card.midY > content.midY)
            dragOffset = .zero
            dragStart = nil
        }
        layout()
    }

    func open(_ url: String, from source: Item?) {
        close()
        forgetClosed()
        guard let window = browser.window else { return }
        let space = browser.state.space
        let profile = source.map { browser.library.profile(for: $0, in: space) } ?? browser.library.profile(id: space.profileID)
        // A streaming service peeks in WebKit, like its tab would.
        let pane = ProtectedMedia.makePage(url: url, profile: profile.chromium)
        pane.delegate = self
        pane.cornerRadius = 12
        pane.activatesOnShow = AppPaths.panesActivate
        pane.toolbarVisible = false
        self.pane = pane
        self.source = source
        model.url = url
        model.title = ""
        model.mode = .card
        dragOffset = .zero

        let backdrop = self.backdrop ?? PeekBackdropWindow(controller: self)
        self.backdrop = backdrop
        backdrop.setFrame(window.convertToScreen(backdropFrame), display: false)
        backdrop.cardFrame = window.convertToScreen(cardFrame)
        backdrop.hasShadow = false
        window.addChildWindow(backdrop, ordered: .above)
        backdrop.order(.above, relativeTo: window.windowNumber)
        if OACPane.panesHaveWindows {
            pane.show(in: window, frame: cardFrame)
        } else {
            // A pane is a view in the window that shows it (Chromium engine):
            // the card goes in the backdrop, which lies above the window.
            pane.show(in: backdrop, frame: backdrop.convertFromScreen(backdrop.cardFrame))
        }
        pane.focus()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
            return handled ? nil : event
        }
    }

    /// Escape, while the card or its bar has the keyboard, closes it.
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let key = NSApp.keyWindow, key === pane?.window || key === backdrop else { return false }
        close()
        return true
    }

    /// The backdrop window (self-test: its buttons in the accessibility tree).
    var backdropWindow: NSWindow? { isOpen ? backdrop : nil }

    func close() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let pane {
            let url = model.url.isEmpty ? pane.url : model.url
            if url.hasPrefix("http") { remember(url, source: source) }
            FairPlay.shared.pageGone(pane)
            ProtectedVideo.shared.pageGone(pane)
            pane.delegate = nil
            pane.close()
        }
        pane = nil
        hideBackdrop()
        // Back to the page it came from, if that is still the one in front
        // (a corner card may outlive it).
        if let source, browser.visibleTabs.contains(where: { $0 === source }) {
            source.pane?.focus()
        } else {
            browser.state.activeItem?.pane?.focus()
        }
        source = nil
        model.mode = .card
    }

    private func hideBackdrop() {
        if let backdrop {
            backdrop.parent?.removeChildWindow(backdrop)
            backdrop.orderOut(nil)
        }
    }

    // MARK: Opening again

    private func remember(_ url: String, source: Item?) {
        lastClosed = (url, source, Date())
        if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
        undoMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                // Keys in this window: the page under the card, or the window itself.
                guard let self, let window = self.browser.window,
                      NSApp.keyWindow === window || NSApp.keyWindow?.parent === window else { return false }
                return self.handleUndoKey(event)
            }
            return handled ? nil : event
        }
    }

    /// ⌘Z while the card closed moments ago (and nothing was typed since)
    /// opens it again; any other key ends that chance, so ⌘Z undoes typing
    /// as usual.
    func handleUndoKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isUndo = flags == .command && event.charactersIgnoringModifiers?.lowercased() == "z"
        let armed = undoMonitor != nil
        forgetUndo()
        guard isUndo, armed, canReopen, !isOpen else { return false }
        reopen()
        return true
    }

    private func forgetUndo() {
        if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
        undoMonitor = nil
    }

    private func forgetClosed() {
        forgetUndo()
        lastClosed = nil
    }

    /// A card closed in the last moments can be opened again.
    var canReopen: Bool {
        guard let lastClosed else { return false }
        return Date().timeIntervalSince(lastClosed.date) < Self.undoWindow
    }

    /// ⇧⌘T: the card, when it closed after the last tab did.
    func canReopen(newerThan date: Date?) -> Bool {
        guard let lastClosed, !isOpen else { return false }
        return date.map { lastClosed.date > $0 } ?? true
    }

    func reopen() {
        guard let lastClosed else { return }
        let source = lastClosed.source?.container != nil ? lastClosed.source : nil
        if let source, browser.state.activeItem !== source, source.kind == .tab {
            browser.select(source)
        }
        open(lastClosed.url, from: source)
    }

    /// The page becomes a tab of its own, as it is.
    func openAsTab(split: Bool = false) {
        guard let pane else { return }
        let source = self.source
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        self.pane = nil
        self.source = nil
        model.mode = .card
        hideBackdrop()
        pane.hide()
        browser.adopt(pane, into: browser.state.space, url: pane.url, title: pane.title, favicon: pane.favicon)
        if split, let source, let item = browser.state.activeItem {
            browser.split(item, with: source)
        }
    }

    /// Keeps the card above the window's panes after they were re-added.
    func layout() {
        guard isOpen, let window = browser.window, let backdrop, let pane else { return }
        let frame = window.convertToScreen(backdropFrame)
        if backdrop.frame != frame {
            backdrop.setFrame(frame, display: true)
        }
        backdrop.cardFrame = window.convertToScreen(cardFrame)
        // In a corner it floats on its own; elsewhere the backdrop draws the shadow.
        if backdrop.hasShadow != isMini {
            backdrop.hasShadow = isMini
        }
        backdrop.invalidateShadow()
        if OACPane.panesHaveWindows {
            window.removeChildWindow(backdrop)
            window.addChildWindow(backdrop, ordered: .above)
            pane.setFrame(cardFrame)
            pane.orderFront()
        } else {
            // The page is a view on top of the backdrop's own content, which
            // nothing re-adds: taking it out and in again (orderFront) on
            // every layout, three times per step of a moving window, made
            // Chromium redraw it from scratch, and it flickered.
            pane.setFrame(backdrop.convertFromScreen(backdrop.cardFrame))
        }
    }

    // MARK: OACPaneDelegate

    func pane(_ pane: any OACPage, titleDidChange title: String) { model.title = title }
    func pane(_ pane: any OACPage, addressDidChange url: String) { model.url = url }

    func pane(_ pane: any OACPage, wantsNewTabWithURL url: String, background: Bool) {
        let tab = browser.openInNewTab(url, select: !background)
        if background { browser.loadInBackground(tab) }
    }

    func pane(_ pane: any OACPage, handleChromeCommand commandID: Int) -> Bool {
        switch OACChromeCommand(rawValue: commandID) {
        case .closeTab:
            close()
        case .copyURL:
            browser.copyURL()
        case .exit:
            NSApp.terminate(nil)
        default:
            return false
        }
        return true
    }

    func pane(_ pane: any OACPage, wantsToOpenExternalURL url: String) {
        browser.pane(pane, wantsToOpenExternalURL: url)
    }

    /// A link in the card to a streaming service: the card shows it in WebKit.
    func pane(_ pane: any OACPage, shouldHandOffNavigationToURL url: String, method: String) -> Bool {
        guard pane === self.pane, ProtectedMedia.handsOff(from: pane, to: url, method: method) else { return false }
        let source = self.source
        DispatchQueue.main.async {
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.pane === pane else { return }
                self.open(url, from: source)
            }
        }
        return true
    }

    func paneDidClose(_ pane: any OACPage) {
        if pane === self.pane { close() }
    }

    /// Spotify, Netflix and Disney+ play in a Peek like in a tab.
    func pane(_ pane: any OACPage, consoleMessage message: String, source: String, line: Int) {
        _ = FairPlay.shared.receive(message, from: pane) || ProtectedVideo.shared.receive(message, from: pane)
    }
}

/// Peek's sizes: a card over the page, the whole content area, or a small
/// card in a corner.
enum PeekMode {
    case card, expanded, mini
}

/// Which corner the small card sits in.
struct PeekCorner: Equatable {
    var left = false
    var top = false
}

@MainActor @Observable
final class PeekModel {
    var url = ""
    var title = ""
    var mode = PeekMode.card
    /// Kept between Peeks: where you last put the small card.
    var corner = PeekCorner()
}

/// Dims the page around the card and holds the card's buttons.
final class PeekBackdropWindow: NSWindow {
    private let hosting: NSHostingView<PeekBackdropView>
    var cardFrame: NSRect = .zero {
        didSet { hosting.rootView.card = convertFromScreen(cardFrame) }
    }

    @MainActor
    init(controller: PeekController) {
        hosting = NSHostingView(rootView: PeekBackdropView(controller: controller, model: controller.model, card: .zero))
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        hosting.sizingOptions = []
        // The card's page (a Chromium page's view) goes in this plain view,
        // above the SwiftUI backdrop: inside the NSHostingView itself an app
        // linked against the macOS 26 SDK shows nothing of it.
        let container = NSView()
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        contentView = container
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct PeekBackdropView: View {
    let controller: PeekController
    let model: PeekModel
    var card: NSRect

    var body: some View {
        GeometryReader { geometry in
            // AppKit's y axis points up; SwiftUI's down.
            let top = geometry.size.height - card.maxY
            let mode = model.mode
            ZStack(alignment: .topLeading) {
                if mode == .card {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.black.opacity(0.4))
                        .contentShape(Rectangle())
                        .onTapGesture { controller.close() }
                }
                if mode != .mini {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.25))
                        .frame(width: card.width, height: card.height + PeekBar.height)
                        .shadow(color: .black.opacity(0.45), radius: 30, y: 12)
                        .offset(x: card.minX, y: top - PeekBar.height)
                        .allowsHitTesting(false)
                }
                // Sydora: the bar is the card's header, flush with the page,
                // not a strip floating above it.
                PeekBar(controller: controller, model: model)
                    .frame(width: card.width, height: PeekBar.height)
                    .offset(x: card.minX, y: max(0, top - PeekBar.height))
            }
        }
        .ignoresSafeArea()
    }
}

/// The card's header: Close at the leading edge (as a window's), the site
/// and the page's title, then the actions, on a solid strip flush with the
/// page. In a corner it is also the handle.
struct PeekBar: View {
    static let height: CGFloat = 34
    let controller: PeekController
    let model: PeekModel

    /// The site the card shows, without "www.".
    static func host(_ url: String) -> String {
        let host = URL(string: url)?.host() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        let mode = model.mode
        HStack(spacing: 6) {
            // Away from the other actions: the one that throws the card away.
            PeekButton(symbol: "xmark", help: "Schließen (Esc)") { controller.close() }
            heading
            Spacer(minLength: 8)
            if mode != .mini {
                PeekButton(symbol: "rectangle.split.2x1", help: "Neben dem Tab öffnen") { controller.openAsTab(split: true) }
                PeekButton(symbol: "macwindow.badge.plus", help: "Als Tab öffnen", title: "Als Tab öffnen") {
                    controller.openAsTab()
                }
                Divider().frame(height: 16).overlay(Color.white.opacity(0.2))
                PeekButton(symbol: "pip.enter", help: "In eine Ecke verkleinern") { controller.setMode(.mini) }
            } else {
                PeekButton(symbol: "pip.exit", help: "Normale Größe") { controller.setMode(.card) }
            }
            if mode == .expanded {
                PeekButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Normale Größe") { controller.setMode(.card) }
            } else {
                PeekButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Fenster füllen") { controller.setMode(.expanded) }
            }
        }
        .padding(.horizontal, 3)
        .frame(maxHeight: .infinity)
        // Runs on under the page's rounded top corners, so header and page
        // read as one card.
        .background(alignment: .top) {
            UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12, style: .continuous)
                .fill(Color(white: 0.1))
                .frame(height: Self.height + 12)
        }
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { mode == .mini ? controller.setMode(.card) : controller.toggleExpanded() }
        .gesture(DragGesture(minimumDistance: 3)
                    .onChanged { _ in controller.dragMini(ended: false) }
                    .onEnded { _ in controller.dragMini(ended: true) },
                 including: mode == .mini ? .all : .subviews)
    }

    /// The site first, then the page's title dimmed; the whole address and
    /// what a double-click does on hover.
    private var heading: some View {
        let host = Self.host(model.url)
        let title = model.title
        let hint = L(model.mode == .mini ? "Ziehen zum Verschieben, Doppelklick für die normale Größe"
                     : model.mode == .expanded ? "Doppelklick für die normale Größe" : "Doppelklick zum Füllen des Fensters")
        return HStack(spacing: 6) {
            Text(verbatim: host.isEmpty ? CommandBarModel.shortURL(model.url) : host)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .layoutPriority(1)
            if !title.isEmpty, title != host {
                Text(verbatim: title)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .padding(.leading, 4)
        .help(model.url + "\n" + hint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title.isEmpty || title == host ? host : "\(host), \(title)"))
        .accessibilityHint(Text(verbatim: hint))
    }
}

private struct PeekButton: View {
    let symbol: String
    let help: String
    /// Shown beside the symbol: the card's main way out.
    var title: String?
    let action: () -> Void

    var body: some View {
        // Sydora: the shared control contract (INTERACTION.md) in Peek's
        // white-on-dark look.
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                if let title {
                    Text(L(title)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, title == nil ? 0 : 8)
        }
        .buttonStyle(ControlButtonStyle(outline: .rounded(7), width: title == nil ? 30 : nil, height: 26,
                                        rest: title == nil ? .clear : Color.white.opacity(0.1),
                                        hover: Color.white.opacity(0.2), pressed: Color.white.opacity(0.32), restOpacity: 1))
        .help(L(help))
        .accessibilityLabel(Text(verbatim: Interaction.spokenLabel(L(help))))
    }
}
