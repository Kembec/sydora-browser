import AppKit
import Observation
import SydoraCore
import SwiftUI

/// Little Sydora: a small window for a quick look, e.g. links from other apps.
/// "In Space öffnen" moves the page, as it is, into the main window.
@MainActor
final class LittleSydoraWindowController: NSWindowController, NSWindowDelegate, OACPaneDelegate {
    private static var open: [LittleSydoraWindowController] = []

    private unowned let app: AppDelegate
    private(set) var pane: any OACPage
    private let profileID: String
    let model = LittleSydoraModel()
    private var transferred = false
    private let theme: SpaceTheme
    private let background = SpaceBackgroundView()
    private var bar: NSView?
    static let barHeight: CGFloat = 40

    /// Opens a Little Sydora window, with |url| or with an address field.
    @discardableResult
    static func show(url: String?, app: AppDelegate) -> LittleSydoraWindowController? {
        guard let browser = app.mainBrowser else { return nil }
        let controller = LittleSydoraWindowController(url: url, space: browser.state.space, app: app)
        open.append(controller)
        if AppPaths.isSelfTest {
            // The background self-test never puts a window in front.
            controller.window?.orderBack(nil)
        } else {
            controller.showWindow(nil)
        }
        controller.layout()
        if url == nil {
            controller.model.isEditing = true
        }
        return controller
    }

    static var openCount: Int { open.count }

    static func closeAll() {
        for controller in open { controller.window?.close() }
    }

    /// The pane a Little Sydora window shows (self-test).
    var shownPane: any OACPage { pane }

    /// The Little Sydora window the user is working in, if any.
    static var current: LittleSydoraWindowController? {
        guard let key = NSApp.keyWindow else { return nil }
        return open.first { $0.window === key || $0.pane.window === key }
    }

    private init(url: String?, space: Space, app: AppDelegate) {
        self.app = app
        profileID = space.profileID
        pane = ProtectedMedia.makePage(url: url ?? "about:blank", profile: app.library.profile(id: space.profileID).chromium)
        let window = TitleBarWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 320)
        // The space's theme around the page, as in the main window.
        let theme = SpaceTheme.resolve(space.theme)
        self.theme = theme
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = theme.appearance
        // Cascade from the last Little Sydora window, or sit at the screen's center.
        if let last = Self.open.last?.window {
            window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 28, y: last.frame.maxY - 28))
        } else {
            window.center()
        }
        super.init(window: window)
        window.delegate = self
        model.url = url ?? ""
        background.autoresizingMask = [.width, .height]
        background.cornerRadius = BrowserWindowController.windowCornerRadius
        if let content = window.contentView {
            background.frame = content.bounds
            content.addSubview(background)
        }
        let bar = NSHostingView(rootView: LittleSydoraBar(controller: self, theme: theme))
        bar.sizingOptions = []
        window.contentView?.addSubview(bar)
        self.bar = bar
        applyColor()
        pane.delegate = self
        pane.cornerRadius = 8
        pane.activatesOnShow = AppPaths.panesActivate
        pane.toolbarVisible = false
        model.toolbarVisible = false
    }

    required init?(coder: NSCoder) { fatalError() }

    private var paneFrame: NSRect {
        guard let bounds = window?.contentView?.bounds else { return .zero }
        return NSRect(x: 6, y: 6, width: bounds.width - 12, height: bounds.height - Self.barHeight - 6)
    }

    func layout() {
        guard let window, let content = window.contentView else { return }
        bar?.frame = NSRect(x: 0, y: content.bounds.height - Self.barHeight, width: content.bounds.width, height: Self.barHeight)
        if pane.isVisible {
            pane.setFrame(paneFrame)
        } else {
            pane.show(in: window, frame: paneFrame)
        }
    }

    func windowDidResize(_ notification: Notification) { layout() }
    // Darker while not in front, like the main window.
    func windowDidBecomeMain(_ notification: Notification) { applyColor() }
    func windowDidResignMain(_ notification: Notification) { applyColor() }

    private func applyColor() {
        let front = AppPaths.isSelfTest || (NSApp.isActive && window?.isMainWindow == true)
        background.apply(theme, active: front)
    }
    func windowDidMove(_ notification: Notification) { layout() }

    func windowWillClose(_ notification: Notification) {
        if !transferred {
            FairPlay.shared.pageGone(pane)
            ProtectedVideo.shared.pageGone(pane)
            pane.delegate = nil
            pane.close()
        }
        Self.open.removeAll { $0 === self }
    }

    // MARK: Actions

    func load(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let url = CommandBarModel.url(fromInput: text) ?? app.library.settings.searchEngine.url(for: text)
        model.isEditing = false
        let engine = ProtectedMedia.engine(forAddress: url, current: pane)
        if engine != pane.engine {
            replacePage(with: url, engine: engine)
        } else {
            pane.loadURL(url)
        }
        pane.focus()
    }

    /// Shows |url| in the other engine, in the same window (a streaming
    /// service moves to WebKit).
    private func replacePage(with url: String, engine: OACPageEngine) {
        let old = pane
        FairPlay.shared.pageGone(old)
        ProtectedVideo.shared.pageGone(old)
        old.delegate = nil
        old.hide()
        old.close()
        pane = ProtectedMedia.makePage(url: url, profile: old.profile, engine: engine)
        pane.delegate = self
        pane.cornerRadius = 8
        pane.activatesOnShow = !AppPaths.isSelfTest
        pane.toolbarVisible = model.toolbarVisible
        model.url = url
        layout()
    }

    /// Moves the page into the main window, in the current space (or one
    /// with the same profile, so logins stay the same).
    func moveToSpace() {
        guard let browser = app.mainBrowser, let window else { return }
        let space = space(in: browser)
        transferred = true
        pane.hide()
        browser.adopt(pane, into: space, url: model.url, title: model.title, favicon: model.favicon)
        window.close()
        browser.showWindow(nil)
    }

    func copyLink() {
        Sydora.copy(model.url)
        model.copied = true
        after(1.5) { self.model.copied = false }
    }

    func reload() { pane.reload() }
    func stopLoading() { pane.stopLoading() }

    /// Chrome's toolbar: extension buttons, downloads, site settings.
    func toggleToolbar() {
        model.toolbarVisible.toggle()
        pane.toolbarVisible = model.toolbarVisible
    }
    func goBack() { pane.goBack() }
    func goForward() { pane.goForward() }

    /// A click on the Back (-1) or Forward (1) button. With ⌘ the page
    /// opens as a tab in the space, in the background (⌘⇧ in front).
    func historyButtonClicked(offset: Int) {
        let modifiers = NSEvent.modifierFlags
        guard modifiers.contains(.command) else { return offset < 0 ? goBack() : goForward() }
        guard let url = pane.historyURL(atOffset: offset) else { return }
        self.pane(pane, wantsNewTabWithURL: url, background: !modifiers.contains(.shift))
    }

    /// The history menu of Back (-1) or Forward (1): a right-click on the
    /// buttons.
    func historyMenu(direction: Int) -> NSMenu? {
        HistoryMenu.menu(for: pane, direction: direction, openInNewTab: { [weak self] offset, background in
            guard let self, let url = pane.historyURL(atOffset: offset) else { return }
            self.pane(pane, wantsNewTabWithURL: url, background: background)
        }, showHistory: {
            (NSApp.delegate as? AppDelegate)?.showHistory(nil)
        })
    }
    func showDevTools() { pane.showDevTools() }
    func runChromeCommand(_ command: OACChromeCommand) { pane.executeChromeCommand(command.rawValue) }
    func editAddress() { model.isEditing = true }

    // MARK: OACPaneDelegate

    func pane(_ pane: any OACPage, titleDidChange title: String) { model.title = title }

    func pane(_ pane: any OACPage, addressDidChange url: String) {
        model.url = url
        app.history.recordVisit(url: url, title: nil, profile: profileID)
    }

    func pane(_ pane: any OACPage, faviconDidChange favicon: NSImage) {
        model.favicon = favicon
        FaviconStore.shared.store(favicon, forURL: model.url)
    }

    func pane(_ pane: any OACPage, loadingStateDidChange isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        model.isLoading = isLoading
        model.canGoBack = canGoBack
        model.canGoForward = canGoForward
    }

    /// The space pages from here go to: the current one, or one with the
    /// same profile, so logins stay the same.
    private func space(in browser: BrowserWindowController) -> Space {
        browser.state.space.profileID == profileID ? browser.state.space
            : (app.library.spaces.first { $0.profileID == profileID } ?? browser.state.space)
    }

    /// Links that want a new tab go to the main window; ⌘-clicked ones to
    /// the space, in the background, like Ctrl-clicks.
    func pane(_ pane: any OACPage, wantsNewTabWithURL url: String, background: Bool) {
        if background, openInSpace(url, modifiers: .command) { return }
        guard let browser = app.mainBrowser else { return }
        let tab = browser.openInNewTab(url, select: !background)
        if background { browser.loadInBackground(tab) } else { browser.showWindow(nil) }
    }

    func pane(_ pane: any OACPage, wantsToOpenExternalURL url: String) {
        ExternalApps.open(url, from: pane.url, in: window, library: app.library) { _ in NSSound.beep() }
    }

    func pane(_ pane: any OACPage, shouldInterceptNavigationToURL url: String) -> Bool {
        openInSpace(url, modifiers: NSEvent.modifierFlags)
    }

    /// A link clicked with Ctrl (or ⌘) opens in the space, as a tab in the
    /// background, and Little Sydora stays on its page. Chromium on the
    /// Mac only knows ⌘ for that and would follow a Ctrl-click right here.
    func openInSpace(_ url: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard !modifiers.intersection([.control, .command]).isEmpty, let browser = app.mainBrowser else { return false }
        let space = space(in: browser)
        if space === browser.state.space {
            browser.loadInBackground(browser.openInNewTab(url, select: false))
        } else {
            space.today.insert(Item.tab(url: url), at: 0)
            app.library.setNeedsSave()
        }
        return true
    }

    func pane(_ pane: any OACPage, handleChromeCommand commandID: Int) -> Bool {
        switch OACChromeCommand(rawValue: commandID) {
        case .closeTab, .closeWindow:
            window?.close()
        case .focusLocation:
            editAddress()
        case .copyURL:
            copyLink()
        case .exit:
            NSApp.terminate(nil)
        default:
            return false
        }
        return true
    }

    /// A link here to a streaming service moves the window's page to WebKit.
    func pane(_ pane: any OACPage, shouldHandOffNavigationToURL url: String, method: String) -> Bool {
        guard pane === self.pane, ProtectedMedia.handsOff(from: pane, to: url, method: method) else { return false }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.pane === pane else { return }
                self.replacePage(with: url, engine: .webKit)
            }
        }
        return true
    }

    func paneDidClose(_ pane: any OACPage) {
        if !transferred { window?.close() }
    }

    /// Spotify, Netflix and Disney+ play in Little Sydora like in a tab.
    func pane(_ pane: any OACPage, consoleMessage message: String, source: String, line: Int) {
        _ = FairPlay.shared.receive(message, from: pane) || ProtectedVideo.shared.receive(message, from: pane)
    }
}

@MainActor @Observable
final class LittleSydoraModel {
    var url = ""
    var title = ""
    var favicon: NSImage?
    var isLoading = false
    var isEditing = false
    var copied = false
    var canGoBack = false
    var canGoForward = false
    var toolbarVisible = false
}

private struct LittleSydoraBar: View {
    let controller: LittleSydoraWindowController
    let theme: SpaceTheme
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let model = controller.model
        HStack(spacing: 8) {
            Spacer().frame(width: 66)
            // The toolbar above the page has them while it shows (as Arc).
            if !model.toolbarVisible {
                IconButton(symbol: "arrow.left", help: "Zurück (⌘[)") { controller.historyButtonClicked(offset: -1) }
                    .disabled(!model.canGoBack)
                    .secondaryClickMenu { controller.historyMenu(direction: -1) }
                IconButton(symbol: "arrow.right", help: "Vorwärts (⌘])") { controller.historyButtonClicked(offset: 1) }
                    .disabled(!model.canGoForward)
                    .secondaryClickMenu { controller.historyMenu(direction: 1) }
                // Sydora: while loading it shows ✕, says "stop" and stops
                // (it used to reload); ReloadControl keeps the three together.
                IconButton(symbol: ReloadControl.symbol(loading: model.isLoading), help: ReloadControl.help(loading: model.isLoading)) {
                    if model.isLoading { controller.stopLoading() } else { controller.reload() }
                }
            }
            if model.isEditing {
                TextField("Suchen oder URL eingeben", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    .onAppear {
                        text = model.url == "about:blank" ? "" : model.url
                        focused = true
                    }
                    .onSubmit { controller.load(text) }
                    .onExitCommand { model.isEditing = false }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(theme.tile))
            } else {
                Group {
                    if let favicon = model.favicon {
                        Image(nsImage: favicon).resizable().frame(width: 14, height: 14)
                    } else if model.isLoading {
                        ProgressView().controlSize(.mini)
                    }
                    Text(displayAddress(model.url))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .opacity(0.85)
                }
                .onTapGesture { model.isEditing = true }
                .help("Adresse bearbeiten (⌘L)")
            }
            Spacer(minLength: 8)
            IconButton(symbol: "puzzlepiece.extension", help: model.toolbarVisible ? "Chrome-Toolbar ausblenden" : "Extensions und Chrome-Toolbar zeigen") {
                controller.toggleToolbar()
            }
            .opacity(model.toolbarVisible ? 1 : 0.8)
            IconButton(symbol: model.copied ? "checkmark" : "link", help: "Link kopieren") { controller.copyLink() }
            Button { controller.moveToSpace() } label: {
                Label("In Space öffnen", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(theme.tile))
            }
            .buttonStyle(.plain)
            .disabled(model.url.isEmpty || model.url == "about:blank")
            .help("Ins Hauptfenster holen")
        }
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A double-click on its free space zooms the window.
        .background(TitleBarArea())
        // The bar sits in the transparent title bar, next to the window
        // buttons; without this SwiftUI pushes it below the title bar.
        .ignoresSafeArea()
        .foregroundStyle(theme.foreground)
        .environment(\.colorScheme, theme.colorScheme)
    }

    private func displayAddress(_ url: String) -> String {
        guard !url.isEmpty, url != "about:blank" else { return "Little Sydora" }
        return CommandBarModel.shortURL(url)
    }
}
